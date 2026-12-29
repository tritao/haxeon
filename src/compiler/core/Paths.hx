package compiler.core;

import compiler.core.ByteText;
import haxe.io.Path;

/**
 * Canonical path normalization shared by the compiler, language service, and LSP layer so
 * Windows separator and drive-letter/case differences never cause map-key or lookup mismatches.
 */
class Paths {
	static final windows:Bool = Sys.systemName() == "Windows";

	/**
	 * Normalizes separators to `/` and collapses `.`, `..`, and redundant slashes while preserving
	 * original casing (for display, URIs, and source paths) and leading `//` UNC/device prefixes.
	 * Returns `path` unchanged without allocating when it is already normalized.
	 */
	public static function normalize(path:String):String {
		if (path.isEmpty())
			return path;
		var cleaned = path.contains("\\") ? StringTools.replace(path, "\\", "/") : path;
		if (StringTools.startsWith(cleaned, "//./")) {
			if (!needsPathNormalize(cleaned, 3))
				return cleaned;
			var rest = Path.normalize(cleaned.removePrefix("//."));
			return StringTools.startsWith(rest, "/") ? "//." + rest : "//./" + rest;
		}
		var unc = isUnc(cleaned);
		if (!needsPathNormalize(cleaned, unc ? 1 : 0))
			return cleaned;
		if (unc) {
			var normalized = Path.normalize(cleaned.removePrefix("/"));
			return StringTools.startsWith(normalized, "/") ? "/" + normalized : "//" + normalized;
		}
		return Path.normalize(cleaned);
	}

	/**
	 * Canonical map-key spelling for comparing filesystem paths across platforms: normalized `/`
	 * separators, and lowercased on Windows where paths are case-insensitive.
	 */
	public static function key(path:String):String {
		var normalized = normalize(path);
		return windows ? toLowerIfNeeded(normalized) : normalized;
	}

	/**
	 * A key for a path returned by `FileSystem.fullPath`. POSIX realpath already resolved the segments.
	 * A backslash still needs our separator policy, and Windows keys also need case folding.
	 */
	public static function resolvedKey(resolved:String):String
		return !windows && !resolved.contains("\\") ? resolved : key(resolved);

	/** Whether two paths name the same normalized location (case-insensitive on Windows). */
	public static function equals(first:String, second:String):Bool
		return first == second || key(first) == key(second);

	/**
	 * Whether `candidateKey` equals `rootKey` or lies strictly beneath it, where both arguments
	 * are already canonical keys from `Paths.key`. Builds no text.
	 */
	public static function keyContains(rootKey:String, candidateKey:String):Bool {
		if (rootKey.isEmpty())
			return candidateKey.isEmpty();
		if (candidateKey == rootKey)
			return true;
		if (!StringTools.startsWith(candidateKey, rootKey))
			return false;
		return StringTools.endsWith(rootKey, "/")
			|| (candidateKey.byteLength() > rootKey.byteLength() && ByteText.at(candidateKey,
			rootKey.byteLength()) == "/".code);
	}

	/** Whether `path` starts with a Windows UNC/extended prefix (`//host/...`, `//?/C:/...`) rather than `///...`. */
	static inline function isUnc(path:String):Bool
		return path.byteLength() >= 3 && path.startsWith("//") && !path.startsWith("///");

	/** Whether `path` has a `//`, trailing `/`, or `.` / `..` segment that `Path.normalize` would change. */
	static function needsPathNormalize(path:String, startIndex:Int = 0):Bool {
		var length = path.byteLength();
		if (length > 1 && ByteText.at(path, length - 1) == "/".code)
			return true;
		var index = startIndex;
		while (index < length) {
			var code = ByteText.at(path, index);
			if (code == "/".code) {
				if (index + 1 < length && ByteText.at(path, index + 1) == "/".code)
					return true;
			} else if (code == ".".code
				&& (index == 0 || ByteText.at(path, index - 1) == "/".code
				|| (index == 2 && ByteText.at(path, 1) == ":".code))) {
				var next = index + 1;
				if (next == length || ByteText.at(path, next) == "/".code)
					return true;
				if (ByteText.at(path, next) == ".".code
					&& (next + 1 == length || ByteText.at(path, next + 1) == "/".code))
					return true;
			}
			index++;
		}
		return false;
	}

	/** Avoids allocating a lowercase copy when `text` has no uppercase or non-ASCII characters. */
	static function toLowerIfNeeded(text:String):String {
		for (index in 0...text.byteLength()) {
			var code = ByteText.at(text, index);
			if ((code >= 128 || (code >= "A".code && code <= "Z".code)))
				return text.toLowerCase();
		}
		return text;
	}
}
