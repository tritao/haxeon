#!/usr/bin/env python3
"""The inflater of the stack traces (native/aot/hlc_inflate.h) against Python's zlib, under ASan and UBSan.

    tests/native/test-hlc-inflate.py [ELF...]

The harness (hlc_inflate.c) is built with `$CC` (cc) and fed: streams zlib compressed (stored, fixed and dynamic Huffman,
several blocks), hand-written ones zlib's compressor does not make (a distance of 32768, a lone distance code, invalid
codes), DWARF (the harness's own, and that of each ELF named), and damaged streams, which must fail exactly where zlib's do.
"""
import os
import random
import struct
import subprocess
import sys
import tempfile
import zlib

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
cases = []


def case(data, out_size, expected):
    """`expected` is the output, or None where the inflater must fail."""
    assert expected is None or len(expected) == out_size
    cases.append(struct.pack("<BII", expected is not None, len(data), out_size) + data + (expected or b""))


def reference(data, out_size):
    """What zlib makes of `data`: its output where it is a whole stream of `out_size` bytes, else None."""
    stream = zlib.decompressobj()
    try:
        out = stream.decompress(data, out_size + 1)
    except zlib.error:
        return None
    return out if stream.eof and len(out) == out_size else None


def checked(data, out_size):
    case(data, out_size, reference(data, out_size))


def compress(payload, level=9, strategy=zlib.Z_DEFAULT_STRATEGY, flush=None, piece=1000):
    c = zlib.compressobj(level, zlib.DEFLATED, 15, 9, strategy)
    if flush is None:
        return c.compress(payload) + c.flush()
    parts = [c.compress(payload[i:i + piece]) + c.flush(flush) for i in range(0, len(payload), piece)]
    return b"".join(parts) + c.flush()


