# Filesystems, partitions, and durability

SwiftOS deliberately separates firmware-compatible boot files from mutable user
files. FAT is a Raspberry Pi firmware interoperability format, not the operating
system's user filesystem. User files live in the original, freestanding SwiftFS
format behind a partition-bounded block-device authority.

## Raspberry Pi A/B media layout

Current format-v2 media uses 512-byte sectors and four MBR partitions:

| Partition | First sector | Sector count | Format | Purpose |
| --- | ---: | ---: | --- | --- |
| 1 | 1 | 2,047 | FAT12 `SWIFTOS-CTL`, MBR `0x0c` | Firmware selector and invariant factory-rescue files. |
| 2 | 2,048 | 262,144 | FAT32 `SWIFTOS-AB` | 128 MiB payload slot A. |
| 3 | 264,192 | 262,144 | FAT32 `SWIFTOS-AB` | 128 MiB payload slot B. |
| 4 | 526,336 | 1,570,816 | Type `0xda`, `SWOSDATA` | A/B journal, persistent kernel logs, and the SwiftFS user extent. |

The selector's MBR type `0x0c` is a Raspberry Pi firmware-compatible FAT LBA
hint, not a description of its actual filesystem. Its boot sector, allocation
tables, directories, and rescue manifest are validated as FAT12; historical
revision-3 media with selector MBR type `0x01` remains compatible. The two
FAT32 slots intentionally share their volume identity and label. Their
actual partition geometry and both FAT32 `BPB_HiddSec` fields identify them; a
volume label never grants update authority. Host-side image builders and
verifiers create and inspect the FAT volumes. The guest does not expose a
general FAT12/FAT32 mount or use FAT as mutable user storage.

Partition one is not a user-editable configuration area. During a supported
transaction, only the validated selector sector may change, and only after the
candidate has proved its identity and health. A persistent authenticated
release-installer/capsule is not implemented. A volatile USB kernel handoff
does not persist a new microSD release. Physical format-v2 A/B boot, rollback,
rescue fallback, and power-cut behavior have not been demonstrated.

## Data container and partition isolation

MBR type `0xda` identifies the SwiftOS data *container*; it does not mean the
entire partition is FAT, ext4, or SwiftFS. The container has duplicate
magic-identified, CRC-validated `SWOSDATA` headers:

```text
data partition, relative sectors

0                 primary SWOSDATA header + redundant boot-control record
1                 backup SWOSDATA header + redundant boot-control record
2 ... 4,097       persistent kernel-log arena, 4,096 sectors / 2 MiB
4,098 ... end     partition-bounded SwiftFS user-filesystem extent
```

The first 64 bytes of each container-header sector describe immutable geometry;
the reserved redundant boot-control records occupy bytes 64 through 223 on
format-v2 media. The persistent-log writer and SwiftFS provider receive
disjoint bounded views. Raw card blocks and private kernel-log records are not
mapped into EL0 or reachable through `/Users` handles. Invalid headers,
ambiguous partition layouts, conflicting geometry, and range overflow withhold
write authority instead of treating unknown media as empty.

The standard 1 GiB image reserves approximately 767 MiB for the data partition
and approximately 765 MiB for the SwiftFS extent. Its SwiftFS node capacity is
currently 32, including the root directory.

## SwiftFS on-disk design

SwiftFS is an original bounded, allocation-free copy-on-write filesystem. Its
version-one layout is:

```text
SwiftFS extent, relative logical blocks

0                 snapshot superblock for bank 0
1                 snapshot superblock for bank 1
2 ... 33          metadata bank 0: one block per node slot
34 ... 65         metadata bank 1: one block per node slot
66 ...            packed file-data bank 0
...               equally sized packed file-data bank 1
```

These ranges illustrate the current 32-node configuration; encoded layouts can
hold 2 through 1,024 node slots. Any leftover odd data block remains unused.
Superblocks have 128-byte headers; node records have 96-byte headers; each
file-data block has a 40-byte owner/index/generation/CRC header. With 512-byte
logical sectors, one data block therefore carries 472 bytes of file content.

For the standard image, each data bank contains 783,326 blocks, allowing
369,729,872 bytes, approximately 352.60 MiB, of live file payload before other
limits. This is approximately 46.1% of the raw SwiftFS extent: bank duplication
halves peak capacity, and per-block headers consume another 7.8%. That overhead
buys an independently verifiable prior snapshot rather than pretending the
current format has the utilization of an extent-based filesystem.

