#!/usr/bin/env python3
"""Generate the power-of-ten tables for float text conversion (unrounded scaling).

Each entry approximates 10**p as pm * 2**pe with pm in [2**127, 2**128), stored as the pair (hi, lo) meaning
hi * 2**64 - lo, so that a multiply by hi alone gives an upper bound. This is pow10gen.go from rsc/fpfmt
(BSD-3-Clause, The Go Authors); https://research.swtch.com/fp describes the algorithm.

Writes stdlib/runtime/FloatTextTableData.hx for the Wasm runtime and vendor/hashlink/src/std/float_text_table.h for the
HashLink runtime; the two must stay in step.
"""

from fractions import Fraction
from pathlib import Path

MIN_EXPONENT = -348
MAX_EXPONENT = 347
# Compact Wasm coarse cache: 26 x 192-bit entries spaced every 27 exponents from -351 = -13 * 27.
# Aligning to 0 keeps 10^0, 10^27, and 10^54 exact, and 5^26 < 2^61 fits in a positive signed Int64.
# Every exponent in [-348, 347] reconstructs the bit-for-bit identical (hi, lo) pair.
COARSE_STEP = 27
COARSE_BASE = (MIN_EXPONENT // COARSE_STEP) * COARSE_STEP
COARSE_COUNT = (MAX_EXPONENT - COARSE_BASE) // COARSE_STEP + 1
COARSE_ENTRY_BYTES = 24
ROOT = Path(__file__).resolve().parent.parent.parent
HAXE_OUTPUT = ROOT / "stdlib/runtime/FloatTextTableData.hx"
C_OUTPUT = ROOT / "vendor/hashlink/src/std/float_text_table.h"
MASK64 = (1 << 64) - 1
LIMIT191 = 1 << 191
LIMIT192 = 1 << 192


def entries():
    limit = 1 << 128
    for exponent in range(MIN_EXPONENT, MAX_EXPONENT + 1):
        value = Fraction(10) ** exponent
        while value < limit:
            value *= 2
        while value >= limit:
            value /= 2
        whole = value.numerator // value.denominator
        high, low = whole >> 64, whole & MASK64
        if value.denominator != 1:
            low += 1
            if low == 1 << 64:
                low = 0
                high += 1
        if low != 0:
            high += 1
            low = (-low) & MASK64
        yield exponent, high, low


def coarse_entries():
    for q in range(COARSE_COUNT):
        exponent = COARSE_BASE + q * COARSE_STEP
        value = Fraction(10) ** exponent
        while value < LIMIT191:
            value *= 2
        while value >= LIMIT192:
            value /= 2
        whole = value.numerator // value.denominator
        if value.denominator != 1:
            whole += 1
        assert LIMIT191 <= whole < LIMIT192
        yield exponent, (whole & MASK64, (whole >> 64) & MASK64, (whole >> 128) & MASK64)


def verify_compact(coarse, rows):
    """Exhaustively prove every exponent reconstructs the exact (hi, lo) of the full table."""
    for exponent, expected_high, expected_low in rows:
        offset = exponent - COARSE_BASE
        q, r = divmod(offset, COARSE_STEP)
        _, (c0, c1, c2) = coarse[q]
        f = 5 ** r
        p0_lo, p0_hi = (c0 * f) & MASK64, (c0 * f) >> 64
        p1_lo, p1_hi = (c1 * f) & MASK64, (c1 * f) >> 64
        p2_lo, p2_hi = (c2 * f) & MASK64, (c2 * f) >> 64
        s1 = (p1_lo + p0_hi) & MASK64
        carry1 = 1 if s1 < p1_lo else 0
        s2a = (p2_lo + p1_hi) & MASK64
        carry2a = 1 if s2a < p2_lo else 0
        s2 = (s2a + carry1) & MASK64
        carry2 = carry2a + (1 if s2 < s2a else 0)
        w0, w1, w2, w3 = p0_lo, s1, s2, (p2_hi + carry2) & MASK64
        k = w3.bit_length() if w3 != 0 else 0
        if k == 0:
            lo_part, hi_part, rem = w1, w2, w0 != 0
        else:
            lo_part = ((w1 >> k) | (w2 << (64 - k))) & MASK64
            hi_part = ((w2 >> k) | (w3 << (64 - k))) & MASK64
            rem = (w0 != 0) or ((w1 & ((1 << k) - 1)) != 0)
        if rem:
            lo_part = (lo_part + 1) & MASK64
            if lo_part == 0:
                hi_part = (hi_part + 1) & MASK64
                if hi_part == 0:
                    hi_part = 1 << 63
        if lo_part != 0:
            hi_part = (hi_part + 1) & MASK64
            lo_part = (-lo_part) & MASK64
        if (hi_part, lo_part) != (expected_high, expected_low):
            raise AssertionError(
                f"compact mismatch at 1e{exponent}: got ({hi_part:#x}, {lo_part:#x}), "
                f"expected ({expected_high:#x}, {expected_low:#x})"
            )


def little_endian_hex(value):
    return value.to_bytes(8, "little").hex()


def write_haxe(coarse):
    data = "".join(little_endian_hex(c0) + little_endian_hex(c1) + little_endian_hex(c2) for _, (c0, c1, c2) in coarse)
    chunk = 96
    lines = [data[index:index + chunk] for index in range(0, len(data), chunk)]
    body = ",\n".join(f'\t\t\t"{line}"' for line in lines)
    HAXE_OUTPUT.write_text(f"""package runtime;

#if !wasm
#error "runtime.FloatTextTableData is the Wasm backends' float text table; HashLink's runtime has it in C"
#end

import runtime.RuntimeData;

/**
 * Compact coarse powers-of-ten table covering 10^{MIN_EXPONENT}..10^{MAX_EXPONENT}: {COARSE_COUNT} entries spaced every
 * {COARSE_STEP} exponents starting at 10^{COARSE_BASE}, each a 192-bit mantissa ceil(10^p * 2^s) in [2^191, 2^192) as
 * three little-endian 64-bit words (w0, w1, w2). `runtime.FloatText.uscale` multiplies by 5^r (0 <= r < {COARSE_STEP})
 * to recover the exact 128-bit (hi, lo) pair. Generated by scripts/generators/generate-float-text-tables.py; do not
 * edit by hand.
 */
internal class FloatTextTableData {{
	public static inline final MIN_EXPONENT = {MIN_EXPONENT};
	public static inline final MAX_EXPONENT = {MAX_EXPONENT};
	public static inline final BASE_EXPONENT = {COARSE_BASE};
	public static inline final STEP = {COARSE_STEP};
	public static inline final ENTRY_BYTES = {COARSE_ENTRY_BYTES};

	@:noGc public static inline function address():Int {{
		return RuntimeData.address([
{body}
		]);
	}}
}}
""")


def write_c(rows):
    lines = [f"\t{{0x{high:016x}u, 0x{low:016x}u}}, /* 1e{exponent} */" for exponent, high, low in rows]
    C_OUTPUT.write_text(f"""/* Generated by haxeon's scripts/generators/generate-float-text-tables.py; do not edit by hand.
 * Powers of ten as 128-bit mantissas {{hi, lo}} meaning hi * 2^64 - lo, from pow10gen.go in rsc/fpfmt
 * (BSD-3-Clause, Copyright 2025 The Go Authors). */
#define FP_POW10_MIN ({MIN_EXPONENT})
#define FP_POW10_MAX {MAX_EXPONENT}

static const fp_pow10 fp_pow10_table[] = {{
""" + "\n".join(lines) + "\n};\n")


def main():
    rows = list(entries())
    coarse = list(coarse_entries())
    verify_compact(coarse, rows)
    write_haxe(coarse)
    write_c(rows)


if __name__ == "__main__":
    main()
