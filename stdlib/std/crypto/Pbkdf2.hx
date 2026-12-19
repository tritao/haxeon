package std.crypto;

import std.RuntimeError;
import std.RuntimeErrorKind;
import std.bytes.Bytes;
import std.crypto.Hmac;

/*
 * Password-Based Key Derivation Function 2 (RFC 2898 / RFC 8018), called as
 * `Pbkdf2.sha256(password, salt, iterations, keyLength)` or `Pbkdf2.blake3(password, salt, iterations, keyLength)`
 * after `import std.crypto.Pbkdf2;`.
 */

internal inline final HASH_LEN = 32;

/**
 * RFC 2898 / RFC 8018 PBKDF2-HMAC-SHA256. Derives `keyLength` bytes from `password` and `salt` using `iterations`
 * rounds. Throws `std.RuntimeError` (`InvalidLength`) if `iterations <= 0` or `keyLength < 0`.
 */
function sha256(password:Bytes, salt:Bytes, iterations:Int, keyLength:Int):Bytes
	return derive(password, salt, iterations, keyLength, Hmac.sha256);

/**
 * PBKDF2-HMAC-BLAKE3. Derives `keyLength` bytes from `password` and `salt` using `iterations` rounds.
 * Throws `std.RuntimeError` (`InvalidLength`) if `iterations <= 0` or `keyLength < 0`.
 */
function blake3(password:Bytes, salt:Bytes, iterations:Int, keyLength:Int):Bytes
	return derive(password, salt, iterations, keyLength, Hmac.blake3);

internal function derive(password:Bytes, salt:Bytes, iterations:Int, keyLength:Int,
		hmac:(Bytes, Bytes) -> Bytes):Bytes {
	if (iterations <= 0)
		throw new RuntimeError(RuntimeErrorKind.InvalidLength,
			'PBKDF2 iterations must be positive, got $iterations');
	if (keyLength < 0)
		throw new RuntimeError(RuntimeErrorKind.InvalidLength,
			'PBKDF2 key length $keyLength is negative');
	if (keyLength == 0)
		return Bytes.alloc(0);

	var blocks = (keyLength + HASH_LEN - 1) >>> 5;
	var derived = Bytes.alloc(keyLength);
	var saltBlock = Bytes.alloc(salt.length + 4);
	if (salt.length > 0)
		saltBlock.blit(0, salt, 0, salt.length);
	var acc = Bytes.alloc(HASH_LEN);
	var written = 0;

	for (blockIndex in 1...(blocks + 1)) {
		saltBlock.set(salt.length, (blockIndex >>> 24) & 0xFF);
		saltBlock.set(salt.length + 1, (blockIndex >>> 16) & 0xFF);
		saltBlock.set(salt.length + 2, (blockIndex >>> 8) & 0xFF);
		saltBlock.set(salt.length + 3, blockIndex & 0xFF);

		var u = hmac(password, saltBlock);
		acc.blit(0, u, 0, HASH_LEN);
		for (_ in 1...iterations) {
			u = hmac(password, u);
			for (j in 0...HASH_LEN)
				acc.set(j, acc.get(j) ^ u.get(j));
		}

		var remaining = keyLength - written;
		var copyLen = remaining < HASH_LEN ? remaining : HASH_LEN;
		derived.blit(written, acc, 0, copyLen);
		written += copyLen;
	}

	return derived;
}