class Bits:
    """A DEFLATE stream written by hand."""

    def __init__(self):
        self.value = self.count = 0

    def put(self, value, width):
        self.value |= value << self.count
        self.count += width
        return self

    def code(self, value, width):  # a Huffman code, its first bit first
        return self.put(int(format(value, "0%db" % width)[::-1], 2), width)

    def literal(self, symbol):  # of the fixed code
        if symbol < 144:
            return self.code(0x30 + symbol, 8)
        if symbol < 256:
            return self.code(0x190 + symbol - 144, 9)
        if symbol < 280:
            return self.code(symbol - 256, 7)
        return self.code(0xC0 + symbol - 280, 8)

    def stored(self, payload, final):
        self.put(final, 1).put(0, 2)
        self.count = (self.count + 7) & ~7
        self.put(len(payload), 16).put(len(payload) ^ 0xFFFF, 16)
        for byte in payload:
            self.put(byte, 8)
        return self

    def zlib(self, payload):
        return b"\x78\x9c" + self.value.to_bytes((self.count + 7) // 8, "little") + struct.pack(">I", zlib.adler32(payload))


def dynamic(literal_lengths, distance_lengths, symbols):
    """A final dynamic block with these code lengths, each sent as itself, and `symbols` as (code, width, extra, extra width)."""
    b = Bits().put(1, 1).put(2, 2).put(len(literal_lengths) - 257, 5).put(len(distance_lengths) - 1, 5).put(15, 4)
    # The lengths' code: 0..15 in four bits each, 16..18 unused.
    for symbol in (16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15):
        b.put(4 if symbol < 16 else 0, 3)
    for length in literal_lengths + distance_lengths:
        b.code(length, 4)
    for code, width, extra, extra_width in symbols:
        b.code(code, width).put(extra, extra_width)
    return b


def handwritten():
    rng = random.Random(1)
    block = rng.randbytes(32768)
    # The farthest distance, with the longest and the shortest match.
    b = Bits().stored(block, 0).put(1, 1).put(1, 2)
    b.literal(285).code(29, 5).put(8191, 13).literal(257).code(29, 5).put(8191, 13).literal(256)
    out = block + block[:258] + block[258:261]
    case(b.zlib(out), len(out), out)
    case(b.zlib(out), len(out) - 1, None)
    case(b.zlib(out), len(out) + 1, None)
    # The same distance one byte too far back.
    b = Bits().stored(block[:-1], 0).put(1, 1).put(1, 2).literal(257).code(29, 5).put(8191, 13).literal(256)
    case(b.zlib(block + block[:2]), len(block) + 2, None)
    # A distance before any output, literal codes 286 and 287, distance codes 30 and 31, the block type 3.
    case(Bits().put(1, 1).put(1, 2).literal(257).code(0, 5).literal(256).zlib(b""), 3, None)
    for symbol in (286, 287):
        case(Bits().put(1, 1).put(1, 2).literal(65).literal(symbol).literal(256).zlib(b"A"), 1, None)
    for distance in (30, 31):
        case(Bits().put(1, 1).put(1, 2).literal(65).literal(257).code(distance, 5).literal(256).zlib(b"AAAA"), 4, None)
    case(Bits().put(1, 1).put(3, 2).zlib(b""), 0, None)
    # A stored block whose length and its complement disagree.
    damaged = bytearray(Bits().stored(b"abc", 1).zlib(b"abc"))
    damaged[5] ^= 1
    case(bytes(damaged), 3, None)

    # A literal code of 'A', the end of block and a length of 3, and a lone distance code of one bit, which is incomplete.
    literals = [0] * 258
    literals[65], literals[256], literals[257] = 1, 2, 2
    run = dynamic(literals, [1], [(0, 1, 0, 0), (3, 2, 0, 0), (0, 1, 0, 0), (2, 2, 0, 0)]).zlib(b"AAAA")
    assert reference(run, 4) == b"AAAA"
    case(run, 4, b"AAAA")
    # No distance code at all, and one that is used all the same.
    checked(dynamic(literals, [0], [(0, 1, 0, 0), (2, 2, 0, 0)]).zlib(b"A"), 1)
    checked(dynamic(literals, [0], [(0, 1, 0, 0), (3, 2, 0, 0), (0, 1, 0, 0), (2, 2, 0, 0)]).zlib(b"AAAA"), 4)
    # Codes zlib refuses: oversubscribed, incomplete beyond one bit, and no end of block.
    checked(dynamic(literals, [1, 1, 1], [(2, 2, 0, 0)]).zlib(b""), 0)
    checked(dynamic(literals, [2], [(2, 2, 0, 0)]).zlib(b""), 0)
    checked(dynamic([1, 1] + [0] * 255, [1], []).zlib(b""), 0)
    # Codes of every length up to 15, past the lookup table.
    lengths = [0] * 257
    for symbol, length in enumerate(list(range(1, 15)) + [15]):
        lengths[symbol] = length
    lengths[256] = 15
    codes = [((1 << length) - 2, length, 0, 0) for length in range(1, 15)]
    codes += [((1 << 15) - 2, 15, 0, 0), ((1 << 15) - 1, 15, 0, 0)]
    out = bytes(range(15))
    long_codes = dynamic(lengths, [0], codes).zlib(out)
    assert reference(long_codes, 15) == out
    case(long_codes, 15, out)


def compressed():
    rng = random.Random(2)
    words = [b"hlc_", b"stack", b".hx:", b"frame", b"\0\0\0\0"]
    payloads = [
        b"",
        b"a",
        b"a" * 100000,  # a distance of 1
        bytes(range(256)) * 300,
        rng.randbytes(200000),  # several stored blocks at level 0
        b"".join(rng.choice(words) for _ in range(60000)),
        (rng.randbytes(1000) + bytes(31000)) * 8,  # matches near the window's end
        bytes(min(int(rng.expovariate(0.08)), 255) for _ in range(100000)),  # long and short literal codes
    ]
    for payload in payloads:
        streams = [compress(payload, level) for level in (0, 1, 6, 9)]
        streams.append(compress(payload, strategy=zlib.Z_FIXED))
        streams.append(compress(payload, strategy=zlib.Z_HUFFMAN_ONLY))
        streams.append(compress(payload, flush=zlib.Z_SYNC_FLUSH, piece=4097))
        streams.append(compress(payload, flush=zlib.Z_FULL_FLUSH, piece=4097))
        for data in streams:
            case(data, len(payload), payload)
            case(data + b"trailing", len(payload), payload)  # as zlib, the stream ends where it says
            case(data, len(payload) + 1, None)
            if payload:
                case(data, len(payload) - 1, None)
            for keep in {0, 1, 2, 5, 6, len(data) // 2, len(data) - 5, len(data) - 4, len(data) - 1}:
                case(data[:max(keep, 0)], len(payload), None)
            checksum = bytearray(data)
            checksum[-1] ^= 1
            case(bytes(checksum), len(payload), None)


def damaged():
    rng = random.Random(3)
    text = b"".join(rng.choice([b"the ", b"line ", b"table ", b"of ", b"\x01\x02"]) for _ in range(400))
    streams = [compress(b"short short short", strategy=zlib.Z_FIXED), compress(text, 9), compress(text, 1),
               compress(text, 0), compress(text, flush=zlib.Z_SYNC_FLUSH, piece=300)]
    sizes = [17, len(text), len(text), len(text), len(text)]
    for data, size in zip(streams, sizes):
        for keep in range(len(data)):
            case(data[:keep], size, None)
        for _ in range(3000):
            mutant = bytearray(data)
            for _ in range(rng.choice((1, 1, 2, 5))):
                mutant[rng.randrange(len(mutant))] ^= 1 << rng.randrange(8)
            checked(bytes(mutant), size)
    for _ in range(3000):
        checked(b"\x78\x9c" + rng.randbytes(rng.randrange(1, 300)), rng.randrange(0, 1000))
    for header in range(0, 65536):
        data = struct.pack(">H", header) + compress(b"header")[2:]
        if header % 31 == 0 or header % 257 == 0:
            checked(data, 6)


def debug_sections(path):
    """The DWARF sections of an ELF64 file, uncompressed."""
    with open(path, "rb") as file:
        image = file.read()
    if not image.startswith(b"\x7fELF"):
        return
    offset, = struct.unpack_from("<Q", image, 40)
    entry, count, strings = struct.unpack_from("<HHH", image, 58)
    headers = [struct.unpack_from("<IIQQQQ", image, offset + entry * i) for i in range(count)]
    names = headers[strings][4]
    for name, _, flags, _, start, size in headers:
        text = image[names + name:image.index(b"\0", names + name)].decode()
        if not text.startswith(".debug_"):
            continue
        data = image[start:start + size]
        if flags & 0x800:  # SHF_COMPRESSED: an Elf64_Chdr, then a zlib stream, as the linker wrote it
            kind, _, full, _ = struct.unpack_from("<IIQQ", data)
            assert kind == 1
            payload = zlib.decompress(data[24:])
            case(data[24:], full, payload)
            data = payload
        yield text, data


def dwarf(paths):
    for path in paths:
        with open(path, "rb") as file:
            if not file.read(4).startswith(b"\x7fELF"):
                continue
        sections = list(debug_sections(path))
        assert sections, "no DWARF in " + path
        for _, payload in sections:
            for level in (0, 1, 6, 9):
                case(zlib.compress(payload, level), len(payload), payload)
        print("%s: %d DWARF sections, %d bytes" % (os.path.basename(path), len(sections), sum(len(p) for _, p in sections)))


def main():
    with tempfile.TemporaryDirectory() as work:
        harness = os.path.join(work, "hlc_inflate")
        subprocess.check_call([os.environ.get("CC", "cc"), "-std=c11", "-g", "-O1", "-Wall", "-Wextra", "-Werror",
                               "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
                               "-I", os.path.join(ROOT, "native", "aot"),
                               os.path.join(ROOT, "tests", "native", "hlc_inflate.c"), "-o", harness])
        handwritten()
        compressed()
        damaged()
        dwarf([harness] + sys.argv[1:])
        return subprocess.run([harness], input=b"".join(cases)).returncode


if __name__ == "__main__":
    sys.exit(main())
