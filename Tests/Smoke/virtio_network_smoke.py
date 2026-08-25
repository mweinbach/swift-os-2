#!/usr/bin/env python3
from __future__ import annotations

import argparse
import os
from pathlib import Path
import selectors
import signal
import socket
import struct
import subprocess
import sys
import time
from typing import BinaryIO


EXPECTED = [
    b"SWIFTOS:BOOT",
    b"SWIFTOS:VIRTIO_NET_BOOT_POLLING",
    b"SWIFTOS:VIRTIO_NET_READY",
    b"SWIFTOS:VIRTIO_NET_MAC=0x0000525400123456",
    b"SWIFTOS:DHCP_BOUND",
    b"SWIFTOS:VIRTIO_NET_IPV4=0x000000000a2c000f",
    b"SWIFTOS:RAMFB_OK",
    b"SWIFTOS:READY",
]

GUEST_MAC = bytes.fromhex("525400123456")
HOST_MAC = bytes.fromhex("525400440002")
GUEST_IPV4 = bytes((10, 44, 0, 15))
HOST_IPV4 = bytes((10, 44, 0, 2))
BROADCAST_MAC = b"\xff" * 6
BROADCAST_IPV4 = b"\xff" * 4
ETHERTYPE_IPV4 = 0x0800
ETHERTYPE_ARP = 0x0806
DHCP_COOKIE = bytes.fromhex("63825363")
ECHO_IDENTIFIER = 0x534F
UDP_ECHO_PORT = 7
UDP_HOST_PORT = 43434
UDP_ECHO_PAYLOAD = bytes(range(256)) * 2
TCP_ECHO_PORT = 7
TCP_HOST_PORT = 43435
TCP_HOST_INITIAL_SEQUENCE = 0xFFFFFF80
TCP_ECHO_PAYLOAD = bytes(reversed(range(256))) * 2
TCP_FLAG_FIN = 0x01
TCP_FLAG_SYN = 0x02
TCP_FLAG_PUSH = 0x08
TCP_FLAG_ACKNOWLEDGEMENT = 0x10
DNS_SERVER_PORT = 53
DNS_HOSTNAME = b"swiftos.test"
DNS_ANSWER_IPV4 = bytes((203, 0, 113, 9))
DNS_RESOLVED_MARKER = b"SWIFTOS:DNS_RESOLVED=0x00000000cb007109"
PERSISTENCE_DELAY_SECONDS = 0.15


def internet_checksum(packet: bytes) -> int:
    if len(packet) & 1:
        packet += b"\x00"
    total = sum(struct.unpack(f"!{len(packet) // 2}H", packet))
    while total >> 16:
        total = (total & 0xFFFF) + (total >> 16)
    return (~total) & 0xFFFF


def ipv4_packet(
    source: bytes,
    destination: bytes,
    protocol: int,
    payload: bytes,
    identification: int,
) -> bytes:
    header = struct.pack(
        "!BBHHHBBH4s4s",
        0x45,
        0,
        20 + len(payload),
        identification,
        0x4000,
        64,
        protocol,
        0,
        source,
        destination,
    )
    checksum = internet_checksum(header)
    return header[:10] + struct.pack("!H", checksum) + header[12:] + payload


def ethernet_frame(destination: bytes, ether_type: int, payload: bytes) -> bytes:
    return destination + HOST_MAC + struct.pack("!H", ether_type) + payload


def udp_datagram(
    source_ipv4: bytes,
    destination_ipv4: bytes,
    source_port: int,
    destination_port: int,
    payload: bytes,
) -> bytes:
    length = 8 + len(payload)
    datagram = struct.pack("!HHHH", source_port, destination_port, length, 0)
    datagram += payload
    pseudo_header = source_ipv4 + destination_ipv4 + struct.pack("!BBH", 0, 17, length)
    checksum = internet_checksum(pseudo_header + datagram)
    if checksum == 0:
        checksum = 0xFFFF
    return datagram[:6] + struct.pack("!H", checksum) + datagram[8:]


