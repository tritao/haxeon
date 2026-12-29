package compiler.core;

import std.fs.Path as FsPath;
import std.process.Environment;
import std.process.OperatingSystem;
import std.text.TextIndex;

/**
 * Canonical path normalization shared by the compiler, language service, and LSP layer so
 * Windows separator and drive-letter/case differences never cause map-key or lookup mismatches.
 */
class Paths {
	static final windows:Bool = Environment.operatingSystem() == OperatingSystem.Windows;

	/**
	 * Normalizes separators to `/` and collapses `.`, `..`, and redundant slashes while preserving
	 * original casing (for display, URIs, and source paths) and leading `//` UNC/device prefixes.
	 * Returns `path` unchanged without allocating when it is already normalized; `""` stays `""`.
	 */
	public static function normalize(path:String):String {
		if (path.isEmpty())
			return path;
		var cleaned = path.contains("\\") ? path.replace("\\", "/") : path;
		if (cleaned.startsWith("//./")) {
			if (!needsPathNormalize(cleaned, 3))
				return cleaned;
			var rest = collapse(cleaned.removePrefix("//."));
			return rest.startsWith("/") ? "//." + rest : "//./" + rest;
		}
		return needsPathNormalize(cleaned, isUnc(cleaned) ? 1 : 0) ? collapse(cleaned) : cleaned;
	}

	/** Windows rules on every host, as text may name a drive or a share wherever it is read. */
	static inline function collapse(path:String):String
		return FsPath.ofSystem(path, true).collapsed(true).toString();

	/**
	 * `paths` joined with `/` and normalized, skipping the empty ones; an absolute one starts the result over. `.` when
	 * nothing is left.
	 */
	public static function join(paths:Array<String>):String {
		var result = "";
		for (path in paths) {
			if (path == "")
				continue;
			result = result == "" || isAbsolute(path) ? path : addTrailingSlash(result) + path;
		}
		return result == "" ? "." : normalize(result);
	}

	/** Whether `path` starts at a root: with `/` or `\`, or with a drive letter like `C:`. */
	public static function isAbsolute(path:String):Bool
		return path.startsWith("/") || path.startsWith("\\")
			|| path.byteLength() > 2 && path.utf8Bytes().get(1) == ":".code;

	/**
	 * `path` without its last part, as written: `a/b` for `a/b/c`, `""` when it has no separator. A root (`/`, `C:/`,
	 * `//server/share`) is its own directory, so a drive never comes out as `C:`, which names its working directory.
	 */
	public static function directory(path:String):String {
		var slash = lastSeparator(path);
		if (slash == null)
			return "";
		var slashed = path.contains("\\") ? path.replace("\\", "/") : path;
		var rootLength = FsPath.ofSystem(slashed, true).root(true).byteLength();
		var before = path.slice(path.startIndex(), slash);
		if (before.byteLength() >= rootLength)
			return before;
		// Both separators and ASCII root letters are one byte, so the root's length holds in `path` as written.
		var end = path.startIndex();
		while (path.slice(path.startIndex(), end).byteLength() < rootLength && end.isBefore(path.endIndex()))
			end = path.indexAfter(end);
		return path.slice(path.startIndex(), end);
	}

	/** The last part of `path`, after its last separator: `c` for `a/b/c`, `""` when it ends in one. */
	public static function withoutDirectory(path:String):String {
		var slash = lastSeparator(path);
		return slash == null ? path : path.slice(path.indexAfter(slash));
	}

	/** The extension of the last part, after its last `.`, or `""`. `.gitignore` has `gitignore`; `.` and `..` have none. */
	public static function extension(path:String):String {
		var name = withoutDirectory(path);
		if (name == "." || name == "..")
			return "";
		var dot = name.findLast(".");
		return dot == null ? "" : name.slice(name.indexAfter(dot));
	}

	/** `path` without its last part's extension. The directories `.` and `..` come back as `./` and `../`. */
	public static function withoutExtension(path:String):String {
		if (path == "." || path == "..")
			return path + "/";
		var dot = path.findLast("."), slash = lastSeparator(path);
		return dot == null || slash != null && dot.isBefore(slash) ? path : path.slice(path.startIndex(), dot);
	}

	/** `path` with the extension of its last part replaced by `ext`, or given one. */
	public static function withExtension(path:String, ext:String):String
		return withoutExtension(path) + "." + ext;

	/** `path` ending in a separator: the kind it already uses last, or `/`. */
	public static function addTrailingSlash(path:String):String {
		var slash = path.findLast("/"), backslash = path.findLast("\\");
		if (backslash != null && (slash == null || slash.isBefore(backslash)))
			return path.endsWith("\\") ? path : path + "\\";
		return path.endsWith("/") ? path : path + "/";
	}

	/**
	 * `path` without the separators it ends in, except a root's: `/` and `C:/` stay as they are, as `C:` alone names a drive's
	 * working directory. Build names beneath the result with `join` or `addTrailingSlash`, which add no second separator.
	 */
	public static function removeTrailingSlashes(path:String):String {
		var result = path;
		while ((result.endsWith("/") || result.endsWith("\\")) && result.byteLength() > 1
			&& !(result.byteLength() == 3 && result.utf8Bytes().get(1) == ":".code))
			result = result.slice(result.startIndex(), lastSeparator(result));
		return result;
	}

	static function lastSeparator(path:String):Null<TextIndex> {
		var slash = path.findLast("/"), backslash = path.findLast("\\");
		return backslash != null && (slash == null || slash.isBefore(backslash)) ? backslash : slash;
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
	 * A key for a path returned by `DiskFiles.fullPath`. POSIX realpath already resolved the segments.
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
		if (!candidateKey.startsWith(rootKey))
			return false;
		return rootKey.endsWith("/")
			|| (candidateKey.byteLength() > rootKey.byteLength()
			&& candidateKey.utf8Bytes().get(rootKey.byteLength()) == "/".code);
	}

	/** Whether `path` starts with a Windows UNC/extended prefix (`//host/...`, `//?/C:/...`) rather than `///...`. */
	static inline function isUnc(path:String):Bool
		return path.byteLength() >= 3 && path.startsWith("//") && !path.startsWith("///");

	/** Whether `path` has a `//`, trailing `/`, or `.` / `..` segment that collapsing would change. */
	static function needsPathNormalize(path:String, startIndex:Int = 0):Bool {
		var length = path.byteLength();
		if (length > 1 && path.utf8Bytes().get(length - 1) == "/".code)
			return true;
		var index = startIndex;
		while (index < length) {
			var code = path.utf8Bytes().get(index);
			if (code == "/".code) {
				if (index + 1 < length && path.utf8Bytes().get(index + 1) == "/".code)
					return true;
			} else if (code == ".".code
				&& (index == 0 || path.utf8Bytes().get(index - 1) == "/".code
				|| (index == 2 && path.utf8Bytes().get(1) == ":".code))) {
				var next = index + 1;
				if (next == length || path.utf8Bytes().get(next) == "/".code)
					return true;
				if (path.utf8Bytes().get(next) == ".".code
					&& (next + 1 == length || path.utf8Bytes().get(next + 1) == "/".code))
					return true;
			}
			index++;
		}
		return false;
	}

	/** Avoids allocating a lowercase copy when `text` has no uppercase or non-ASCII characters. */
	static function toLowerIfNeeded(text:String):String {
		for (index in 0...text.byteLength()) {
			var code = text.utf8Bytes().get(index);
			if ((code >= 128 || (code >= "A".code && code <= "Z".code)))
				return text.toLowerCase();
		}
		return text;
	}
}
