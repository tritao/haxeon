package std.crypto;

import std.RuntimeError;
import std.RuntimeErrorKind;
import std.bytes.Bytes;

/*
 * RFC 8439 ChaCha20-Poly1305 authenticated encryption with associated data (AEAD), called as
 * `ChaCha20Poly1305.seal(key, nonce, plaintext, aad)` and `ChaCha20Poly1305.open(key, nonce, ciphertextAndTag, aad)`
 * after `import std.crypto.ChaCha20Poly1305;`.
 */

/** Key size in bytes (256-bit key). */
inline final KEY_SIZE = 32;

/** Nonce size in bytes (96-bit nonce). */
inline final NONCE_SIZE = 12;

/** Poly1305 authentication tag size in bytes (128-bit tag). */
inline final TAG_SIZE = 16;

#if !wasm
@:hlNative("haxeon_runtime", "__chacha20_poly1305_seal")
internal extern function nativeSeal(key:Bytes, nonce:Bytes, plaintext:Bytes, aad:Bytes):Null<Bytes>;

@:hlNative("haxeon_runtime", "__chacha20_poly1305_open")
internal extern function nativeOpen(key:Bytes, nonce:Bytes, ciphertext:Bytes, aad:Bytes):Null<Bytes>;
#end

/**
 * Encrypts `plaintext` with `key` (32 bytes), `nonce` (12 bytes), and optional additional authenticated data `aad`.
 * Returns `ciphertext || tag` (`plaintext.length + 16` bytes).
 * Throws `std.RuntimeError` if `key.length != 32` or `nonce.length != 12`.
 */
function seal(key:Bytes, nonce:Bytes, plaintext:Bytes, ?aad:Bytes):Bytes {
	if (key.length != KEY_SIZE)
		throw new RuntimeError(RuntimeErrorKind.InvalidLength,
			'ChaCha20-Poly1305 key must be $KEY_SIZE bytes, got ${key.length}');
	if (nonce.length != NONCE_SIZE)
		throw new RuntimeError(RuntimeErrorKind.InvalidLength,
			'ChaCha20-Poly1305 nonce must be $NONCE_SIZE bytes, got ${nonce.length}');
	var aadBytes = aad ?? Bytes.alloc(0);
	#if wasm
	var output = Bytes.alloc(plaintext.length + TAG_SIZE);
	if (runtime.wasm.HaxeonChaCha20.seal(key, nonce, aadBytes, plaintext, output) != 1)
		throw new RuntimeError(RuntimeErrorKind.InvalidLength, "ChaCha20-Poly1305 seal failed");
	return output;
	#else
	var sealed = nativeSeal(key, nonce, plaintext, aadBytes);
	if (sealed == null)
		throw new RuntimeError(RuntimeErrorKind.InvalidLength, "ChaCha20-Poly1305 seal failed");
	return sealed;
	#end
}

/**
 * Authenticates and decrypts `ciphertextAndTag` (`ciphertext || tag`) using `key` (32 bytes), `nonce` (12 bytes),
 * and optional additional authenticated data `aad`.
 * Returns `Ok(plaintext)` on success, or `Err(reason)` if lengths are invalid or tag verification fails.
 */
function open(key:Bytes, nonce:Bytes, ciphertextAndTag:Bytes, ?aad:Bytes):Result<Bytes, String> {
	if (key.length != KEY_SIZE)
		return Err('ChaCha20-Poly1305 key must be $KEY_SIZE bytes, got ${key.length}');
	if (nonce.length != NONCE_SIZE)
		return Err('ChaCha20-Poly1305 nonce must be $NONCE_SIZE bytes, got ${nonce.length}');
	if (ciphertextAndTag.length < TAG_SIZE)
		return Err('ChaCha20-Poly1305 ciphertext must be at least $TAG_SIZE bytes, got ${ciphertextAndTag.length}');
	var aadBytes = aad ?? Bytes.alloc(0);
	#if wasm
	var output = Bytes.alloc(ciphertextAndTag.length - TAG_SIZE);
	if (runtime.wasm.HaxeonChaCha20.open(key, nonce, aadBytes, ciphertextAndTag, output) != 1)
		return Err("ChaCha20-Poly1305 authentication failed");
	return Ok(output);
	#else
	var plaintext = nativeOpen(key, nonce, ciphertextAndTag, aadBytes);
	if (plaintext == null)
		return Err("ChaCha20-Poly1305 authentication failed");
	return Ok(plaintext);
	#end
}