def tcp_segment(
    source_ipv4: bytes,
    destination_ipv4: bytes,
    source_port: int,
    destination_port: int,
    sequence_number: int,
    acknowledgement_number: int,
    flags: int,
    payload: bytes = b"",
    options: bytes = b"",
) -> bytes:
    if len(options) % 4 != 0:
        raise AssertionError("TCP option bytes are not four-byte aligned")
    header_byte_count = 20 + len(options)
    segment = struct.pack(
        "!HHIIBBHHH",
        source_port,
        destination_port,
        sequence_number & 0xFFFFFFFF,
        acknowledgement_number & 0xFFFFFFFF,
        (header_byte_count // 4) << 4,
        flags,
        512,
        0,
        0,
    ) + options + payload
    pseudo_header = source_ipv4 + destination_ipv4 + struct.pack(
        "!BBH",
        0,
        6,
        len(segment),
    )
    checksum = internet_checksum(pseudo_header + segment)
    return segment[:16] + struct.pack("!H", checksum) + segment[18:]


def dhcp_options(payload: bytes) -> dict[int, bytes]:
    if len(payload) < 240 or payload[236:240] != DHCP_COOKIE:
        raise AssertionError("guest DHCP packet has an invalid fixed header")
    options: dict[int, bytes] = {}
    offset = 240
    while offset < len(payload):
        code = payload[offset]
        offset += 1
        if code == 0:
            continue
        if code == 255:
            return options
        if offset >= len(payload):
            raise AssertionError("guest DHCP option is missing its length")
        length = payload[offset]
        offset += 1
        if offset + length > len(payload) or code in options:
            raise AssertionError("guest DHCP option is truncated or duplicated")
        options[code] = payload[offset : offset + length]
        offset += length
    raise AssertionError("guest DHCP options have no end marker")


class RawEthernetPeer:
    """Deterministic DHCP/ARP/ICMP peer for QEMU's framed socket backend."""

    def __init__(
        self,
        connection: socket.socket,
        monitor_input: BinaryIO | None = None,
        lease_seconds: int = 3600,
        require_lease_renewal: bool = False,
        require_dns: bool = False,
    ) -> None:
        self.connection = connection
        self.monitor_input = monitor_input
        self.lease_seconds = lease_seconds
        self.require_lease_renewal = require_lease_renewal
        self.require_dns = require_dns
        self.pending = bytearray()
        self.transaction_identifier: bytes | None = None
        self.discover_count = 0
        self.request_count = 0
        self.renewal_request_count = 0
        self.arp_reply_count = 0
        self.udp_echo_count = 0
        self.tcp_phase = "idle"
        self.tcp_guest_next_sequence: int | None = None
        self.tcp_host_next_sequence = TCP_HOST_INITIAL_SEQUENCE
        self.tcp_echo_count = 0
        self.tcp_closed = False
        self.dns_query_count = 0
        self.dns_command_sent = False
        self.dns_marker_seen = False
        self.echo_replies: list[int] = []
        self.next_echo_at: float | None = None
        self.next_echo_sequence: int | None = None
        self.ready_observed = False
        self.completed = False

    def observe_serial(self, transcript: bytes) -> None:
        if DNS_RESOLVED_MARKER in transcript:
            if not self.require_dns or self.dns_query_count != 1:
                raise AssertionError("unexpected DNS resolution marker was emitted")
            self.dns_marker_seen = True
            self.complete_if_ready()

    def consume(self, chunk: bytes) -> None:
        self.pending.extend(chunk)
        while len(self.pending) >= 4:
            frame_length = struct.unpack_from("!I", self.pending)[0]
            if frame_length < 14 or frame_length > 2048:
                raise AssertionError(
                    f"QEMU emitted an invalid framed Ethernet length: {frame_length}"
                )
            if len(self.pending) < 4 + frame_length:
                return
            frame = bytes(self.pending[4 : 4 + frame_length])
            del self.pending[: 4 + frame_length]
            self.handle_guest_frame(frame)

    def observe_ready(self) -> None:
        if self.ready_observed:
            return
        if self.discover_count == 0 or self.request_count == 0:
            raise AssertionError("READY preceded the complete raw Ethernet DHCP exchange")
        self.ready_observed = True
        arp_request = struct.pack(
            "!HHBBH6s4s6s4s",
            1,
            ETHERTYPE_IPV4,
            6,
            4,
            1,
            HOST_MAC,
            HOST_IPV4,
            b"\x00" * 6,
            GUEST_IPV4,
        )
        self.send(ethernet_frame(BROADCAST_MAC, ETHERTYPE_ARP, arp_request))

    def service_deadline(self, now: float) -> None:
        if self.next_echo_at is not None and now >= self.next_echo_at:
            sequence = self.next_echo_sequence
            self.next_echo_at = None
            self.next_echo_sequence = None
            if sequence is None:
                raise AssertionError("scheduled ICMP probe has no sequence")
            self.send_echo_request(sequence=sequence)

    def schedule_echo(self, sequence: int, delay: float) -> None:
        if self.next_echo_at is not None:
            raise AssertionError("multiple ICMP persistence probes were scheduled")
        self.next_echo_at = time.monotonic() + delay
        self.next_echo_sequence = sequence

    def send(self, frame: bytes) -> None:
        self.connection.sendall(struct.pack("!I", len(frame)) + frame)

    def handle_guest_frame(self, frame: bytes) -> None:
        destination, source, ether_type = struct.unpack_from("!6s6sH", frame)
        if source != GUEST_MAC:
            raise AssertionError(f"guest emitted an unexpected source MAC: {source.hex()}")
        if ether_type == ETHERTYPE_ARP:
            self.handle_arp_reply(destination, frame[14:])
        elif ether_type == ETHERTYPE_IPV4:
            self.handle_ipv4_frame(destination, frame[14:])

    def handle_ipv4_frame(self, destination_mac: bytes, packet: bytes) -> None:
        if len(packet) < 20 or packet[0] != 0x45:
            raise AssertionError("guest emitted a malformed IPv4 packet")
        total_length = struct.unpack_from("!H", packet, 2)[0]
        if total_length < 20 or total_length > len(packet):
            raise AssertionError("guest emitted a truncated IPv4 packet")
        if internet_checksum(packet[:20]) != 0:
            raise AssertionError("guest emitted an invalid IPv4 header checksum")
        source_ipv4 = packet[12:16]
        destination_ipv4 = packet[16:20]
        payload = packet[20:total_length]
        if packet[9] == 17:
            self.handle_udp_frame(destination_mac, source_ipv4, destination_ipv4, payload)
        elif packet[9] == 1:
            self.handle_echo_reply(
                destination_mac,
                source_ipv4,
                destination_ipv4,
                payload,
            )
        elif packet[9] == 6:
            self.handle_tcp_segment(
                destination_mac,
                source_ipv4,
                destination_ipv4,
                payload,
            )

    def handle_udp_frame(
        self,
        destination_mac: bytes,
        source_ipv4: bytes,
        destination_ipv4: bytes,
        datagram: bytes,
    ) -> None:
        if len(datagram) < 8:
            raise AssertionError("guest emitted a truncated UDP envelope")
        source_port, destination_port, length, checksum = struct.unpack_from(
            "!HHHH",
            datagram,
        )
        if length != len(datagram):
            raise AssertionError("guest emitted an invalid UDP datagram length")
        if checksum != 0:
            pseudo_header = source_ipv4 + destination_ipv4 + struct.pack(
                "!BBH",
                0,
                17,
                length,
            )
            if internet_checksum(pseudo_header + datagram) != 0:
                raise AssertionError("guest emitted an invalid UDP checksum")
        if (source_port, destination_port) == (68, 67):
            self.handle_dhcp(
                destination_mac,
                source_ipv4,
                destination_ipv4,
                datagram,
            )
        elif destination_port == DNS_SERVER_PORT:
            self.handle_dns_query(
                destination_mac,
                source_ipv4,
                destination_ipv4,
                source_port,
                checksum,
                datagram[8:],
            )
        elif source_port == UDP_ECHO_PORT:
            if (
                not self.ready_observed
                or self.arp_reply_count != 1
                or self.udp_echo_count != 0
                or checksum == 0
                or destination_mac != HOST_MAC
                or source_ipv4 != GUEST_IPV4
                or destination_ipv4 != HOST_IPV4
                or destination_port != UDP_HOST_PORT
                or datagram[8:] != UDP_ECHO_PAYLOAD
            ):
                raise AssertionError(
                    "guest UDP echo amplified unsafe input or changed its "
                    "address, ports, checksum, or exact 512-byte payload"
                )
            self.udp_echo_count += 1
            self.complete_if_ready()

    def handle_dns_query(
        self,
        destination_mac: bytes,
        source_ipv4: bytes,
        destination_ipv4: bytes,
        source_port: int,
        checksum: int,
        query: bytes,
    ) -> None:
        if (
            not self.require_dns
            or not self.dns_command_sent
            or self.dns_query_count != 0
            or destination_mac != HOST_MAC
            or source_ipv4 != GUEST_IPV4
            or destination_ipv4 != HOST_IPV4
            or source_port < 49152
            or checksum == 0
            or len(query) < 12
        ):
            raise AssertionError("guest DNS query has an invalid endpoint or checksum")
        transaction, flags, questions, answers, authorities, additionals = (
            struct.unpack_from("!HHHHHH", query)
        )
        expected_question = (
            b"\x07swiftos\x04test\x00"
            + struct.pack("!HH", 1, 1)
        )
        if (
            flags != 0x0100
            or (questions, answers, authorities, additionals) != (1, 0, 0, 0)
            or query[12:] != expected_question
        ):
            raise AssertionError("guest DNS query does not ask for exactly swiftos.test A/IN")
        self.dns_query_count += 1
        response = struct.pack("!HHHHHH", transaction, 0x8180, 1, 1, 0, 0)
        response += expected_question
        response += b"\xc0\x0c" + struct.pack("!HHIH", 1, 1, 60, 4)
        response += DNS_ANSWER_IPV4
        datagram = udp_datagram(
            HOST_IPV4,
            GUEST_IPV4,
            DNS_SERVER_PORT,
            source_port,
            response,
        )
        packet = ipv4_packet(
            HOST_IPV4,
            GUEST_IPV4,
            protocol=17,
            payload=datagram,
            identification=0xD053,
        )
        self.send(ethernet_frame(GUEST_MAC, ETHERTYPE_IPV4, packet))

    def handle_tcp_segment(
        self,
        destination_mac: bytes,
        source_ipv4: bytes,
        destination_ipv4: bytes,
        segment: bytes,
    ) -> None:
        if len(segment) < 20:
            raise AssertionError("guest emitted a truncated TCP segment")
        (
            source_port,
            destination_port,
            sequence,
            acknowledgement,
            data_offset,
            flags,
            window,
            _,
            urgent_pointer,
        ) = struct.unpack_from("!HHIIBBHHH", segment)
        header_byte_count = (data_offset >> 4) * 4
        if header_byte_count < 20 or header_byte_count > len(segment):
            raise AssertionError("guest emitted an invalid TCP header length")
        pseudo_header = source_ipv4 + destination_ipv4 + struct.pack(
            "!BBH",
            0,
            6,
            len(segment),
        )
        if internet_checksum(pseudo_header + segment) != 0:
            raise AssertionError("guest emitted an invalid TCP pseudo-header checksum")
        if (
            destination_mac != HOST_MAC
            or source_ipv4 != GUEST_IPV4
            or destination_ipv4 != HOST_IPV4
            or source_port != TCP_ECHO_PORT
            or destination_port != TCP_HOST_PORT
            or window != 512
            or urgent_pointer != 0
        ):
            raise AssertionError("guest TCP segment has an invalid peer or receive window")

        options = segment[20:header_byte_count]
        payload = segment[header_byte_count:]
        if self.tcp_phase == "syn_sent":
            if (
                flags != TCP_FLAG_SYN | TCP_FLAG_ACKNOWLEDGEMENT
                or acknowledgement != self.tcp_host_next_sequence
                or options != bytes((2, 4, 2, 0))
                or payload
            ):
                raise AssertionError("guest TCP SYN-ACK has invalid flags, ACK, or MSS")
            self.tcp_guest_next_sequence = (sequence + 1) & 0xFFFFFFFF
            self.tcp_phase = "established"
            self.send_tcp_segment(
                sequence=self.tcp_host_next_sequence,
                acknowledgement=self.tcp_guest_next_sequence,
                flags=TCP_FLAG_ACKNOWLEDGEMENT,
            )
            self.tcp_phase = "data_sent"
            self.send_tcp_segment(
                sequence=self.tcp_host_next_sequence,
                acknowledgement=self.tcp_guest_next_sequence,
                flags=TCP_FLAG_ACKNOWLEDGEMENT | TCP_FLAG_PUSH,
                payload=TCP_ECHO_PAYLOAD,
            )
            self.tcp_host_next_sequence = (
                self.tcp_host_next_sequence + len(TCP_ECHO_PAYLOAD)
            ) & 0xFFFFFFFF
            return

        if self.tcp_phase == "data_sent":
            if (
                flags != TCP_FLAG_ACKNOWLEDGEMENT | TCP_FLAG_PUSH
                or acknowledgement != self.tcp_host_next_sequence
                or sequence != self.tcp_guest_next_sequence
                or options
                or payload != TCP_ECHO_PAYLOAD
            ):
                raise AssertionError(
                    "guest TCP echo changed its 512-byte payload or rollover ACK"
                )
            self.tcp_echo_count += 1
            self.tcp_guest_next_sequence = (
                sequence + len(payload)
            ) & 0xFFFFFFFF
            self.tcp_phase = "fin_sent"
            self.send_tcp_segment(
                sequence=self.tcp_host_next_sequence,
                acknowledgement=self.tcp_guest_next_sequence,
                flags=TCP_FLAG_FIN | TCP_FLAG_ACKNOWLEDGEMENT,
            )
            self.tcp_host_next_sequence = (
                self.tcp_host_next_sequence + 1
            ) & 0xFFFFFFFF
            return

        if self.tcp_phase == "fin_sent":
            if (
                flags != TCP_FLAG_FIN | TCP_FLAG_ACKNOWLEDGEMENT
                or acknowledgement != self.tcp_host_next_sequence
                or sequence != self.tcp_guest_next_sequence
                or options
                or payload
            ):
                raise AssertionError("guest TCP FIN-ACK did not close the exact stream")
            self.tcp_guest_next_sequence = (sequence + 1) & 0xFFFFFFFF
            self.send_tcp_segment(
                sequence=self.tcp_host_next_sequence,
                acknowledgement=self.tcp_guest_next_sequence,
                flags=TCP_FLAG_ACKNOWLEDGEMENT,
            )
            self.tcp_phase = "closed"
            self.tcp_closed = True
            self.complete_if_ready()
            return

        raise AssertionError(
            f"guest emitted unexpected TCP flags 0x{flags:02x} in {self.tcp_phase}"
        )

    def send_tcp_segment(
        self,
        sequence: int,
        acknowledgement: int,
        flags: int,
        payload: bytes = b"",
        options: bytes = b"",
    ) -> None:
        segment = tcp_segment(
            HOST_IPV4,
            GUEST_IPV4,
            TCP_HOST_PORT,
            TCP_ECHO_PORT,
            sequence,
            acknowledgement,
            flags,
            payload,
            options,
        )
        packet = ipv4_packet(
            HOST_IPV4,
            GUEST_IPV4,
            protocol=6,
            payload=segment,
            identification=0x7000 | flags,
        )
        self.send(ethernet_frame(GUEST_MAC, ETHERTYPE_IPV4, packet))

    def start_tcp_echo(self) -> None:
        if self.tcp_phase != "idle":
            raise AssertionError("TCP echo handshake started more than once")
        self.tcp_phase = "syn_sent"
        self.tcp_host_next_sequence = (
            TCP_HOST_INITIAL_SEQUENCE + 1
        ) & 0xFFFFFFFF
        self.send_tcp_segment(
            sequence=TCP_HOST_INITIAL_SEQUENCE,
            acknowledgement=0,
            flags=TCP_FLAG_SYN,
            options=bytes((2, 4, 2, 0)),
        )

    def handle_dhcp(
        self,
        destination_mac: bytes,
        source_ipv4: bytes,
        destination_ipv4: bytes,
        datagram: bytes,
    ) -> None:
        if len(datagram) < 8:
            raise AssertionError("guest emitted a truncated DHCP UDP envelope")
        source_port, destination_port, length, _ = struct.unpack_from("!HHHH", datagram)
        if (source_port, destination_port) != (68, 67):
            return
        if length != len(datagram):
            raise AssertionError("guest DHCP transmission has an invalid UDP length")
        payload = datagram[8:]
        if payload[0:3] != bytes((1, 1, 6)) or payload[28:34] != GUEST_MAC:
            raise AssertionError("guest DHCP packet has the wrong client identity")
        transaction = payload[4:8]
        if self.transaction_identifier is None:
            self.transaction_identifier = transaction
        elif self.transaction_identifier != transaction:
            raise AssertionError("guest changed its DHCP transaction identifier")
        options = dhcp_options(payload)
        message_type = options.get(53)
        if message_type == b"\x01":
            self.validate_bootstrap_dhcp_envelope(
                destination_mac,
                source_ipv4,
                destination_ipv4,
                payload,
            )
            self.discover_count += 1
            self.send_dhcp_reply(transaction, message_type=2)
        elif message_type == b"\x03":
            if options.get(50) == GUEST_IPV4 and options.get(54) == HOST_IPV4:
                self.validate_bootstrap_dhcp_envelope(
                    destination_mac,
                    source_ipv4,
                    destination_ipv4,
                    payload,
                )
                self.request_count += 1
                self.send_dhcp_reply(transaction, message_type=5)
            else:
                self.handle_lease_renewal(
                    transaction,
                    destination_mac,
                    source_ipv4,
                    destination_ipv4,
                    payload,
                    options,
                )
        else:
            raise AssertionError(f"guest emitted unsupported DHCP message type {message_type!r}")

    def validate_bootstrap_dhcp_envelope(
        self,
        destination_mac: bytes,
        source_ipv4: bytes,
        destination_ipv4: bytes,
        payload: bytes,
    ) -> None:
        if (
            destination_mac != BROADCAST_MAC
            or source_ipv4 != b"\x00" * 4
            or destination_ipv4 != BROADCAST_IPV4
            or payload[10:12] != b"\x80\x00"
            or payload[12:16] != b"\x00" * 4
        ):
            raise AssertionError("guest DHCP bootstrap violated its broadcast contract")

    def handle_lease_renewal(
        self,
        transaction: bytes,
        destination_mac: bytes,
        source_ipv4: bytes,
        destination_ipv4: bytes,
        payload: bytes,
        options: dict[int, bytes],
    ) -> None:
        if (
            not self.require_lease_renewal
            or not self.ready_observed
            or self.request_count == 0
            or self.renewal_request_count != 0
        ):
            raise AssertionError("guest emitted an unexpected DHCP lease renewal")
        if (
            destination_mac != HOST_MAC
            or source_ipv4 != GUEST_IPV4
            or destination_ipv4 != HOST_IPV4
            or payload[10:12] != b"\x00\x00"
            or payload[12:16] != GUEST_IPV4
            or 50 in options
            or 54 in options
        ):
            raise AssertionError(
                "guest DHCP renewal was not an RFC-compliant unicast "
                "REQUEST with ciaddr and without options 50/54"
            )
        self.renewal_request_count += 1
        self.send_dhcp_reply(transaction, message_type=5, unicast=True)
        if self.echo_replies == [1, 2]:
            self.schedule_echo(sequence=3, delay=0.05)

    def send_dhcp_reply(
        self,
        transaction: bytes,
        message_type: int,
        unicast: bool = False,
    ) -> None:
        payload = bytearray(300)
        payload[0:3] = bytes((2, 1, 6))
        payload[4:8] = transaction
        payload[16:20] = GUEST_IPV4
        payload[20:24] = HOST_IPV4
        payload[28:34] = GUEST_MAC
        payload[236:240] = DHCP_COOKIE
        options = (
            bytes((53, 1, message_type))
            + bytes((54, 4)) + HOST_IPV4
            + bytes((1, 4, 255, 255, 255, 0))
            + bytes((3, 4)) + HOST_IPV4
            + bytes((6, 4)) + HOST_IPV4
            + bytes((51, 4)) + struct.pack("!I", self.lease_seconds)
            + b"\xff"
        )
        payload[240 : 240 + len(options)] = options
        datagram = struct.pack("!HHHH", 67, 68, 8 + len(payload), 0) + payload
        packet = ipv4_packet(
            HOST_IPV4,
            GUEST_IPV4 if unicast else BROADCAST_IPV4,
            protocol=17,
            payload=datagram,
            identification=message_type,
        )
        destination_mac = GUEST_MAC if unicast else BROADCAST_MAC
        self.send(ethernet_frame(destination_mac, ETHERTYPE_IPV4, packet))

    def handle_arp_reply(self, destination_mac: bytes, payload: bytes) -> None:
        if not self.ready_observed:
            return
        if len(payload) < 28:
            raise AssertionError("guest emitted a truncated ARP response")
        fields = struct.unpack_from("!HHBBH6s4s6s4s", payload)
        expected = (1, ETHERTYPE_IPV4, 6, 4, 2, GUEST_MAC, GUEST_IPV4, HOST_MAC, HOST_IPV4)
        if destination_mac != HOST_MAC or fields != expected:
            raise AssertionError("guest emitted an incorrect post-READY ARP response")
        if self.arp_reply_count != 0:
            raise AssertionError("guest emitted a duplicate ARP response")
        self.arp_reply_count += 1
        self.send_udp_echo_probes()
        self.send_echo_request(sequence=1)
        self.start_tcp_echo()
        if self.require_dns:
            if self.dns_command_sent or self.monitor_input is None:
                raise AssertionError("DNS monitor command has no exclusive serial input")
            self.dns_command_sent = True
            self.monitor_input.write(b"DNS " + DNS_HOSTNAME + b"\n")
            self.monitor_input.flush()

    def send_udp_echo_probes(self) -> None:
        off_subnet_ipv4 = bytes((10, 45, 0, 2))
        self.send_udp_probe(
            source_ipv4=off_subnet_ipv4,
            destination_ipv4=GUEST_IPV4,
            destination_mac=GUEST_MAC,
            source_port=UDP_HOST_PORT + 1,
            payload=b"off-subnet input must not be amplified",
        )
        self.send_udp_probe(
            source_ipv4=HOST_IPV4,
            destination_ipv4=BROADCAST_IPV4,
            destination_mac=BROADCAST_MAC,
            source_port=UDP_HOST_PORT + 2,
            payload=b"broadcast input must not be amplified",
        )
        self.send_udp_probe(
            source_ipv4=HOST_IPV4,
            destination_ipv4=GUEST_IPV4,
            destination_mac=GUEST_MAC,
            source_port=UDP_HOST_PORT + 3,
            payload=UDP_ECHO_PAYLOAD + b"!",
        )
        self.send_udp_probe(
            source_ipv4=HOST_IPV4,
            destination_ipv4=GUEST_IPV4,
            destination_mac=GUEST_MAC,
            source_port=UDP_HOST_PORT,
            payload=UDP_ECHO_PAYLOAD,
        )

    def send_udp_probe(
        self,
        source_ipv4: bytes,
        destination_ipv4: bytes,
        destination_mac: bytes,
        source_port: int,
        payload: bytes,
    ) -> None:
        datagram = udp_datagram(
            source_ipv4,
            destination_ipv4,
            source_port,
            UDP_ECHO_PORT,
            payload,
        )
        packet = ipv4_packet(
            source_ipv4,
            destination_ipv4,
            protocol=17,
            payload=datagram,
            identification=source_port,
        )
        self.send(ethernet_frame(destination_mac, ETHERTYPE_IPV4, packet))

    def send_echo_request(self, sequence: int) -> None:
        payload = self.echo_payload(sequence)
        echo = struct.pack("!BBHHH", 8, 0, 0, ECHO_IDENTIFIER, sequence) + payload
        echo = echo[:2] + struct.pack("!H", internet_checksum(echo)) + echo[4:]
        packet = ipv4_packet(
            HOST_IPV4,
            GUEST_IPV4,
            protocol=1,
            payload=echo,
            identification=0x4400 + sequence,
        )
        self.send(ethernet_frame(GUEST_MAC, ETHERTYPE_IPV4, packet))

    def handle_echo_reply(
        self,
        destination_mac: bytes,
        source_ipv4: bytes,
        destination_ipv4: bytes,
        echo: bytes,
    ) -> None:
        if len(echo) < 8 or internet_checksum(echo) != 0:
            raise AssertionError("guest emitted an invalid ICMP echo checksum")
        message_type, code, _, identifier, sequence = struct.unpack_from("!BBHHH", echo)
        expected_sequence = len(self.echo_replies) + 1
        if (
            not self.ready_observed
            or self.arp_reply_count != 1
            or destination_mac != HOST_MAC
            or source_ipv4 != GUEST_IPV4
            or destination_ipv4 != HOST_IPV4
            or message_type != 0
            or code != 0
            or identifier != ECHO_IDENTIFIER
            or sequence != expected_sequence
            or echo[8:] != self.echo_payload(sequence)
        ):
            raise AssertionError("guest emitted an incorrect post-READY ICMP echo reply")
        self.echo_replies.append(sequence)
        if sequence == 1:
            self.schedule_echo(sequence=2, delay=PERSISTENCE_DELAY_SECONDS)
        elif sequence == 2:
            if self.require_lease_renewal and self.renewal_request_count == 1:
                self.schedule_echo(sequence=3, delay=0.05)
        elif sequence == 3:
            if not self.require_lease_renewal or self.renewal_request_count != 1:
                raise AssertionError("post-renewal ICMP completed without a renewed lease")
        self.complete_if_ready()

    def complete_if_ready(self) -> None:
        if self.udp_echo_count != 1 or self.tcp_echo_count != 1 or not self.tcp_closed:
            return
        if self.require_dns and (
            self.dns_query_count != 1 or not self.dns_marker_seen
        ):
            return
        if self.require_lease_renewal:
            self.completed = (
                self.renewal_request_count == 1
                and self.echo_replies == [1, 2, 3]
            )
        else:
            self.completed = self.echo_replies == [1, 2]

    @staticmethod
    def echo_payload(sequence: int) -> bytes:
        return b"SwiftOS persistent runtime probe " + struct.pack("!H", sequence)


def boot_with_user_network(qemu: str, kernel: Path, timeout: float) -> bytes:
    command = [
        qemu,
        "-machine", "virt,gic-version=3",
        "-cpu", "cortex-a72",
        "-accel", "tcg",
        "-smp", "1",
        "-m", "512M",
        "-device", "ramfb,id=ramfb0",
        "-global", "virtio-mmio.force-legacy=false",
        "-netdev",
        "user,id=swiftosnet,net=10.44.0.0/24,dhcpstart=10.44.0.15,restrict=on",
        "-device",
        "virtio-net-device,netdev=swiftosnet,mac=52:54:00:12:34:56",
        "-display", "none",
        "-monitor", "none",
        "-serial", "stdio",
        "-no-reboot",
        "-kernel", str(kernel),
    ]
    process = subprocess.Popen(
        command,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=False,
        bufsize=0,
    )
    deadline = time.monotonic() + timeout
    chunks: list[bytes] = []
    selector = selectors.DefaultSelector()
    try:
        assert process.stdout is not None
        selector.register(process.stdout, selectors.EVENT_READ)
        while time.monotonic() < deadline:
            remaining = max(0.0, deadline - time.monotonic())
            if not selector.select(timeout=remaining):
                chunks.append(b"<network smoke timeout>\n")
                break
            chunk = os.read(process.stdout.fileno(), 4096)
            if chunk:
                chunks.append(chunk)
                transcript = b"".join(chunks)
                if b"SWIFTOS:READY" in transcript or b"SWIFTOS:PANIC" in transcript:
                    break
                continue
            if process.poll() is not None:
                break
    finally:
        selector.close()
        if process.poll() is None:
            process.send_signal(signal.SIGINT)
            try:
                process.wait(timeout=1)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=1)
    return b"".join(chunks).replace(b"\r", b"")


