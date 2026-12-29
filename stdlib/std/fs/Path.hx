package std.fs;

import std.text.TextIndex;

/**
 * A path to a file or directory, kept normalized: separators are `/` (a Windows `\` becomes one), repeated ones and `.`
 * parts are dropped, and only the root keeps a trailing `/`. `..` stays as written, because what it reaches depends on
 * symbolic links the path passes through. The empty path is `.`. A `String` converts to a `Path` where one is expected,
 * so `Files.read("config.json")` needs no conversion; a path is joined with `join`, not built by concatenation.
 *
 * What a root or a separator is depends on the host: drives, network shares and `\` are Windows rules. The methods that read
 * a root take `windows` to apply one system's rules whatever the host, as a tool that reads another system's paths needs.
 */
abstract Path(String) {
	inline function new(normalized:String)
		this = normalized;

	/** `text` as a path, normalized. */
	@:from public static function of(text:String):Path
		return Path(normalize(text, onWindows()));

	/** `text` as a path under Windows rules when `windows`, else POSIX ones. */
	public static function ofSystem(text:String, windows:Bool):Path
		return Path(normalize(text, windows));

	/** Whether the path starts at a root: `/`, a Windows drive (`C:/`) or a network share (`//server/share`). */
	public function isAbsolute(?windows:Bool):Bool
		return !rootEnd(this, windows ?? onWindows()).equals(this.startIndex());

	/** The root the path starts at (`/`, `C:/` or `//server/share`); `""` for a relative path. */
	public function root(?windows:Bool):String
		return this.slice(this.startIndex(), rootEnd(this, windows ?? onWindows()));

	/** `other` beneath this path, or `other` itself when it is absolute. */
	public function join(other:Path, ?windows:Bool):Path {
		var tail = other.toString();
		if (other.isAbsolute(windows) || this == ".")
			return other;
		if (tail == ".")
			return Path(this);
		return Path(this.endsWith("/") ? this + tail : this + "/" + tail);
	}

	/** The directory that holds this path: `a/b` for `a/b/c`, `.` for `c`, null for a root and for `.`. */
	public function parent(?windows:Bool):Null<Path> {
		var root = rootEnd(this, windows ?? onWindows());
		if (this == "." || root.equals(this.endIndex()))
			return null;
		var slash = this.findLast("/");
		if (slash == null || slash.isBefore(root))
			return root.equals(this.startIndex()) ? Path(".") : Path(this.slice(this.startIndex(), root));
		return Path(this.slice(this.startIndex(), slash));
	}

	/** The last part of the path: `c` for `a/b/c`, `""` for a root. */
	public function name(?windows:Bool):String {
		if (rootEnd(this, windows ?? onWindows()).equals(this.endIndex()))
			return "";
		var slash = this.findLast("/");
		return slash == null ? this : this.slice(this.indexAfter(slash));
	}

	/** The name's extension without its dot: `json` for `a/config.json`, `""` when there is none or the name starts with it. */
	public function extension():String {
		var name = name(), dot = name.findLast(".");
		return dot == null || dot.equals(name.startIndex()) ? "" : name.slice(name.indexAfter(dot));
	}

	/**
	 * This path and each directory above it, nearest first: `a/b`, `a`, `.` for `a/b`, and `C:/a`, `C:/` for `C:/a`. The last
	 * one is the root of an absolute path, and `.` of a relative one.
	 */
	public function ancestors(?windows:Bool):Array<Path> {
		var found = [Path(this)], next = parent(windows);
		while (next != null) {
			found.push(next);
			next = next.parent(windows);
		}
		return found;
	}

	/**
	 * The path with each `..` removing the part before it, as text: symbolic links are not looked at. A root keeps what a
	 * `..` would take from above it, and a relative path keeps the `..` that lead above where it starts.
	 */
	public function collapsed(?windows:Bool):Path {
		if (!this.contains(".."))
			return Path(this);
		var rules = windows ?? onWindows();
		// A drive-relative path (`C:a`) keeps its drive in front of what is collapsed.
		var drive = drivePrefix(this, rules), rootText = drive == "" ? root(rules) : "", parts:Array<String> = [];
		for (part in this.slice(drive == "" ? rootEnd(this, rules) : driveEnd(this)).split("/")) {
			if (part == "")
				continue;
			if (part == ".." && parts.length > 0 && parts[parts.length - 1] != "..")
				parts.pop();
			else if (part != ".." || rootText == "")
				parts.push(part);
		}
		var joined = parts.join("/");
		if (drive != "")
			return Path(drive + joined);
		if (rootText == "")
			return Path(joined == "" ? "." : joined);
		return Path(joined == "" || rootText.endsWith("/") ? rootText + joined : rootText + "/" + joined);
	}

	/** This path seen from `base`, collapsed: itself when it is absolute, else what it names beneath `base`. */
	public function resolve(base:Path, ?windows:Bool):Path
		return base.join(Path(this), windows).collapsed(windows);

	/**
	 * The relative path that leads from `base` to this path; `.` when they are the same. Null when no such path exists: their
	 * roots differ (another drive or share, or only one is absolute), or `base` leads above where it starts.
	 */
	public function relativeTo(base:Path, ?windows:Bool):Null<Path> {
		var rules = windows ?? onWindows();
		var target = collapsed(rules), from = base.collapsed(rules);
		var targetRoot = target.root(rules), fromRoot = from.root(rules);
		if (!samePart(targetRoot, fromRoot, rules))
			return null;
		var to = partsBelow(target.toString(), targetRoot), away = partsBelow(from.toString(), fromRoot);
		var shared = 0;
		while (shared < to.length && shared < away.length && samePart(to[shared], away[shared], rules))
			shared++;
		var parts:Array<String> = [];
		for (index in shared...away.length) {
			if (away[index] == "..")
				return null;
			parts.push("..");
		}
		for (index in shared...to.length)
			parts.push(to[index]);
		return Path(parts.length == 0 ? "." : parts.join("/"));
	}

	/**
	 * The text to compare paths or key a map by: collapsed, and lowercased under Windows rules, where names differing only in
	 * case are one file. Not for showing or opening.
	 */
	public function comparisonKey(?windows:Bool):String {
		var rules = windows ?? onWindows();
		var text = collapsed(rules).toString();
		return rules ? text.toLowerCase() : text;
	}

	static function samePart(first:String, second:String, windows:Bool):Bool
		return first == second || windows && first.toLowerCase() == second.toLowerCase();

	static function partsBelow(path:String, root:String):Array<String>
		return [for (part in path.removePrefix(root).split("/")) if (part != "" && part != ".") part];

	/** The path as text, with `/` separators. */
	@:to public inline function toString():String
		return this;

	static var hostIsWindows:Null<Bool> = null;

	static function onWindows():Bool {
		if (hostIsWindows == null)
		#if wasm
		hostIsWindows = false;
		#else
		hostIsWindows = std.process.Environment.operatingSystem() == std.process.OperatingSystem.Windows;
		#end
		return hostIsWindows;
	}

	/** Where the root of the normalized `path` ends: after `/`, `C:/` or `//server/share`; its start when it has none. */
	static function rootEnd(path:String, windows:Bool):TextIndex {
		if (path.startsWith("//")) {
			var share = path.find("/", path.indexAfter(path.indexAfter(path.startIndex())));
			share = share == null ? null : path.find("/", path.indexAfter(share));
			return share == null ? path.endIndex() : share;
		}
		if (path.startsWith("/"))
			return path.indexAfter(path.startIndex());
		return driveRootEnd(path, windows) ?? path.startIndex();
	}

	/** Where a Windows drive's root (`C:/`) that `path` starts with ends; null on other systems or without one. */
	static function driveRootEnd(path:String, windows:Bool):Null<TextIndex> {
		if (!windows)
			return null;
		return startsWithDrive(path) && path.utf8Bytes().startsAt(2, "/") ? path.indexAfter(driveEnd(path)) : null;
	}

	/** Whether `path` starts with a drive, a letter and `:`. Both are one byte, so this reads bytes and makes nothing. */
	static function startsWithDrive(path:String):Bool {
		var bytes = path.utf8Bytes();
		if (bytes.length < 2)
			return false;
		var letter = bytes.get(0);
		return (letter >= "A".code && letter <= "Z".code || letter >= "a".code && letter <= "z".code)
			&& bytes.get(1) == ":".code;
	}

	/** The `C:` of a drive-relative path, one that does not go on to the drive's root; `""` for any other. */
	static function drivePrefix(path:String, windows:Bool):String {
		if (!windows || !startsWithDrive(path) || path.utf8Bytes().startsAt(2, "/"))
			return "";
		return path.slice(path.startIndex(), driveEnd(path));
	}

	static inline function driveEnd(path:String):TextIndex
		return path.indexAfter(path.indexAfter(path.startIndex()));

	static function normalize(text:String, windows:Bool):String {
		var source = windows ? text.replace("\\", "/") : text;
		var drive = drivePrefix(source, windows);
		if (drive != "") {
			var rest = source.removePrefix(drive);
			// `C:./a` is `C:a`: what follows the drive is relative, so no `/` it yields may join them.
			var normalized = rest == "" ? "." : normalize(rest, windows);
			return normalized == "." ? drive : drive + normalized;
		}
		// Keep the original string when splitting and rejoining would leave every component unchanged.
		if (source != "" && !source.endsWith("/") && !source.contains("//") && !source.startsWith("./")
			&& !source.endsWith("/.") && !source.contains("/./"))
			return source;
		// A network share's leading `//` is its root, not a repeated separator.
		var share = windows && source.startsWith("//") && !source.startsWith("///");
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
		if (driveRootEnd(source, windows) != null && parts.length > 0 && parts[0].codePointCount() == 2)
			return parts.length == 1 ? parts[0] + "/" : parts[0] + "/" + parts.slice(1).join("/");
		return joined;
	}
}
