// std.crypto.ChaCha20Poly1305: RFC 8439 AEAD seal/open, test vectors, tamper detection, and error handling.
import std.RuntimeError;
import std.RuntimeErrorKind;
import std.bytes.Bytes;
import std.crypto.ChaCha20Poly1305;

function copyBytes(src:Bytes):Bytes {
	var copy = Bytes.alloc(src.length);
	if (src.length > 0)
		copy.blit(0, src, 0, src.length);
	return copy;
}

function flipBit(src:Bytes, index:Int, mask:Int):Bytes {
	var copy = copyBytes(src);
	copy.set(index, copy.get(index) ^ mask);
	return copy;
}

function isErr(result:Result<Bytes, String>):Bool
	return switch result {
		case Ok(_): false;
		case Err(_): true;
	}

function main():Int {
	// 1. Official RFC 8439 Section 2.8.2 AEAD test vector.
	var rfcKey = Bytes.ofHex("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f");
	var rfcNonce = Bytes.ofHex("070000004041424344454647");
	var rfcAad = Bytes.ofHex("50515253c0c1c2c3c4c5c6c7");
	var rfcPlaintext =
		Bytes.ofString("Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.");
	var expectedCiphertextHex = "d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d6"
		+ "3dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b36"
		+ "92ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc"
		+ "3ff4def08e4b7a9de576d26586cec64b6116";
	var expectedTagHex = "1ae10b594f09e26a7e902ecbd0600691";

	var sealed = ChaCha20Poly1305.seal(rfcKey, rfcNonce, rfcPlaintext, rfcAad);
	if (sealed.length != rfcPlaintext.length + 16)
		return 1;
	if (sealed.toHex() != expectedCiphertextHex + expectedTagHex)
		return 2;

	var opened = switch ChaCha20Poly1305.open(rfcKey, rfcNonce, sealed, rfcAad) {
		case Ok(pt): pt;
		case Err(_): return 3;
	};
	if (opened.length != rfcPlaintext.length || opened.compare(rfcPlaintext) != 0)
		return 4;

	// 2. Empty plaintext with omitted, empty, and non-empty AAD.
	var empty = Bytes.alloc(0);
	var emptySealedNoAad = ChaCha20Poly1305.seal(rfcKey, rfcNonce, empty);
	var emptySealedZeroAad = ChaCha20Poly1305.seal(rfcKey, rfcNonce, empty, empty);
	if (emptySealedNoAad.length != 16 || emptySealedZeroAad.length != 16)
		return 5;
	if (emptySealedNoAad.compare(emptySealedZeroAad) != 0)
		return 6;
	var emptyOpenedNoAad = switch ChaCha20Poly1305.open(rfcKey, rfcNonce, emptySealedNoAad) {
		case Ok(pt): pt;
		case Err(_): return 7;
	};
	if (emptyOpenedNoAad.length != 0)
		return 8;

	var emptySealedWithAad = ChaCha20Poly1305.seal(rfcKey, rfcNonce, empty, rfcAad);
	if (emptySealedWithAad.length != 16 || emptySealedWithAad.compare(emptySealedNoAad) == 0)
		return 9;
	var emptyOpenedWithAad = switch ChaCha20Poly1305.open(rfcKey, rfcNonce, emptySealedWithAad, rfcAad) {
		case Ok(pt): pt;
		case Err(_): return 10;
	};
	if (emptyOpenedWithAad.length != 0)
		return 11;
	if (!isErr(ChaCha20Poly1305.open(rfcKey, rfcNonce, emptySealedWithAad)))
		return 12;

	// 3. Multi-block (> 256 bytes) round-trip.
	var large = Bytes.alloc(513);
	for (i in 0...large.length)
		large.set(i, (i * 73 + 19) & 0xFF);
	var largeAad = Bytes.ofString("multi-block-associated-data-1234567890");
	var largeSealed = ChaCha20Poly1305.seal(rfcKey, rfcNonce, large, largeAad);
	if (largeSealed.length != large.length + 16)
		return 13;
	var largeOpened = switch ChaCha20Poly1305.open(rfcKey, rfcNonce, largeSealed, largeAad) {
		case Ok(pt): pt;
		case Err(_): return 14;
	};
	if (largeOpened.length != large.length || largeOpened.compare(large) != 0)
		return 15;

	// 4. Tamper detection: ciphertext, tag, AAD, key, nonce, truncated.
	if (!isErr(ChaCha20Poly1305.open(rfcKey, rfcNonce, flipBit(sealed, 0, 0x01), rfcAad)))
		return 16;
	if (!isErr(ChaCha20Poly1305.open(rfcKey, rfcNonce, flipBit(sealed, rfcPlaintext.length - 1, 0x80), rfcAad)))
		return 17;
	if (!isErr(ChaCha20Poly1305.open(rfcKey, rfcNonce, flipBit(sealed, rfcPlaintext.length, 0x01), rfcAad)))
		return 18;
	if (!isErr(ChaCha20Poly1305.open(rfcKey, rfcNonce, flipBit(sealed, sealed.length - 1, 0x01), rfcAad)))
		return 19;
	if (!isErr(ChaCha20Poly1305.open(rfcKey, rfcNonce, sealed, flipBit(rfcAad, 0, 0x01))))
		return 20;
	if (!isErr(ChaCha20Poly1305.open(rfcKey, rfcNonce, sealed)))
		return 21;
	if (!isErr(ChaCha20Poly1305.open(flipBit(rfcKey, 15, 0x04), rfcNonce, sealed, rfcAad)))
		return 22;
	if (!isErr(ChaCha20Poly1305.open(rfcKey, flipBit(rfcNonce, 11, 0x01), sealed, rfcAad)))
		return 23;
	if (!isErr(ChaCha20Poly1305.open(rfcKey, rfcNonce, Bytes.alloc(0), rfcAad)))
		return 24;
	if (!isErr(ChaCha20Poly1305.open(rfcKey, rfcNonce, Bytes.alloc(15), rfcAad)))
		return 25;

	// 5. Invalid key/nonce lengths: seal throws RuntimeError, open returns Err.
	var badKeys = [Bytes.alloc(0), Bytes.alloc(31), Bytes.alloc(33)];
	for (badKey in badKeys) {
		var caught = false;
		try {
			ChaCha20Poly1305.seal(badKey, rfcNonce, rfcPlaintext, rfcAad);
		} catch (e:RuntimeError) {
			caught = e.kind == RuntimeErrorKind.InvalidLength;
		}
		if (!caught)
			return 26;
		if (!isErr(ChaCha20Poly1305.open(badKey, rfcNonce, sealed, rfcAad)))
			return 27;
	}

	var badNonces = [Bytes.alloc(0), Bytes.alloc(11), Bytes.alloc(13)];
	for (badNonce in badNonces) {
		var caught = false;
		try {
			ChaCha20Poly1305.seal(rfcKey, badNonce, rfcPlaintext, rfcAad);
		} catch (e:RuntimeError) {
			caught = e.kind == RuntimeErrorKind.InvalidLength;
		}
		if (!caught)
			return 28;
		if (!isErr(ChaCha20Poly1305.open(rfcKey, badNonce, sealed, rfcAad)))
			return 29;
	}

	return 42;
}
