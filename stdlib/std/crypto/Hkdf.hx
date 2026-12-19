package std.crypto;

import std.RuntimeError;
import std.RuntimeErrorKind;
import std.bytes.Bytes;
import std.crypto.Hmac;

/*
 * HMAC-based Extract-and-Expand Key Derivation Function (RFC 5869), called as `Hkdf.sha256(ikm, length, salt, info)`
 * or `Hkdf.blake3(ikm, length, salt, info)` (and the split `extract*` / `expand*` steps) after
 * `import std.crypto.Hkdf;`.
 */

internal inline final HASH_LEN = 32;
internal inline final MAX_EXPAND_LEN = 255 * HASH_LEN;

/**
 * RFC 5869 HKDF-Extract using HMAC-SHA256. Returns a 32-byte pseudorandom key (PRK).
 * When `salt` is empty, a 32-byte zero salt is used per RFC 5869 Section 2.2.
 */
function extractSha256(salt:Bytes, ikm:Bytes):Bytes
	return extract(salt, ikm, Hmac.sha256);

/**
 * RFC 5869 HKDF-Expand using HMAC-SHA256. Derives `length` bytes of output keying material (OKM) from `prk` and `info`.
 * Throws `std.RuntimeError` (`InvalidLength`) if `prk.length < 32`, `length < 0`, or `length > 255 * 32`.
 */
function expandSha256(prk:Bytes, info:Bytes, length:Int):Bytes
	return expand(prk, info, length, Hmac.sha256);

/**
 * One-shot RFC 5869 HKDF-SHA256 (extract then expand). `salt` and `info` default to empty `Bytes`.
 * Throws `std.RuntimeError` (`InvalidLength`) if `length < 0` or `length > 255 * 32`.
 */
function sha256(ikm:Bytes, length:Int, ?salt:Bytes, ?info:Bytes):Bytes {
	var prk = extractSha256(salt ?? Bytes.alloc(0), ikm);
	return expandSha256(prk, info ?? Bytes.alloc(0), length);
}

/**
 * RFC 5869 HKDF-Extract using HMAC-BLAKE3. Returns a 32-byte pseudorandom key (PRK).
 * When `salt` is empty, a 32-byte zero salt is used.
 */
function extractBlake3(salt:Bytes, ikm:Bytes):Bytes
	return extract(salt, ikm, Hmac.blake3);

/**
 * RFC 5869 HKDF-Expand using HMAC-BLAKE3. Derives `length` bytes of output keying material (OKM) from `prk` and `info`.
 * Throws `std.RuntimeError` (`InvalidLength`) if `prk.length < 32`, `length < 0`, or `length > 255 * 32`.
 */
function expandBlake3(prk:Bytes, info:Bytes, length:Int):Bytes
	return expand(prk, info, length, Hmac.blake3);

/**
 * One-shot RFC 5869 HKDF-BLAKE3 (extract then expand). `salt` and `info` default to empty `Bytes`.
 * Throws `std.RuntimeError` (`InvalidLength`) if `length < 0` or `length > 255 * 32`.
 */
function blake3(ikm:Bytes, length:Int, ?salt:Bytes, ?info:Bytes):Bytes {
	var prk = extractBlake3(salt ?? Bytes.alloc(0), ikm);
	return expandBlake3(prk, info ?? Bytes.alloc(0), length);
}

internal function extract(salt:Bytes, ikm:Bytes, hmac:(Bytes, Bytes) -> Bytes):Bytes {
	var effectiveSalt = salt.length == 0 ? Bytes.alloc(HASH_LEN) : salt;
	return hmac(effectiveSalt, ikm);
}

internal function expand(prk:Bytes, info:Bytes, length:Int, hmac:(Bytes, Bytes) -> Bytes):Bytes {
	if (prk.length < HASH_LEN)
		throw new RuntimeError(RuntimeErrorKind.InvalidLength,
			'HKDF PRK must be at least $HASH_LEN bytes, got ${prk.length}');
	if (length < 0 || length > MAX_EXPAND_LEN)
		throw new RuntimeError(RuntimeErrorKind.InvalidLength,
			'HKDF expand length $length is outside 0..$MAX_EXPAND_LEN');
	if (length == 0)
		return Bytes.alloc(0);

	var blocks = (length + HASH_LEN - 1) >>> 5;
	var output = Bytes.alloc(length);
	var written = 0;

	var firstInput = Bytes.alloc(info.length + 1);
	if (info.length > 0)
		firstInput.blit(0, info, 0, info.length);
	firstInput.set(info.length, 1);

	var prev = hmac(prk, firstInput);
	var firstCopy = length < HASH_LEN ? length : HASH_LEN;
	output.blit(0, prev, 0, firstCopy);
	written += firstCopy;

	if (blocks > 1) {
		var nextInput = Bytes.alloc(HASH_LEN + info.length + 1);
		if (info.length > 0)
			nextInput.blit(HASH_LEN, info, 0, info.length);
		var counterOffset = HASH_LEN + info.length;
		for (counter in 2...(blocks + 1)) {
			nextInput.blit(0, prev, 0, HASH_LEN);
			nextInput.set(counterOffset, counter);
			prev = hmac(prk, nextInput);
			var remaining = length - written;
			var copyLen = remaining < HASH_LEN ? remaining : HASH_LEN;
			output.blit(written, prev, 0, copyLen);
			written += copyLen;
		}
	}

	return output;
}
