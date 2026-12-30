package haxe.io;

/** Paths taken apart and put together as text, with `/` or `\` as separators, without looking at the filesystem. */
class Path {
	/**
	 * `path` without its last segment and the separator before it: `"a/b"` for `"a/b/c"`, `"/"` for `"/c"`, `""` when
	 * it has no separator.
	 */
	public static function directory(path:String):String {
		var separator = lastSeparator(path);
		if (separator < 0)
			return "";
		if (separator == 0)
			return path.utf8Bytes().take(1);
		return path.utf8Bytes().take(separator);
	}

	/**
	 * `path` without the extension of its last segment (from that segment's last "."). As in Haxe, "." and ".." are directories:
	 * they come back as "./" and "../".
	 */
	public static function withoutExtension(path:String):String {
		if (path == "." || path == "..")
			return path + "/";
		var dot = path.utf8Bytes().lastIndexOf(".");
		return dot > lastSeparator(path) ? path.utf8Bytes().take(dot) : path;
	}

	/** The last segment of `path`, after its last separator: `"c"` for `"a/b/c"`. */
	public static function withoutDirectory(path:String):String {
		var separator = lastSeparator(path);
		return separator < 0 ? path : path.utf8Bytes().drop(separator + 1);
	}

	/**
	 * `paths` joined with `/` and normalized, skipping the empty ones. An absolute path restarts the result from
	 * itself.
	 */
	public static function join(paths:Array<String>):String {
		var result = "";
		for (path in paths) {
			if (path == "")
				continue;
			if (result == "" || isAbsolute(path))
				result = path;
			else
				result += "/" + path;
		}
		return normalize(result);
	}

	/**
	 * `path` with `/` separators, without empty and `.` segments, and with each `..` removing the segment before it (an
	 * absolute path drops a `..` at its root). A drive letter is kept; `""` becomes `"."`.
	 */
	public static function normalize(path:String):String {
		if (isNormal(path))
			return path;
		if (path == "")
			return ".";
		var value = StringTools.replace(path, "\\", "/"), prefix = "", absolute = false;
		if (value.byteLength() >= 2 && value.utf8Bytes().get(1) == ":".code) {
			prefix = value.utf8Bytes().take(2);
			value = value.utf8Bytes().drop(2);
		}
		if (StringTools.startsWith(value, "/")) {
			absolute = true;
			while (StringTools.startsWith(value, "/"))
				value = value.utf8Bytes().drop(1);
		}
		var parts:Array<String> = [];
		for (part in value.split("/")) {
			if (part == "" || part == ".")
				continue;
			if (part == ".." && parts.length > 0 && parts[parts.length - 1] != "..")
				parts.pop();
			else if (part != ".." || !absolute)
				parts.push(part);
		}
		var result = parts.join("/");
		if (absolute)
			result = "/" + result;
		result = prefix + result;
		return result == "" ? (absolute ? "/" : ".") : result;
	}

	/**
	 * Whether `normalize` gives `path` back as it is, which most paths a program builds are: not empty, with no backslash, no
	 * drive, no empty, "." or ".." segment and no separator at the end, but for "/" itself.
	 */
	static function isNormal(path:String):Bool {
		var bytes = path.utf8Bytes(), length = bytes.length, start = 0;
		if (length == 0)
			return false;
		if (bytes.get(0) == "/".code) {
			if (length == 1)
				return true;
			start = 1;
		}
		for (index in start...length + 1) {
			var code = index < length ? bytes.get(index) : "/".code;
			if (code == "\\".code || code == ":".code && index == 1)
				return false;
			if (code == "/".code) {
				var size = index - start;
				if (size == 0 || bytes.get(start) == ".".code
					&& (size == 1 || size == 2 && bytes.get(start + 1) == ".".code))
					return false;
				start = index + 1;
			}
		}
		return true;
	}

	/** `path` ending in a separator: the one it already uses last, or "/"; "" becomes "/". */
	public static function addTrailingSlash(path:String):String {
		if (path == "")
			return "/";
		var slash = path.utf8Bytes().lastIndexOf("/"), backslash = path.utf8Bytes().lastIndexOf("\\");
		if (slash < backslash)
			return backslash != path.byteLength() - 1 ? path + "\\" : path;
		return slash != path.byteLength() - 1 ? path + "/" : path;
	}

	/** `path` without the separators it ends in. */
	public static function removeTrailingSlashes(path:String):String {
		var bytes = path.utf8Bytes(), end = bytes.length;
		while (end > 0 && (bytes.get(end - 1) == "/".code || bytes.get(end - 1) == "\\".code))
			end--;
		return bytes.take(end);
	}

	/** The extension of the last segment, after its last ".", or "" when it has none. "." and ".." have none. */
	public static function extension(path:String):String {
		var file = withoutDirectory(path);
		if (file == "." || file == "..")
			return "";
		var dot = file.utf8Bytes().lastIndexOf(".");
		return dot < 0 ? "" : file.utf8Bytes().drop(dot + 1);
	}

	/** `path` with the extension of its last segment replaced by `ext`, or given one. */
	public static function withExtension(path:String, ext:String):String
		return withoutExtension(path) + "." + ext;

	/** Whether `path` starts at a root: with `/` or `\`, or with a drive letter like `C:`. */
	public static function isAbsolute(path:String):Bool {
		var bytes = path.utf8Bytes();
		return bytes.length > 0
			&& (bytes.get(0) == "/".code || bytes.get(0) == "\\".code || bytes.length > 2 && bytes.get(1) == ":".code);
	}

	static function lastSeparator(path:String):Int {
		var slash = path.utf8Bytes().lastIndexOf("/"), backslash = path.utf8Bytes().lastIndexOf("\\");
		return slash > backslash ? slash : backslash;
	}
}
