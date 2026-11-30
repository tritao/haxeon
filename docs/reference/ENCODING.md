# Encodings

`std.encoding` writes bytes and text as text other systems read, and reads it back, saying why when it cannot.

```haxe
import std.bytes.Bytes;
import std.encoding.Base64;
import std.encoding.Url;

function main():Int {
	var token = Base64.encode(Bytes.ofString("user:secret"));
	var query = "q=" + Url.encodeComponent("a b&c");
	return switch Base64.decode(token) {
		case Ok(bytes): bytes.length;
		case Err(_): 0;
	}
}
```

## Base64

`Base64.encode(bytes, alphabet = Standard, padding = true)` writes each three bytes as four characters (RFC 4648), padding
the last group with `=` unless `padding` is false. `Standard` uses `+` and `/`; `UrlSafe` uses `-` and `_`, safe in URLs
and file names. `Base64.decode(text, alphabet = Standard)` reads padded and unpadded text alike and answers
`Result<Bytes, DecodeError>`: `Invalid(position)` for a character not of the alphabet or a `=` before the end, and
`Truncated` for a length no bytes give. Haxe's `haxe.crypto.Base64` is the same codec, throwing where it fails.

## URL components

`Url.encodeComponent(text)` writes text as one component of a URL (a path segment, a query's name or value): its UTF-8
bytes, each but `A`-`Z`, `a`-`z`, `0`-`9`, `-`, `.`, `_` and `~` written as `%` and two hexadecimal digits (RFC 3986).
`Url.decodeComponent(text)` reads it back: `Invalid(position)` for a `%` without two hexadecimal digits, `NotUtf8` when
the bytes are not UTF-8. A `+` stays a `+`; a form that writes spaces as `+` replaces them first.

## Hexadecimal

Bytes write and read hexadecimal themselves: `bytes.toHex()` and `Bytes.ofHex(text)` (see [BYTES.md](BYTES.md)).
