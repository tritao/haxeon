package compiler.core;

import haxe.io.Path;

/**
 * Canonical path normalization shared by the compiler, language service, and LSP layer so
 * Windows separator and drive-letter/case differences never cause map-key or lookup mismatches.
 */
class Paths {
	static final windows:Bool = Sys.systemName() == "Windows";

	/**
	 * Normalizes separators to `/` and collapses `.`, `..`, and redundant slashes while preserving
	 * original casing (for display, URIs, and source paths). Returns `path` unchanged without
	 * allocating when it is already normalized.
	 */
	public static function normalize(path:String):String {
		if (path.length == 0)
			return path;
		var cleaned = path.indexOf("\\") >= 0 ? StringTools.replace(path, "\\", "/") : path;
		return needsPathNormalize(cleaned) ? Path.normalize(cleaned) : cleaned;
	}

	/**
	 * Canonical map-key spelling for comparing filesystem paths across platforms: normalized `/`
	 * separators, and lowercased on Windows where paths are case-insensitive.
	 */
	public static function key(path:String):String {
		var normalized = normalize(path);
		return windows ? toLowerIfNeeded(normalized) : normalized;
	}

	/** Whether two paths name the same normalized location (case-insensitive on Windows). */
	public static function equals(first:String, second:String):Bool
		return first == second || key(first) == key(second);

	/**
	 * Whether `candidateKey` equals `rootKey` or lies strictly beneath it, where both arguments
	 * are already canonical keys from `Paths.key`. Allocates nothing.
	 */
	public static function keyContains(rootKey:String, candidateKey:String):Bool {
		if (candidateKey == rootKey)
			return true;
		if (!StringTools.startsWith(candidateKey, rootKey))
			return false;
		return StringTools.endsWith(rootKey, "/")
			|| (candidateKey.length > rootKey.length && candidateKey.charCodeAt(rootKey.length) == "/".code);
	}

	/** Whether `path` has a `//`, trailing `/`, or `.` / `..` segment that `Path.normalize` would change. */
	static function needsPathNormalize(path:String):Bool {
		var length = path.length;
		if (length > 1 && path.charCodeAt(length - 1) == "/".code)
			return true;
		var index = 0;
		while (index < length) {
			var code = path.charCodeAt(index);
			if (code == "/".code) {
				if (index + 1 < length && path.charCodeAt(index + 1) == "/".code)
					return true;
			} else if (code == ".".code && (index == 0 || path.charCodeAt(index - 1) == "/".code)) {
				var next = index + 1;
				if (next == length || path.charCodeAt(next) == "/".code)
					return true;
				if (path.charCodeAt(next) == ".".code
					&& (next + 1 == length || path.charCodeAt(next + 1) == "/".code))
					return true;
			}
			index++;
		}
		return false;
	}

	/** Avoids allocating a lowercase copy when `text` has no uppercase or non-ASCII characters. */
	static function toLowerIfNeeded(text:String):String {
		for (index in 0...text.length) {
			var code = text.charCodeAt(index);
			if (code >= 128 || (code >= "A".code && code <= "Z".code))
				return text.toLowerCase();
		}
		return text;
	}
}