The mounted namespace publishes the volume as `/Users`; `/System`, `/Temporary`,
`/Devices`, and `/Volumes/<name>` have separate role and capability policies.
The checked EL0 file service currently supports `open`, `read`, `write`,
`stat`, restartable `readdir`, `close`, file creation, directory creation,
removal, and same-volume rename. New nodes receive durable incarnation-tagged
identities, so a stale open handle cannot silently become authority over a file
that later reuses the same on-disk node slot. It is not a POSIX filesystem or
a general userspace mount service.

## Commit, recovery, and current optimizations

A mutation builds the complete next logical snapshot in the inactive bank.
Every live file-data block is checked and metadata is encoded for every node
slot. Inactive metadata and data blocks that already match their exact full
new bytes, including data ownership/generation/checksums, are reused instead
of being rewritten. The commit then:

1. Synchronizes the complete inactive snapshot.
2. Writes the target bank's CRC-protected superblock with the next sequence.
3. Synchronizes publication before making that bank live in memory.

Mount validates both superblocks, chooses the newest structurally and
checksum-valid bank, and can recover the older valid snapshot if a newer bank
was torn. A failed metadata comparison read does not publish an incomplete
snapshot. The highest occupied node slot bounds hierarchy and sibling
revalidation after one complete metadata-integrity pass.

Counting-backed host regressions currently verify:

- A sparse 32-slot empty-file creation performs two metadata writes and one
  superblock write instead of 32 metadata writes and one superblock write.
  It adds 32 bounded comparison reads, trading cheaper reads for less SD erase
  amplification and wear.
- A sparse 64-slot mount performs 68 block reads instead of the previous 192.
- Validated highest-occupied/first-free hints reduce an empty-directory
  missing lookup from 64 metadata-block reads to one, and reduce a sparse
  first creation from 194 block reads to 130 without trusting failed commits.
  The incremental Pi bootstrap hands its already verified hints directly to
  the provider; a 128-slot sparse lookup similarly falls from 128 reads to one.
- A stable 12-block file beside a one-block modified file requires one
  file-data write instead of the previous 13; 12 bounded comparison reads avoid
  rewriting the unchanged neighbor.
- An identical in-place file write with unchanged timestamp performs one
  metadata read and one affected data-block read, with no sector writes and no
  durability barriers. Automatically generated modification times advance only
  for changed bytes; an explicitly forced timestamp still commits.
- A cooperative Raspberry Pi first format reuses its preceding bounded
  blank-media proof: it writes only four sectors instead of 35 at the default
  node capacity, while retaining all three format durability barriers.
- Clean VirtIO/SDHCI barriers issue no device flush; each potentially dirty
  write epoch still requires a successful flush, including uncertain writes.
- A deterministic power-failure matrix covers 3,360 simulated power cuts, 11
  corruption/conflict cases, and 29 ordered publication traces. Its optimized
  host executable runs in approximately three seconds.
- A four-boot QEMU smoke proves real EL0 mkdir/create/write/rename/remove and
  verifies both renamed-file contents and deletion after reboot.
- Snapshot and publication barriers, injected read/write/synchronization
  failures, old-snapshot fallback, capacity bounds, CRC validation, and QEMU
  remount persistence remain separately covered.

The implementation is optimized for bounded memory, simple recovery, and
predictable ownership. It is not yet optimized for large frequently modified
datasets: a changed file's generation still requires rewriting all of that
file's payload blocks, a real mutation requires two durability barriers, and a
complete second data bank remains reserved. Worst-case hierarchy validation
remains quadratic in the highest occupied node slot.

## Future format evolution

The next worthwhile storage improvements are workload-informed changes, not
renaming an external filesystem as native support:

- Batch adjacent logical-block transfers while preserving exact flush order and
  partition boundaries.
- Introduce clean-room journaled or log-structured extents so unchanged file
  payload is shared across committed snapshots instead of copied each mutation.
- Add bounded checkpoint/replay, segment reclamation, and wear-aware allocation,
  retaining power-failure fault injection before relying on higher utilization.
- Version any incompatible on-disk representation, keep existing media
  readable, and provide an explicit, verified migration before granting writes.
- Measure create/overwrite/remount block counts, flush counts, usable capacity,
  and real SD latency rather than claiming performance from a design sketch.

FAT12 and FAT32 remain appropriate firmware-boundary choices. SwiftOS does not
currently implement ext4, F2FS, APFS, Btrfs, littlefs, encryption, signed
filesystem metadata, or authenticated update capsules. CRC-32 and SHA-256
provide integrity checks; without a trusted signature and key policy they do
not authenticate malicious media or an update sender.