def boot_with_raw_ethernet_peer(
    qemu: str,
    kernel: Path,
    timeout: float,
    cpu_count: int,
    mergeable_receive_buffers: bool = True,
    require_lease_renewal: bool = False,
    require_dns: bool = False,
) -> bytes:
    connection, qemu_connection = socket.socketpair()
    network_device = "virtio-net-device,netdev=swiftosnet,mac=52:54:00:12:34:56"
    if not mergeable_receive_buffers:
        network_device += ",mrg_rxbuf=off"
    command = [
        qemu,
        "-machine", "virt,gic-version=3",
        "-cpu", "cortex-a72",
        "-accel", "tcg",
        "-smp", str(cpu_count),
        "-m", "512M",
        "-device", "ramfb,id=ramfb0",
        "-global", "virtio-mmio.force-legacy=false",
        "-netdev", f"socket,id=swiftosnet,fd={qemu_connection.fileno()}",
        "-device", network_device,
        "-display", "none",
        "-monitor", "none",
        "-serial", "stdio",
        "-no-reboot",
        "-kernel", str(kernel),
    ]
    try:
        process = subprocess.Popen(
            command,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=False,
            bufsize=0,
            pass_fds=(qemu_connection.fileno(),),
        )
    finally:
        qemu_connection.close()

    peer = RawEthernetPeer(
        connection,
        monitor_input=process.stdin,
        lease_seconds=2 if require_lease_renewal else 3600,
        require_lease_renewal=require_lease_renewal,
        require_dns=require_dns,
    )
    deadline = time.monotonic() + timeout
    chunks: list[bytes] = []
    selector = selectors.DefaultSelector()
    try:
        assert process.stdout is not None
        selector.register(process.stdout, selectors.EVENT_READ, data="serial")
        selector.register(connection, selectors.EVENT_READ, data="network")
        while time.monotonic() < deadline:
            now = time.monotonic()
            peer.service_deadline(now)
            if peer.completed:
                break
            remaining = max(0.0, deadline - now)
            if peer.next_echo_at is not None:
                remaining = min(remaining, max(0.0, peer.next_echo_at - now))
            events = selector.select(timeout=remaining)
            if not events:
                continue
            for key, _ in events:
                if key.data == "serial":
                    chunk = os.read(process.stdout.fileno(), 4096)
                    if not chunk:
                        if process.poll() is not None:
                            raise AssertionError("QEMU exited before runtime networking completed")
                        continue
                    chunks.append(chunk)
                    transcript = b"".join(chunks).replace(b"\r", b"")
                    if b"SWIFTOS:PANIC" in transcript:
                        raise AssertionError(
                            "kernel panic during runtime networking:\n"
                            + transcript.decode("utf-8", errors="replace")
                        )
                    if b"SWIFTOS:READY" in transcript:
                        peer.observe_ready()
                    peer.observe_serial(transcript)
                else:
                    chunk = connection.recv(65536)
                    if not chunk:
                        raise AssertionError("QEMU closed its raw Ethernet socket")
                    peer.consume(chunk)
        transcript = b"".join(chunks).replace(b"\r", b"")
        if not peer.completed:
            receive_mode = "mergeable" if mergeable_receive_buffers else "single-buffer"
            raise AssertionError(
                f"{cpu_count}-CPU {receive_mode} post-READY network probe timed out: "
                f"DHCP discover={peer.discover_count}, request={peer.request_count}, "
                f"renewals={peer.renewal_request_count}, "
                f"ARP replies={peer.arp_reply_count}, UDP echoes={peer.udp_echo_count}, "
                f"TCP phase={peer.tcp_phase}, TCP echoes={peer.tcp_echo_count}, "
                f"DNS queries={peer.dns_query_count}, DNS marker={peer.dns_marker_seen}, "
                f"ICMP replies={peer.echo_replies!r}\n"
                + transcript.decode("utf-8", errors="replace")
            )
        validate(transcript)
        return transcript
    finally:
        selector.close()
        connection.close()
        if process.poll() is None:
            process.send_signal(signal.SIGINT)
            try:
                process.wait(timeout=1)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=1)


