# UEFI hardware probe for AArch64 machines.

UEFI_DIR := $(BUILD_DIR)/uefi
UEFI_ESP := $(UEFI_DIR)/esp
UEFI_APP := $(UEFI_ESP)/EFI/BOOT/BOOTAA64.EFI
UEFI_IMAGE := $(UEFI_DIR)/swiftos-probe.img
UEFI_SOURCES := $(sort $(wildcard Boot/UEFI/*.swift)) \
	Kernel/Arch/AArch64/Identification.swift Kernel/Runtime/Memory.swift
# Optional device tree for the probe to inventory.
UEFI_DTB ?=
UEFI_FIRMWARE ?= $(firstword $(wildcard \
	/opt/homebrew/share/qemu/edk2-aarch64-code.fd \
	/usr/local/share/qemu/edk2-aarch64-code.fd \
	/usr/share/qemu/edk2-aarch64-code.fd \
	/usr/share/AAVMF/AAVMF_CODE.no-secboot.fd \
	/usr/share/AAVMF/AAVMF_CODE.fd \
	/usr/share/qemu-efi-aarch64/QEMU_EFI.fd))

.PHONY: uefi-probe uefi-image uefi-smoke uefi-stage

uefi-probe: uefi-stage

$(UEFI_DIR)/probe.o: $(UEFI_SOURCES) $(MODULE_OBJECTS) $(BOOT_CORE_OBJECT) mk/uefi.mk
	@mkdir -p $(UEFI_DIR)
	$(SWIFTC) $(MODULE_FLAGS) -module-name SwiftOSUEFIProbe \
		-emit-object $(UEFI_SOURCES) -o $@

$(UEFI_DIR)/entry.o: Boot/UEFI/Entry.S | $(BUILD_DIR)
	@mkdir -p $(UEFI_DIR)
	$(CLANG) --target=$(TARGET) -ffreestanding -c $< -o $@

$(UEFI_DIR)/probe.elf: $(UEFI_DIR)/probe.o $(UEFI_DIR)/entry.o $(ID_OBJECT) \
		$(MODULE_OBJECTS) $(BOOT_CORE_OBJECT) Boot/UEFI/linker.ld
	$(LD_LLD) -flavor gnu -m aarch64elf -nostdlib -static --gc-sections \
		--build-id=none --emit-relocs -z max-page-size=4096 \
		-T Boot/UEFI/linker.ld -o $@ \
		$(UEFI_DIR)/entry.o $(UEFI_DIR)/probe.o $(ID_OBJECT) $(MODULE_OBJECTS) $(BOOT_CORE_OBJECT)

$(UEFI_DIR)/probe.efi: $(UEFI_DIR)/probe.elf tools/elf_to_efi.py
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) tools/elf_to_efi.py $< $@

uefi-stage: $(UEFI_DIR)/probe.efi
	rm -rf $(UEFI_ESP)
	mkdir -p $(UEFI_ESP)/EFI/BOOT $(UEFI_ESP)/SWIFTOS
	cp $(UEFI_DIR)/probe.efi $(UEFI_APP)
	$(if $(UEFI_DTB),cp "$(UEFI_DTB)" $(UEFI_ESP)/SWIFTOS/BOARD.DTB)

uefi-image: uefi-stage
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) tools/build_efi_image.py $(UEFI_ESP) $(UEFI_IMAGE)

uefi-smoke: $(UEFI_DIR)/probe.efi
	@test -n "$(UEFI_FIRMWARE)" || \
		(echo "UEFI_FIRMWARE must name an AArch64 EDK2 firmware image" >&2; exit 2)
	QEMU=$(QEMU) PYTHONDONTWRITEBYTECODE=1 $(PYTHON) Tests/Smoke/uefi_probe_smoke.py \
		$(UEFI_DIR)/probe.efi --firmware "$(UEFI_FIRMWARE)"

# Prepares a USB capture drive: make capture-drive DRIVE=/Volumes/USB
.PHONY: capture-drive capture-collect capture-tool-test
# CAPTURE_ARGS=--live adds the live Linux system.
DRIVE ?=
CAPTURE_ARGS ?=
capture-drive: $(UEFI_DIR)/probe.efi
	$(PYTHON) tools/swiftos_capture.py prepare --probe $(UEFI_DIR)/probe.efi $(CAPTURE_ARGS) \
		$(if $(UEFI_DTB),--dtb "$(UEFI_DTB)") $(if $(DRIVE),"$(DRIVE)")

capture-collect: inventory
	$(PYTHON) tools/swiftos_capture.py collect --no-build $(if $(DRIVE),"$(DRIVE)")

capture-tool-test:
	$(PYTHON) Tests/Host/capture_tool_test.py

# Static Linux helper used inside the live capture system.
LIVE_DIR := $(BUILD_DIR)/live
.PHONY: live-helper
live-helper: $(LIVE_DIR)/hwprobe

$(LIVE_DIR)/helper.o: Boot/Live/Helper.swift $(MODULE_OBJECTS)
	@mkdir -p $(LIVE_DIR)
	$(SWIFTC) $(MODULE_FLAGS) -module-name SwiftOSLiveHelper -emit-object \
		Boot/Live/Helper.swift Kernel/Runtime/Memory.swift -o $@

$(LIVE_DIR)/start.o: Boot/Live/Start.S
	@mkdir -p $(LIVE_DIR)
	$(CLANG) --target=$(TARGET) -ffreestanding -c $< -o $@

$(LIVE_DIR)/hwprobe: $(LIVE_DIR)/helper.o $(LIVE_DIR)/start.o
	$(LD_LLD) -flavor gnu -m aarch64elf -nostdlib -static --gc-sections \
		--build-id=none -z max-page-size=65536 -e _start -o $@ $^ \
		$(MODULE_DIR)/SwiftOSDriverCore.o

# Needs network access on first use, so it stays out of `make test`.
.PHONY: live-capture-smoke
live-capture-smoke: $(UEFI_DIR)/probe.efi live-helper inventory
	@test -n "$(UEFI_FIRMWARE)" || \
		(echo "UEFI_FIRMWARE must name an AArch64 EDK2 firmware image" >&2; exit 2)
	QEMU=$(QEMU) $(PYTHON) Tests/Smoke/live_capture_smoke.py --firmware "$(UEFI_FIRMWARE)"

# Link daemon used inside the live system.
LINKD_SOURCES := Boot/Live/Linkd.swift Boot/Live/LinkSys.swift
live-helper: $(LIVE_DIR)/linkd

$(LIVE_DIR)/linkd.o: $(LINKD_SOURCES) $(MODULE_OBJECTS) $(BOOT_CORE_OBJECT)
	@mkdir -p $(LIVE_DIR)
	$(SWIFTC) $(MODULE_FLAGS) -module-name SwiftOSLinkd -emit-object \
		$(LINKD_SOURCES) Kernel/Runtime/Memory.swift -o $@

$(LIVE_DIR)/link-start.o: Boot/Live/LinkStart.S
	@mkdir -p $(LIVE_DIR)
	$(CLANG) --target=$(TARGET) -ffreestanding -c $< -o $@

$(LIVE_DIR)/linkd: $(LIVE_DIR)/linkd.o $(LIVE_DIR)/link-start.o
	$(LD_LLD) -flavor gnu -m aarch64elf -nostdlib -static --gc-sections \
		--build-id=none -z max-page-size=65536 -e _start -o $@ $^ \
		$(BOOT_CORE_OBJECT) $(MODULE_DIR)/SwiftOSDriverCore.o

.PHONY: bootloader-smoke link-smoke
bootloader-smoke: $(UEFI_DIR)/probe.efi
	@test -n "$(UEFI_FIRMWARE)" || \
		(echo "UEFI_FIRMWARE must name an AArch64 EDK2 firmware image" >&2; exit 2)
	QEMU=$(QEMU) $(PYTHON) Tests/Smoke/bootloader_smoke.py $(UEFI_DIR)/probe.efi --firmware "$(UEFI_FIRMWARE)"

# Like live-capture-smoke, this needs the downloaded kernel.
link-smoke: $(UEFI_DIR)/probe.efi $(KERNEL_IMAGE) live-helper inventory
	@test -n "$(UEFI_FIRMWARE)" || \
		(echo "UEFI_FIRMWARE must name an AArch64 EDK2 firmware image" >&2; exit 2)
	QEMU=$(QEMU) $(PYTHON) Tests/Smoke/link_smoke.py --firmware "$(UEFI_FIRMWARE)"
