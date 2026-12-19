package std.crypto;

import std.bytes.Bytes;
import std.crypto.Blake3;
import std.crypto.Sha256;

/*
 * Keyed-Hash Message Authentication Code (RFC 2104), called as `Hmac.sha256(key, message)` or
 * `Hmac.blake3(key, message)` after `import std.crypto.Hmac;`. Compare tags with `Hmac.constantTimeEquals`.
 */

internal inline final BLOCK_SIZE = 64;

/** The 32-byte HMAC-SHA256 tag of `message` under `key` (RFC 2104, 64-byte block size). */
function sha256(key:Bytes, message:Bytes):Bytes {
	var keyBlock = normalizedKey(key, Sha256.digest);
	var inner = Bytes.alloc(BLOCK_SIZE + message.length);
	for (i in 0...BLOCK_SIZE)
		inner.set(i, keyBlock.get(i) ^ 0x36);
	if (message.length > 0)
		inner.blit(BLOCK_SIZE, message, 0, message.length);
	var innerDigest = Sha256.digest(inner);
	var outer = Bytes.alloc(BLOCK_SIZE + innerDigest.length);
	for (i in 0...BLOCK_SIZE)
		outer.set(i, keyBlock.get(i) ^ 0x5c);
	outer.blit(BLOCK_SIZE, innerDigest, 0, innerDigest.length);
	return Sha256.digest(outer);
}

/** The 32-byte HMAC-BLAKE3 tag of `message` under `key` (RFC 2104, 64-byte block size). */
function blake3(key:Bytes, message:Bytes):Bytes {
	var keyBlock = normalizedKey(key, Blake3.digest);
	var ipad = Bytes.alloc(BLOCK_SIZE);
	var opad = Bytes.alloc(BLOCK_SIZE);
	for (i in 0...BLOCK_SIZE) {
		var byte = keyBlock.get(i);
		ipad.set(i, byte ^ 0x36);
		opad.set(i, byte ^ 0x5c);
	}
	var inner = new Hasher();
	inner.update(ipad);
	inner.update(message);
	var innerDigest = inner.finalize();
	var outer = new Hasher();
	outer.update(opad);
	outer.update(innerDigest);
	return outer.finalize();
}

/**
 * `true` when `a` and `b` have the same length and identical bytes. When the lengths match, every byte is compared so
 * execution time does not depend on where a mismatch occurs.
 */
function constantTimeEquals(a:Bytes, b:Bytes):Bool {
	if (a.length != b.length)
		return false;
	var diff = 0;
	for (i in 0...a.length)
		diff |= a.get(i) ^ b.get(i);
	return diff == 0;
}

internal function normalizedKey(key:Bytes, hash:(Bytes) -> Bytes):Bytes {
	var block = Bytes.alloc(BLOCK_SIZE);
	if (key.length > BLOCK_SIZE) {
		var hashed = hash(key);
		block.blit(0, hashed, 0, hashed.length);
	} else if (key.length > 0) {
		block.blit(0, key, 0, key.length);
	}
	return block;
}
