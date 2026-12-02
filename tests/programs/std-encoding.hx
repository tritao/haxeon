import std.bytes.Bytes;
import std.encoding.Base64;
import std.encoding.DecodeError;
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
	return 42;
}

/** Whether `result` failed as `Invalid` at the code point `column` of `text`. */
function invalidAt<T>(text:String, result:Result<T, DecodeError>, column:Int):Bool
	return switch result {
		case Err(Invalid(at)): text.slice(text.startIndex(), at).codePointCount() == column;
		default: false;
	};
