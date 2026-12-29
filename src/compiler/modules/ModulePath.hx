package compiler.modules;

import compiler.core.QualifiedName;

/** Canonicalizes source file paths into dot-separated module identities. */
class ModulePath {
	/** Package portion of a source module's canonical name. */
	public static function packageName(path:String):Null<String> {
		var separator = path.findLast(".");
		return separator == null || separator.equals(path.startIndex())
			? null : path.slice(path.startIndex(), separator);
	}

	public static function fromFile(path:String):String {
		var start = 0, end = path.byteLength();
		while (start + 1 < end && path.utf8Bytes().get(start) == ".".code
			&& isSeparator(path.utf8Bytes().get(start + 1)))
			start += 2;
		if (end - start >= 3 && path.endsWith(".hx"))
			end -= 3;
		var segments:Array<String> = [], segmentStart = start;
		for (cursor in start...end + 1)
			if (cursor == end || isSeparator(path.utf8Bytes().get(cursor))) {
				if (cursor > segmentStart)
					segments.push(path.utf8Bytes().slice(segmentStart, cursor));
				segmentStart = cursor + 1;
			}
		return segments.join(".");
	}

	/**
	 * The module a file of a package-scoped root is (`--package-root`), `relative` being its name relative to the root
	 * (`ui.Button` for `ui/Button.hx`) and `declared` its package declaration (`declaredPackage`): a file is the module its
	 * package declaration names, as `ModuleSourceLoader.load` finds it. The package's name (`packageName`, which need be no dot
	 * path) prefixes a file whose declaration names it (`package app;` in `Runner.hx` is `app.Runner`); a file that declares no
	 * package, or the package of its directories, is taken as written (`Runner`, `ui.Button`), as under a plain root and in Haxe.
	 * A file whose declaration names neither keeps the prefixed name, which nothing resolves.
	 */
	public static function inPackageRoot(relative:String, packageName:String, declared:String):String {
		if (relative == packageName || StringTools.startsWith(relative, packageName + "."))
			return relative;
		var prefixed = packageName + "." + relative,
			parent = QualifiedName.parent(relative),
			directories = parent ?? "";
		if (declared == (parent == null ? packageName : packageName + "." + directories))
			return prefixed;
		return declared == "" || declared == directories ? relative : prefixed;
	}

	/** The package a source declares (its leading `package a.b;`, after comments and a script's `#!` line), or "" for the root package. */
	public static function declaredPackage(text:String):String {
		var index = 0, length = text.byteLength();
		if (text.startsWith("#!")) {
			while (index < length && text.utf8Bytes().get(index) != "\n".code)
				index++;
			if (index == length)
				return "";
		}
		while (index < length) {
			var code = text.utf8Bytes().get(index);
			if (code == " ".code || code == "\t".code || code == "\n".code || code == "\r".code) {
				index++;
			} else if (text.utf8Bytes().startsAt(index, "\uFEFF")) {
				index += 3;
			} else if (text.utf8Bytes().startsAt(index, "//")) {
				while (index < length && text.utf8Bytes().get(index) != "\n".code)
					index++;
			} else if (text.utf8Bytes().startsAt(index, "/*")) {
				index += 2;
				while (index < length && !text.utf8Bytes().startsAt(index, "*/"))
					index++;
				index = index < length ? index + 2 : length;
			} else {
				break;
			}
		}
		if (!text.utf8Bytes().startsAt(index, "package"))
			return "";
		var after = index + 7;
		if (after < length) {
			var next = text.utf8Bytes().get(after);
			if (next != " ".code && next != "\t".code && next != "\n".code && next != "\r".code && next != ";".code)
				return ""; // an identifier such as `packageName`, not the keyword
		}
		var end = after;
		while (end < length && text.utf8Bytes().get(end) != ";".code)
			end++;
		return end == length ? "" : StringTools.trim(text.utf8Bytes().slice(after, end));
	}

	/**
	 * The directory a package's folders start in, for a module in `directory` that declares `packageName` (dotted, "" for the root
	 * package): the source root its declaration implies, as a project's would be, "" when `directory` is the package's folders relative to
	 * the working directory. Null when the folders do not spell the package.
	 */
	public static function packageRoot(directory:String, packageName:String):Null<String> {
		if (packageName == "")
			return directory;
		var folders = directory.split("/"), parts = packageName.split(".");
		if (parts.length > folders.length || folders.slice(folders.length - parts.length).join("/") != parts.join("/"))
			return null;
		return folders.slice(0, folders.length - parts.length).join("/");
	}

	static function isSeparator(code:Null<Int>):Bool
		return code == 47 || code == 92;
}
