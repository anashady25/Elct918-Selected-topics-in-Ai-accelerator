"""
eth_frames.py - build complete Ethernet frames (with FCS) for the simulation.

Used by sim/gen_frames.py. This is the same frame the Windows network stack
builds when eth_send.py calls sock.sendto(); here we build it by hand so the
testbench can drive it bit by bit into the RMII pins.
"""
import struct
import zlib

BROADCAST = b"\xff" * 6


def mac(s):
    return bytes(int(x, 16) for x in s.split(":"))


def ip(s):
    return bytes(int(x) for x in s.split("."))


def ipv4_checksum(hdr):
    s = sum(struct.unpack("!10H", hdr))
    s = (s & 0xFFFF) + (s >> 16)
    s = (s & 0xFFFF) + (s >> 16)
    return (~s) & 0xFFFF


def udp_frame(payload, dst_mac=BROADCAST, src_mac="00:1a:2b:3c:4d:5e",
              src_ip="192.168.10.1", dst_ip="192.168.10.255",
              src_port=50000, dst_port=5005, ident=0):
    udp = struct.pack("!HHHH", src_port, dst_port, 8 + len(payload), 0) + payload
    hdr = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + len(udp), ident, 0x4000, 64, 17, 0,
                      ip(src_ip), ip(dst_ip))
    hdr = hdr[:10] + struct.pack("!H", ipv4_checksum(hdr)) + hdr[12:]
    return eth_frame(dst_mac, mac(src_mac) if isinstance(src_mac, str) else src_mac,
                     0x0800, hdr + udp)


def arp_request(src_mac="00:1a:2b:3c:4d:5e", src_ip="192.168.10.1", target_ip="192.168.10.2"):
    body = struct.pack("!HHBBH6s4s6s4s", 1, 0x0800, 6, 4, 1,
                       mac(src_mac), ip(src_ip), b"\x00" * 6, ip(target_ip))
    return eth_frame(BROADCAST, mac(src_mac), 0x0806, body)


def eth_frame(dst, src, ethertype, body):
    f = dst + src + struct.pack("!H", ethertype) + body
    if len(f) < 60:                      # minimum frame is 64 bytes incl. FCS
        f += b"\x00" * (60 - len(f))
    return f + struct.pack("<I", zlib.crc32(f))   # FCS, least significant byte first
