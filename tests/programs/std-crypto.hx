// std.crypto.Blake3, std.crypto.Hmac, and std.crypto.Uuid.
import std.RuntimeError;
import std.RuntimeErrorKind;
import std.bytes.Bytes;
import std.crypto.Blake3;
import std.crypto.Hmac;
import std.crypto.Uuid;

function blake3Input(length:Int):Bytes {
	var bytes = Bytes.alloc(length);
	for (i in 0...length)
		bytes.set(i, i % 251);
	return bytes;
}

function repeated(byte:Int, length:Int):Bytes {
	var bytes = Bytes.alloc(length);
	bytes.fill(0, length, byte);
	return bytes;
}

function main():Int {
	// 1. Official BLAKE3-256 test vectors across scalar and multi-chunk SIMD (4/8/16-way) boundaries.
	var blake3Cases:Array<{length:Int, hex:String}> = [
		{length: 0, hex: "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262"},
		{length: 1, hex: "2d3adedff11b61f14c886e35afa036736dcd87a74d27b5c1510225d0f592e213"},
		{length: 63, hex: "e9bc37a594daad83be9470df7f7b3798297c3d834ce80ba85d6e207627b7db7b"},
		{length: 64, hex: "4eed7141ea4a5cd4b788606bd23f46e212af9cacebacdc7d1f4c6dc7f2511b98"},
		{length: 65, hex: "de1e5fa0be70df6d2be8fffd0e99ceaa8eb6e8c93a63f2d8d1c30ecb6b263dee"},
		{length: 1023, hex: "10108970eeda3eb932baac1428c7a2163b0e924c9a9e25b35bba72b28f70bd11"},
		{length: 1024, hex: "42214739f095a406f3fc83deb889744ac00df831c10daa55189b5d121c855af7"},
		{length: 1025, hex: "d00278ae47eb27b34faecf67b4fe263f82d5412916c1ffd97c8cb7fb814b8444"},
		{length: 2048, hex: "e776b6028c7cd22a4d0ba182a8bf62205d2ef576467e838ed6f2529b85fba24a"},
		{length: 2049, hex: "5f4d72f40d7a5f82b15ca2b2e44b1de3c2ef86c426c95c1af0b6879522563030"},
		{length: 3072, hex: "b98cb0ff3623be03326b373de6b9095218513e64f1ee2edd2525c7ad1e5cffd2"},
		{length: 4096, hex: "015094013f57a5277b59d8475c0501042c0b642e531b0a1c8f58d2163229e969"},
		{length: 5120, hex: "9cadc15fed8b5d854562b26a9536d9707cadeda9b143978f319ab34230535833"},
		{length: 6144, hex: "3e2e5b74e048f3add6d21faab3f83aa44d3b2278afb83b80b3c35164ebeca205"},
		{length: 7168, hex: "61da957ec2499a95d6b8023e2b0e604ec7f6b50e80a9678b89d2628e99ada77a"},
		{length: 8192, hex: "aae792484c8efe4f19e2ca7d371d8c467ffb10748d8a5a1ae579948f718a2a63"},
		{length: 16384, hex: "f875d6646de28985646f34ee13be9a576fd515f76b5b0a26bb324735041ddde4"},
		{length: 31744, hex: "62b6960e1a44bcc1eb1a611a8d6235b6b4b78f32e7abc4fb4c6cdcce94895c47"},
		{length: 32768, hex: "162183d1f9184474f5a5c9e6224e66720cdb6523f822e52d9b1efa30893f48f9"},
		{length: 65536, hex: "68d647e619a930e7b1082f74f334b0c65a315725569bdc123f0ee11881717bfe"},
		{length: 102400, hex: "bc3e3d41a1146b069abffad3c0d44860cf664390afce4d9661f7902e7943e085"}
	];
	var dataMax = blake3Input(102400);
	for (entry in blake3Cases) {
		var input = entry.length == dataMax.length ? dataMax : dataMax.sub(0, entry.length);
		var digest = Blake3.digest(input);
		if (digest.length != 32 || digest.toHex() != entry.hex)
			return 1;
		// Incremental one-update must match one-shot across every boundary.
		var inc = new Hasher();
		inc.update(input);
		if (inc.finalize().toHex() != entry.hex)
			return 36;
	}

	// 2. Streaming Blake3.Hasher: chunk sizes, updateSlice, non-destructive finalize, clone, reset.
	var data2049 = dataMax.sub(0, 2049);
	var expected2049 = "5f4d72f40d7a5f82b15ca2b2e44b1de3c2ef86c426c95c1af0b6879522563030";
	var chunkSizes = [1, 7, 63, 64, 1000, 1024];
	for (chunk in chunkSizes) {
		var hasher = new Hasher();
		var pos = 0;
		while (pos < data2049.length) {
			var take = data2049.length - pos;
			if (take > chunk)
				take = chunk;
			hasher.updateSlice(data2049, pos, take);
			pos += take;
		}
		if (hasher.finalize().toHex() != expected2049)
			return 2;
		// Non-destructive finalize returns the same digest twice.
		if (hasher.finalize().toHex() != expected2049)
			return 3;
	}

	// Multi-chunk SIMD streaming with odd/misaligned chunk sizes, zero-length slices, and mid-stream clone/reset.
	var expected102400 = "bc3e3d41a1146b069abffad3c0d44860cf664390afce4d9661f7902e7943e085";
	var largeChunkSizes = [137, 1023, 4097, 8193, 16385, 32768];
	for (chunk in largeChunkSizes) {
		var hasher = new Hasher();
		hasher.update(Bytes.alloc(0));
		var pos = 0;
		while (pos < dataMax.length) {
			var take = dataMax.length - pos;
			if (take > chunk)
				take = chunk;
			hasher.updateSlice(dataMax, pos, 0);
			hasher.updateSlice(dataMax, pos, take);
			pos += take;
		}
		if (hasher.finalize().toHex() != expected102400)
			return 37;
		if (hasher.finalize().toHex() != expected102400)
			return 38;
	}

	// Mid-stream clone across multi-chunk unaligned SIMD subtree boundary (17000 bytes).
	var wideStream = new Hasher();
	wideStream.updateSlice(dataMax, 0, 17000);
	var wideMidHex = wideStream.finalize().toHex();
	if (wideMidHex != Blake3.digest(dataMax.sub(0, 17000)).toHex())
		return 39;
	var wideFork = wideStream.clone();
	wideStream.updateSlice(dataMax, 17000, dataMax.length - 17000);
	wideFork.update(Bytes.ofString("simd-fork-tail"));
	if (wideStream.finalize().toHex() != expected102400)
		return 40;
	var expectedWideFork = Bytes.alloc(17000 + 14);
	expectedWideFork.blit(0, dataMax, 0, 17000);
	expectedWideFork.blit(17000, Bytes.ofString("simd-fork-tail"), 0, 14);
	if (wideFork.finalize().toHex() != Blake3.digest(expectedWideFork).toHex())
		return 41;
	wideStream.reset();
	if (wideStream.finalize().toHex() != "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262")
		return 43;
	wideStream.updateSlice(dataMax, 0, 16384);
	if (wideStream.finalize().toHex() != "f875d6646de28985646f34ee13be9a576fd515f76b5b0a26bb324735041ddde4")
		return 44;

	// Non-destructive finalize mid-stream + clone divergence + reset.
	var stream = new Hasher();
	stream.updateSlice(data2049, 0, 1024);
	if (stream.finalize().toHex() != "42214739f095a406f3fc83deb889744ac00df831c10daa55189b5d121c855af7")
		return 4;
	var forked = stream.clone();
	stream.updateSlice(data2049, 1024, 1025);
	forked.update(Bytes.ofString("diverged"));
	if (stream.finalize().toHex() != expected2049)
		return 5;
	var expectedForkedInput = Bytes.alloc(1024 + 8);
	expectedForkedInput.blit(0, data2049, 0, 1024);
	expectedForkedInput.blit(1024, Bytes.ofString("diverged"), 0, 8);
	if (forked.finalize().toHex() != Blake3.digest(expectedForkedInput).toHex())
		return 6;

	stream.reset();
	if (stream.finalize().toHex() != "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262")
		return 7;
	stream.update(blake3Input(64));
	if (stream.finalize().toHex() != "4eed7141ea4a5cd4b788606bd23f46e212af9cacebacdc7d1f4c6dc7f2511b98")
		return 8;

	// Invalid updateSlice bounds throw RuntimeError.
	var caughtNegative = false;
	try {
		stream.updateSlice(data2049, 0, -1);
	} catch (e:RuntimeError) {
		caughtNegative = e.kind == RuntimeErrorKind.InvalidLength;
	}
	if (!caughtNegative)
		return 9;

	var caughtOob = false;
	try {
		stream.updateSlice(data2049, 2000, 100);
	} catch (e:RuntimeError) {
		caughtOob = e.kind == RuntimeErrorKind.IndexOutOfBounds;
	}
	if (!caughtOob)
		return 10;

	// 3. Official RFC 4231 HMAC-SHA256 test vectors (cases 1, 2, 3, 4, 6, 7).
	if (Hmac.sha256(repeated(0x0b, 20), Bytes.ofString("Hi There")).toHex()
		!= "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7")
		return 11;
	if (Hmac.sha256(Bytes.ofString("Jefe"), Bytes.ofString("what do ya want for nothing?")).toHex()
		!= "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
		return 12;
	if (Hmac.sha256(repeated(0xaa, 20), repeated(0xdd, 50)).toHex()
		!= "773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe")
		return 13;
	var case4Key = Bytes.alloc(25);
	for (i in 0...25)
		case4Key.set(i, i + 1);
	if (Hmac.sha256(case4Key, repeated(0xcd, 50)).toHex()
		!= "82558a389a443c0ea4cc819899f2083a85f0faa3e578f8077a2e3ff46729665b")
		return 14;
	if (Hmac.sha256(repeated(0xaa, 131),
		Bytes.ofString("Test Using Larger Than Block-Size Key - Hash Key First")).toHex()
		!= "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54")
		return 15;
	if (Hmac.sha256(repeated(0xaa, 131),
		Bytes.ofString("This is a test using a larger than block-size key and a larger than block-size data. The key needs to be hashed before being used by the HMAC algorithm."))
		.toHex() != "9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2")
		return 16;

	// 4. HMAC-BLAKE3 consistency (short key, exact block key, long key, empty).
	var b3Keys = [Bytes.alloc(0), Bytes.ofString("secret-key"), repeated(0x42, 64), repeated(0xaa, 131)];
	var b3Msg = Bytes.ofString("hmac-blake3-message");
	for (key in b3Keys) {
		var tag = Hmac.blake3(key, b3Msg);
		if (tag.length != 32)
			return 17;
		// Cross-check against manual RFC 2104 using one-shot Blake3.digest.
		var kBlock = Bytes.alloc(64);
		if (key.length > 64) {
			var kh = Blake3.digest(key);
			kBlock.blit(0, kh, 0, 32);
		} else if (key.length > 0) {
			kBlock.blit(0, key, 0, key.length);
		}
		var innerBuf = Bytes.alloc(64 + b3Msg.length);
		for (i in 0...64)
			innerBuf.set(i, kBlock.get(i) ^ 0x36);
		innerBuf.blit(64, b3Msg, 0, b3Msg.length);
		var innerHash = Blake3.digest(innerBuf);
		var outerBuf = Bytes.alloc(64 + 32);
		for (i in 0...64)
			outerBuf.set(i, kBlock.get(i) ^ 0x5c);
		outerBuf.blit(64, innerHash, 0, 32);
		var expectedTag = Blake3.digest(outerBuf);
		if (!Hmac.constantTimeEquals(tag, expectedTag))
			return 18;
	}

	// 5. Hmac.constantTimeEquals edge cases.
	var eqA = Bytes.ofHex("0102030405060708");
	var eqB = Bytes.ofHex("0102030405060708");
	var diffFirst = Bytes.ofHex("0002030405060708");
	var diffLast = Bytes.ofHex("0102030405060709");
	var shorter = Bytes.ofHex("01020304050607");
	if (!Hmac.constantTimeEquals(eqA, eqB))
		return 19;
	if (!Hmac.constantTimeEquals(Bytes.alloc(0), Bytes.alloc(0)))
		return 20;
	if (Hmac.constantTimeEquals(eqA, diffFirst) || Hmac.constantTimeEquals(eqA, diffLast)
		|| Hmac.constantTimeEquals(eqA, shorter))
		return 21;

	// 6. Uuid.v4(), Uuid.v7(), Uuid.parse() <-> Uuid.format() round-trip, version/variant bits, error handling.
	var v4a = Uuid.v4();
	var v4b = Uuid.v4();
	if (v4a == v4b)
		return 22;
	var v4Bytes = switch Uuid.parse(v4a) {
		case Ok(b): b;
		case Err(_): return 23;
	};
	if (v4Bytes.length != 16)
		return 24;
	if ((v4Bytes.get(6) & 0xF0) != 0x40 || (v4Bytes.get(8) & 0xC0) != 0x80)
		return 25;
	if (Uuid.format(v4Bytes) != v4a)
		return 26;

	var v7a = Uuid.v7();
	var v7b = Uuid.v7();
	if (v7a == v7b)
		return 27;
	var v7Bytes = switch Uuid.parse(v7a) {
		case Ok(b): b;
		case Err(_): return 28;
	};
	if (v7Bytes.length != 16)
		return 29;
	if ((v7Bytes.get(6) & 0xF0) != 0x70 || (v7Bytes.get(8) & 0xC0) != 0x80)
		return 30;
	if (Uuid.format(v7Bytes) != v7a)
		return 31;

	// Case-insensitive parse + lowercase canonical format round-trip.
	var upper = "550E8400-E29B-41D4-A716-446655440000";
	var lower = "550e8400-e29b-41d4-a716-446655440000";
	var parsed = switch Uuid.parse(upper) {
		case Ok(b): b;
		case Err(_): return 32;
	};
	if (Uuid.format(parsed) != lower || parsed.toHex() != "550e8400e29b41d4a716446655440000")
		return 33;

	// Invalid UUID parse rejection.
	var invalidUuids = [
		"",
		"550e8400-e29b-41d4-a716-44665544000",
		"550e8400-e29b-41d4-a716-4466554400000",
		"550e8400e29b-41d4-a716-446655440000-",
		"550e8400_e29b_41d4_a716_446655440000",
		"550e8400-e29b-41d4-a716-44665544000g",
		"550e8400-e29b-41d4-a716-44665544000Z",
		"550e8400-e29b-41d4-a716-4466554400é"
	];
	for (bad in invalidUuids) {
		switch Uuid.parse(bad) {
			case Ok(_): return 34;
			case Err(_):
		}
	}

	// Invalid format length throws RuntimeError.
	var caughtFormat = false;
	try {
		Uuid.format(Bytes.alloc(15));
	} catch (e:RuntimeError) {
		caughtFormat = e.kind == RuntimeErrorKind.InvalidLength;
	}
	if (!caughtFormat)
		return 35;

	return 42;
}
