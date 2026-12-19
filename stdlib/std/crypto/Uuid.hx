package std.crypto;

import std.bytes.Bytes;
#if wasm
import std.random.Random;
#else
import std.random.SecureRandom;
#end
import std.RuntimeError;
import std.RuntimeErrorKind;
import std.time.Clock;

/*
 * Universally Unique Identifiers (RFC 9562), called as `Uuid.v4()`, `Uuid.v7()`, `Uuid.format(bytes)` and
 * `Uuid.parse(text)` after `import std.crypto.Uuid;`.
 */

#if wasm
internal var fallbackRng:Null<Random> = null;
internal var fallbackCounter:Int = 0;

internal function randomBytes16():Bytes {
	var rng = fallbackRng;
	if (rng == null) {
		rng = Random.fromEntropy();
		fallbackRng = rng;
	}
	fallbackCounter++;
	var bytes = Bytes.alloc(16);
	for (i in 0...4) {
		var word = rng.nextInt() ^ (fallbackCounter * 0x9E3779B9 + i * 0x85EBCA6B);
		bytes.set(i * 4, word & 0xFF);
		bytes.set(i * 4 + 1, (word >>> 8) & 0xFF);
		bytes.set(i * 4 + 2, (word >>> 16) & 0xFF);
		bytes.set(i * 4 + 3, (word >>> 24) & 0xFF);
	}
	return bytes;
}
#else
internal function randomBytes16():Bytes
	return SecureRandom.bytes(16);
#end

/** A random UUID v4 (RFC 9562) in canonical 36-character lowercase hexadecimal form. */
function v4():String {
	var bytes = randomBytes16();
	bytes.set(6, (bytes.get(6) & 0x0F) | 0x40);
	bytes.set(8, (bytes.get(8) & 0x3F) | 0x80);
	return format(bytes);
}

/** A Unix-epoch millisecond time-ordered UUID v7 (RFC 9562) in canonical 36-character lowercase hexadecimal form. */
function v7():String {
	var bytes = randomBytes16();
	var msFloat = (Clock.unixTime() * 1000.0).floor();
	if (msFloat < 0.0)
		msFloat = 0.0;
	var high16 = (msFloat / 4294967296.0).floor().toInt();
	var low32Float = msFloat - (high16:Float) * 4294967296.0;
	var mid16 = (low32Float / 65536.0).floor().toInt();
	var low16 = (low32Float - (mid16:Float) * 65536.0).toInt();
	bytes.set(0, (high16 >>> 8) & 0xFF);
	bytes.set(1, high16 & 0xFF);
	bytes.set(2, (mid16 >>> 8) & 0xFF);
	bytes.set(3, mid16 & 0xFF);
	bytes.set(4, (low16 >>> 8) & 0xFF);
	bytes.set(5, low16 & 0xFF);
	bytes.set(6, (bytes.get(6) & 0x0F) | 0x70);
	bytes.set(8, (bytes.get(8) & 0x3F) | 0x80);
	return format(bytes);
}

/** Formats 16 `bytes` into a canonical 36-character lowercase UUID string (`xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx`). */
function format(bytes:Bytes):String {
	if (bytes.length != 16)
		throw new RuntimeError(RuntimeErrorKind.InvalidLength,
			'UUID requires 16 bytes, got ${bytes.length}');
	var out = Bytes.alloc(36);
	var pos = 0;
	for (i in 0...16) {
		if (i == 4 || i == 6 || i == 8 || i == 10) {
			out.set(pos, "-".code);
			pos++;
		}
		var byte = bytes.get(i);
		out.set(pos, hexChar(byte >>> 4));
		out.set(pos + 1, hexChar(byte & 0x0F));
		pos += 2;
	}
	return out.getString(0, 36);
}

/** Parses a canonical 36-character UUID string (case-insensitive hexadecimal) into 16 bytes. */
function parse(text:String):Result<Bytes, String> {
	var raw = Bytes.ofString(text);
	if (raw.length != 36)
		return Err('UUID must be 36 bytes, got ${raw.length}');
	if (raw.get(8) != "-".code || raw.get(13) != "-".code || raw.get(18) != "-".code
		|| raw.get(23) != "-".code)
		return Err("UUID hyphens must be at positions 8, 13, 18, and 23");
	var out = Bytes.alloc(16);
	var pos = 0;
	for (i in 0...16) {
		if (i == 4 || i == 6 || i == 8 || i == 10)
			pos++;
		var hi = hexDigit(raw.get(pos));
		var lo = hexDigit(raw.get(pos + 1));
		if (hi < 0 || lo < 0)
			return Err('invalid hexadecimal digit in UUID at offset ${hi < 0 ? pos : pos + 1}');
		out.set(i, (hi << 4) | lo);
		pos += 2;
	}
	return Ok(out);
}

internal inline function hexChar(nibble:Int):Int
	return nibble < 10 ? ("0".code + nibble) : ("a".code + nibble - 10);

internal function hexDigit(code:Int):Int {
	if (code >= "0".code && code <= "9".code)
		return code - "0".code;
	if (code >= "a".code && code <= "f".code)
		return code - "a".code + 10;
	if (code >= "A".code && code <= "F".code)
		return code - "A".code + 10;
	return -1;
}
