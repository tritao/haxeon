import std.bytes.Bytes;
import std.encoding.Base64;
import std.encoding.DecodeError;
import std.encoding.Hex;
import std.encoding.Url;

// std.encoding: Base64 in both alphabets (RFC 4648's test vectors) and URL components, each decode saying why it fails.
function main():Int {
	var vectors = [
		"" => "",
		"f" => "Zg==",
		"fo" => "Zm8=",
		"foo" => "Zm9v",
		"foob" => "Zm9vYg==",
		"fooba" => "Zm9vYmE=",
		"foobar" => "Zm9vYmFy"
	];
	for (plain => encoded in vectors) {
		if (Base64.encode(Bytes.ofString(plain)) != encoded)
			return 1;
		if (Base64.decode(encoded).unwrap().toString() != plain)
			return 2;
		// Without padding the same text decodes.
		if (Base64.decode(StringTools.replace(encoded, "=", "")).unwrap().toString() != plain)
			return 3;
	}
	var binary = Bytes.alloc(3);
	binary.set(0, 0xFB);
	binary.set(1, 0xFF);
	binary.set(2, 0xBF);
	if (Base64.encode(binary) != "+/+/" || Base64.encode(binary, UrlSafe) != "-_-_"
		|| Base64.encode(Bytes.ofString("f"), UrlSafe, false) != "Zg")
		return 4;
	if (Base64.decode("-_-_", UrlSafe).unwrap().compare(binary) != 0)
		return 5;
	if (!invalidAt("Zm9v!", Base64.decode("Zm9v!"), 4) || !invalidAt("Zm=v", Base64.decode("Zm=v"), 2)
		|| !Base64.decode("Zm9vY").match(Err(Truncated)) || !invalidAt("-_-_", Base64.decode("-_-_"), 0))
		return 6;
	if (!invalidAt("Zm9vé", Base64.decode("Zm9vé"), 4))
		return 106;
	// Haxe's Base64 is the same codec, throwing where it fails.
	if (haxe.crypto.Base64.encode(Bytes.ofString("foo")) != "Zm9v"
		|| haxe.crypto.Base64.decode("Zm9v").toString() != "foo")
		return 7;

	if (Url.encodeComponent("a b&c=d/é~") != "a%20b%26c%3Dd%2F%C3%A9~" || Url.encodeComponent("") != "")
		return 8;
	if (Url.decodeComponent("a%20b%26c%3Dd%2F%C3%A9~").unwrap() != "a b&c=d/é~"
		|| Url.decodeComponent("a+b").unwrap() != "a+b"
		|| Url.decodeComponent("%e2%82%ac").unwrap() != "€")
		return 9;
	if (!invalidAt("100%", Url.decodeComponent("100%"), 3) || !invalidAt("%G0", Url.decodeComponent("%G0"), 0)
		|| !Url.decodeComponent("%FF").match(Err(NotUtf8)) || !Url.decodeComponent("%C0%80").match(Err(NotUtf8))
		|| !Url.decodeComponent("%ED%A0%80").match(Err(NotUtf8)))
		return 10;
	// A bad escape after non-ASCII text is at its code point, whatever the text is stored as.
	if (!invalidAt("é😀%G0", Url.decodeComponent("é😀%G0"), 2) || !invalidAt("é100%", Url.decodeComponent("é100%"), 4))
		return 110;

	// Base64 URL-safe convenience wrappers (`encodeUrl`, `decodeUrl`).
	if (Base64.encodeUrl(binary) != "-_-_" || Base64.encodeUrl(Bytes.ofString("f")) != "Zg"
		|| Base64.encodeUrl(Bytes.ofString("f"), true) != "Zg=="
		|| Base64.encodeUrl(Bytes.ofString("fo")) != "Zm8"
		|| Base64.encodeUrl(Bytes.ofString("fo"), true) != "Zm8=")
		return 11;
	if (Base64.decodeUrl("-_-_").unwrap().compare(binary) != 0
		|| Base64.decodeUrl("Zg").unwrap().toString() != "f"
		|| Base64.decodeUrl("Zg==").unwrap().toString() != "f"
		|| !invalidAt("+/+/", Base64.decodeUrl("+/+/"), 0)
		|| !Base64.decodeUrl("Zm9vY").match(Err(Truncated)))
		return 12;

	// Full 0..255 byte range round-trip through Base64 (standard and URL-safe, padded and unpadded) and Hex.
	var allBytes = Bytes.alloc(256);
	for (i in 0...256)
		allBytes.set(i, i);
	if (Base64.decode(Base64.encode(allBytes)).unwrap().compare(allBytes) != 0
		|| Base64.decodeUrl(Base64.encodeUrl(allBytes)).unwrap().compare(allBytes) != 0
		|| Base64.decodeUrl(Base64.encodeUrl(allBytes, true)).unwrap().compare(allBytes) != 0)
		return 13;

	// Hex lowercase/uppercase encode, mixed-case decode, empty bytes, full 0..255 range, and error reporting.
	if (Hex.encode(Bytes.alloc(0)) != "" || Hex.encodeUpper(Bytes.alloc(0)) != ""
		|| Hex.decode("").unwrap().length != 0)
		return 14;
	if (Hex.encode(Bytes.ofString("foobar")) != "666f6f626172"
		|| Hex.encodeUpper(Bytes.ofString("foobar")) != "666F6F626172")
		return 15;
	var mixed = Hex.decode("00aBcDeF7f80Ff").unwrap();
	if (mixed.length != 7 || mixed.get(0) != 0x00 || mixed.get(1) != 0xAB || mixed.get(2) != 0xCD
		|| mixed.get(3) != 0xEF || mixed.get(4) != 0x7F || mixed.get(5) != 0x80 || mixed.get(6) != 0xFF)
		return 16;
	var allHexLower = Hex.encode(allBytes);
	var allHexUpper = Hex.encodeUpper(allBytes);
	if (allHexLower.byteLength() != 512 || allHexUpper.byteLength() != 512
		|| Hex.decode(allHexLower).unwrap().compare(allBytes) != 0
		|| Hex.decode(allHexUpper).unwrap().compare(allBytes) != 0)
		return 17;
	if (!Hex.decode("a").match(Err(Truncated)) || !Hex.decode("abc").match(Err(Truncated)))
		return 18;
	if (!invalidAt("0g", Hex.decode("0g"), 1) || !invalidAt("zz", Hex.decode("zz"), 0)
		|| !invalidAt("ab!", Hex.decode("ab!"), 2) || !invalidAt("abé", Hex.decode("abé"), 2))
		return 19;
	return 42;
}

/** Whether `result` failed as `Invalid` at the code point `column` of `text`. */
function invalidAt<T>(text:String, result:Result<T, DecodeError>, column:Int):Bool
	return switch result {
		case Err(Invalid(at)): text.slice(text.startIndex(), at).codePointCount() == column;
		default: false;
	};