def validate(transcript: bytes) -> None:
    if b"SWIFTOS:PANIC" in transcript:
        raise AssertionError(
            "kernel panic:\n" + transcript.decode("utf-8", errors="replace")
        )
    position = -1
    for marker in EXPECTED:
        position = transcript.find(marker, position + 1)
        if position < 0:
            raise AssertionError(
                f"missing ordered marker {marker!r}:\n"
                + transcript.decode("utf-8", errors="replace")
            )


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("kernel", type=Path)
    parser.add_argument("--timeout", type=float, default=8.0)
    parser.add_argument(
        "--cpus",
        type=int,
        nargs="+",
        default=[1, 4],
        help="CPU counts requiring post-boot raw Ethernet ARP and ICMP replies",
    )
    arguments = parser.parse_args()
    if any(cpu_count < 1 for cpu_count in arguments.cpus):
        parser.error("every requested CPU count must be positive")
    qemu = os.environ.get("QEMU", "qemu-system-aarch64")
    kernel = arguments.kernel.resolve()
    try:
        transcript = boot_with_user_network(qemu, kernel, arguments.timeout)
        validate(transcript)
        dns_verified = False
        for cpu_count in arguments.cpus:
            verify_dns = cpu_count == 1 and not dns_verified
            boot_with_raw_ethernet_peer(
                qemu,
                kernel,
                arguments.timeout,
                cpu_count,
                require_dns=verify_dns,
            )
            dns_verified = dns_verified or verify_dns
        if not dns_verified:
            boot_with_raw_ethernet_peer(
                qemu,
                kernel,
                arguments.timeout,
                1,
                require_dns=True,
            )
        boot_with_raw_ethernet_peer(
            qemu,
            kernel,
            arguments.timeout,
            arguments.cpus[0],
            mergeable_receive_buffers=False,
        )
        boot_with_raw_ethernet_peer(
            qemu,
            kernel,
            arguments.timeout,
            arguments.cpus[0],
            require_lease_renewal=True,
        )
    except AssertionError as error:
        print(f"VirtIO network smoke failed: {error}", file=sys.stderr)
        return 1
    cpu_configurations = ", ".join(str(count) for count in arguments.cpus)
    print(
        "VirtIO network smoke: deterministic DHCP, post-READY ARP, checked "
        f"UDP/TCP echo and persistent ICMP ({cpu_configurations} CPUs), live "
        "DNS resolution, modern single-buffer RX, and "
        "a renewed two-second DHCP lease passed"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
