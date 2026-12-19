// std.crypto.Hkdf (RFC 5869) and std.crypto.Pbkdf2 (RFC 2898 / RFC 8018).
import std.RuntimeError;
import std.RuntimeErrorKind;
import std.bytes.Bytes;
import std.crypto.Hkdf;
import std.crypto.Hmac;
import std.crypto.Pbkdf2;

function repeated(byte:Int, length:Int):Bytes {
	var bytes = Bytes.alloc(length);
	bytes.fill(0, length, byte);
	return bytes;
}

function sequential(start:Int, length:Int):Bytes {
	var bytes = Bytes.alloc(length);
	for (i in 0...length)
		bytes.set(i, (start + i) & 0xFF);
	return bytes;
}

function main():Int {
	// 1. Official RFC 5869 Test Case 1 (SHA-256, basic).
	var ikm1 = repeated(0x0b, 22);
	var salt1 = Bytes.ofHex("000102030405060708090a0b0c");
	var info1 = Bytes.ofHex("f0f1f2f3f4f5f6f7f8f9");
	var expectedPrk1 = "077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5";
	var expectedOkm1 = "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865";

	var prk1 = Hkdf.extractSha256(salt1, ikm1);
	if (prk1.length != 32 || prk1.toHex() != expectedPrk1)
		return 1;
	var okm1 = Hkdf.expandSha256(prk1, info1, 42);
	if (okm1.length != 42 || okm1.toHex() != expectedOkm1)
		return 2;
	var oneshot1 = Hkdf.sha256(ikm1, 42, salt1, info1);
	if (oneshot1.length != 42 || oneshot1.toHex() != expectedOkm1)
		return 3;

	// 2. Official RFC 5869 Test Case 2 (SHA-256, longer inputs/outputs: 80-byte inputs, 82-byte OKM).
	var ikm2 = sequential(0x00, 80);
	var salt2 = sequential(0x60, 80);
	var info2 = sequential(0xb0, 80);
	var expectedPrk2 = "06a6b88c5853361a06104c9ceb35b45cef760014904671014a193f40c15fc244";
	var expectedOkm2 = "b11e398dc80327a1c8e7f78c596a49344f012eda2d4efad8a050cc4c19afa97c"
		+ "59045a99cac7827271cb41c65e590e09da3275600c2f09b8367793a9aca3db71"
		+ "cc30c58179ec3e87c14c01d5c1f3434f1d87";

	var prk2 = Hkdf.extractSha256(salt2, ikm2);
	if (prk2.length != 32 || prk2.toHex() != expectedPrk2)
		return 4;
	var okm2 = Hkdf.expandSha256(prk2, info2, 82);
	if (okm2.length != 82 || okm2.toHex() != expectedOkm2)
		return 5;
	var oneshot2 = Hkdf.sha256(ikm2, 82, salt2, info2);
	if (oneshot2.length != 82 || oneshot2.toHex() != expectedOkm2)
		return 6;

	// 3. Official RFC 5869 Test Case 3 (SHA-256, zero-length salt/info and omitted optional args).
	var ikm3 = repeated(0x0b, 22);
	var empty = Bytes.alloc(0);
	var expectedPrk3 = "19ef24a32c717b167f33a91d6f648bdf96596776afdb6377ac434c1c293ccb04";
	var expectedOkm3 = "8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8";

	var prk3 = Hkdf.extractSha256(empty, ikm3);
	if (prk3.length != 32 || prk3.toHex() != expectedPrk3)
		return 7;
	var okm3 = Hkdf.expandSha256(prk3, empty, 42);
	if (okm3.length != 42 || okm3.toHex() != expectedOkm3)
		return 8;
	var oneshot3Explicit = Hkdf.sha256(ikm3, 42, empty, empty);
	if (oneshot3Explicit.length != 42 || oneshot3Explicit.toHex() != expectedOkm3)
		return 9;
	var oneshot3Default = Hkdf.sha256(ikm3, 42);
	if (oneshot3Default.length != 42 || oneshot3Default.toHex() != expectedOkm3)
		return 10;

	// Zero-length expand returns empty Bytes.
	if (Hkdf.expandSha256(prk1, info1, 0).length != 0)
		return 11;

	// 4. Hkdf.blake3: one-shot vs extractBlake3 + expandBlake3 consistency & multi-block (length = 70).
	var b3Prk = Hkdf.extractBlake3(salt1, ikm1);
	if (b3Prk.length != 32)
		return 12;
	if (!Hmac.constantTimeEquals(b3Prk, Hmac.blake3(salt1, ikm1)))
		return 13;
	var b3Expanded = Hkdf.expandBlake3(b3Prk, info1, 70);
	var b3Oneshot = Hkdf.blake3(ikm1, 70, salt1, info1);
	if (b3Expanded.length != 70 || b3Oneshot.length != 70)
		return 14;
	if (!Hmac.constantTimeEquals(b3Expanded, b3Oneshot))
		return 15;
	// Verify prefix consistency: first 32 bytes match single-block expand, and empty salt defaults to 32 zero bytes.
	var b3Prefix = Hkdf.expandBlake3(b3Prk, info1, 32);
	if (!Hmac.constantTimeEquals(b3Prefix, b3Expanded.sub(0, 32)))
		return 16;
	var b3Default = Hkdf.blake3(ikm3, 70);
	var b3Empty = Hkdf.expandBlake3(Hkdf.extractBlake3(empty, ikm3), empty, 70);
	if (!Hmac.constantTimeEquals(b3Default, b3Empty))
		return 17;

	// 5. Official PBKDF2-HMAC-SHA256 test vectors (verified against Python hashlib.pbkdf2_hmac).
	var pwd = Bytes.ofString("password");
	var salt = Bytes.ofString("salt");
	if (Pbkdf2.sha256(pwd, salt, 1, 32).toHex()
		!= "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b")
		return 18;
	if (Pbkdf2.sha256(pwd, salt, 2, 32).toHex()
		!= "ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43")
		return 19;
	if (Pbkdf2.sha256(pwd, salt, 4096, 32).toHex()
		!= "c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a")
		return 20;
	var longPwd = Bytes.ofString("passwordPASSWORDpassword");
	var longSalt = Bytes.ofString("saltSALTsaltSALTsaltSALTsaltSALTsalt");
	var dk40 = Pbkdf2.sha256(longPwd, longSalt, 4096, 40);
	if (dk40.length != 40
		|| dk40.toHex() != "348c89dbcbd32b2f32d814b8116e84cf2b17347ebc1800181c4e2a1fb8dd53e1c635518c7dac47e9")
		return 21;
	if (Pbkdf2.sha256(pwd, salt, 1, 0).length != 0)
		return 22;

	// 6. Pbkdf2.blake3 determinism + multi-block (keyLength = 40).
	var pb3a = Pbkdf2.blake3(pwd, salt, 16, 40);
	var pb3b = Pbkdf2.blake3(pwd, salt, 16, 40);
	if (pb3a.length != 40 || !Hmac.constantTimeEquals(pb3a, pb3b))
		return 23;
	var pb3Prefix = Pbkdf2.blake3(pwd, salt, 16, 32);
	if (!Hmac.constantTimeEquals(pb3Prefix, pb3a.sub(0, 32)))
		return 24;
	var pb3DiffSalt = Pbkdf2.blake3(pwd, Bytes.ofString("salt2"), 16, 40);
	if (Hmac.constantTimeEquals(pb3a, pb3DiffSalt))
		return 25;

	// 7. Error handling: Hkdf.expandSha256 and Pbkdf2.sha256 throw std.RuntimeError(InvalidLength, ...).
	var caughtNegExpand = false;
	try {
		Hkdf.expandSha256(prk1, info1, -1);
	} catch (e:RuntimeError) {
		caughtNegExpand = e.kind == RuntimeErrorKind.InvalidLength;
	}
	if (!caughtNegExpand)
		return 26;

	var caughtTooLongExpand = false;
	try {
		Hkdf.expandSha256(prk1, info1, 255 * 32 + 1);
	} catch (e:RuntimeError) {
		caughtTooLongExpand = e.kind == RuntimeErrorKind.InvalidLength;
	}
	if (!caughtTooLongExpand)
		return 27;

	var caughtShortPrk = false;
	try {
		Hkdf.expandSha256(Bytes.alloc(31), info1, 32);
	} catch (e:RuntimeError) {
		caughtShortPrk = e.kind == RuntimeErrorKind.InvalidLength;
	}
	if (!caughtShortPrk)
		return 28;

	var caughtZeroIter = false;
	try {
		Pbkdf2.sha256(pwd, salt, 0, 32);
	} catch (e:RuntimeError) {
		caughtZeroIter = e.kind == RuntimeErrorKind.InvalidLength;
	}
	if (!caughtZeroIter)
		return 29;

	var caughtNegIter = false;
	try {
		Pbkdf2.sha256(pwd, salt, -5, 32);
	} catch (e:RuntimeError) {
		caughtNegIter = e.kind == RuntimeErrorKind.InvalidLength;
	}
	if (!caughtNegIter)
		return 30;

	var caughtNegKeyLen = false;
	try {
		Pbkdf2.sha256(pwd, salt, 1, -1);
	} catch (e:RuntimeError) {
		caughtNegKeyLen = e.kind == RuntimeErrorKind.InvalidLength;
	}
	if (!caughtNegKeyLen)
		return 31;

	return 42;
}
