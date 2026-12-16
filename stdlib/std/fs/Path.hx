package std.fs;

import std.text.TextCursor;
import std.text.TextIndex;

/**
 * A path to a file or directory, kept normalized: separators are `/` (a Windows `\` becomes one), repeated ones and `.`
 * parts are dropped, and only the root keeps a trailing `/`. `..` stays as written, because what it reaches depends on
 * symbolic links the path passes through. The empty path is `.`. A `String` converts to a `Path` where one is expected,
 * so `Files.read("config.json")` needs no conversion; a path is joined with `join`, not built by concatenation.
 */
abstract Path(String) {
	inline function new(normalized:String)
		this = normalized;

	/** `text` as a path, normalized. */
	@:from public static function of(text:String):Path
		return new Path(normalize(text));

	/** Whether the path starts at a root: `/`, a Windows drive (`C:/`) or a network share (`//server/share`). */
	public function isAbsolute():Bool
		return !rootEnd(this).equals(this.startIndex());

	/** `other` beneath this path, or `other` itself when it is absolute. */
	public function join(other:Path):Path {
		var tail = other.toString();
		if (other.isAbsolute() || this == ".")
			return other;
		if (tail == ".")
			return new Path(this);
		return new Path(this.endsWith("/") ? this + tail : this + "/" + tail);
	}

	/** The directory that holds this path: `a/b` for `a/b/c`, `.` for `c`, null for a root and for `.`. */
	public function parent():Null<Path> {
		var root = rootEnd(this);
		if (this == "." || root.equals(this.endIndex()))
			return null;
		var slash = this.findLast("/");
		if (slash == null || slash.isBefore(root))
			return root.equals(this.startIndex()) ? new Path(".") : new Path(this.slice(this.startIndex(), root));
		return new Path(this.slice(this.startIndex(), slash));
	}

	/** The last part of the path: `c` for `a/b/c`, `""` for a root. */
	public function name():String {
		if (rootEnd(this).equals(this.endIndex()))
			return "";
		var slash = this.findLast("/");
		return slash == null ? this : this.slice(this.indexAfter(slash));
	}

	/** The name's extension without its dot: `json` for `a/config.json`, `""` when there is none or the name starts with it. */
	public function extension():String {
		var name = name(), dot = name.findLast(".");
		return dot == null || dot.equals(name.startIndex()) ? "" : name.slice(name.indexAfter(dot));
	}

	/** The path as text, with `/` separators. */
	@:to public inline function toString():String
		return this;

	static var windows:Null<Bool> = null;

	static function onWindows():Bool {
		if (windows == null)
		#if wasm
		windows = false;
		#else
		windows = std.process.Environment.operatingSystem() == std.process.OperatingSystem.Windows;
		#end
		return windows;
	}

	/** Where the root of the normalized `path` ends: after `/`, `C:/` or `//server/share/`; its start when it has none. */
	static function rootEnd(path:String):TextIndex {
		if (path.startsWith("//")) {
			var share = path.find("/", path.indexAfter(path.indexAfter(path.startIndex())));
			share = share == null ? null : path.find("/", path.indexAfter(share));
			return share == null ? path.endIndex() : path.indexAfter(share);
		}
		if (path.startsWith("/"))
			return path.indexAfter(path.startIndex());
		return driveRootEnd(path) ?? path.startIndex();
	}

	/** Where a Windows drive's root (`C:/`) that `path` starts with ends; null on other systems or without one. */
	static function driveRootEnd(path:String):Null<TextIndex> {
		if (!onWindows())
			return null;
		var cursor = new TextCursor(path);
		return isLetter(cursor.advance()) && cursor.skip(":".code) && cursor.skip("/".code) ? cursor.index() : null;
	}

	static inline function isLetter(code:Int):Bool
		return code >= "A".code && code <= "Z".code || code >= "a".code && code <= "z".code;

	static function normalize(text:String):String {
		var source = onWindows() ? text.replace("\\", "/") : text;
		// Keep the original string when splitting and rejoining would leave every component unchanged.
		if (source != "" && !source.endsWith("/") && !source.contains("//") && !source.startsWith("./")
			&& !source.endsWith("/.") && !source.contains("/./"))
			return source;
		// A network share's leading `//` is its root, not a repeated separator.
		var share = onWindows() && source.startsWith("//") && !source.startsWith("///");
		var absolute = source.startsWith("/");
		var parts:Array<String> = [];
		for (part in source.split("/"))
			if (part != "" && part != ".")
				parts.push(part);
		var joined = parts.join("/");
		if (share)
			return "//" + joined;
		if (absolute)
			return "/" + joined;
		if (joined == "")
			return ".";
		// A drive alone (`C:`) is relative to that drive's working directory; `C:/` is its root.
		if (driveRootEnd(source) != null && parts.length > 0 && parts[0].codePointCount() == 2)
			return parts.length == 1 ? parts[0] + "/" : parts[0] + "/" + parts.slice(1).join("/");
		return joined;
	}
}
