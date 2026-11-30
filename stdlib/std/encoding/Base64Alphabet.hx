package std.encoding;

/** The 64 characters Base64 writes its values with (`Base64.encode`, `Base64.decode`). */
enum Base64Alphabet {
	/** `A`-`Z`, `a`-`z`, `0`-`9`, `+` and `/` (RFC 4648 section 4). */
	Standard;

	/** `A`-`Z`, `a`-`z`, `0`-`9`, `-` and `_`, safe in URLs and file names (RFC 4648 section 5). */
	UrlSafe;
}
