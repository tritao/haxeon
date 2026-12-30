package workspace;

import compiler.core.Paths;
import compiler.core.QualifiedName;

/** A file or folder about to be moved, both as paths on disk. */
typedef PathRename = {
	final oldPath:String;
	final newPath:String;
}

/** Replaces the bytes `start` to `end` of the file at `path` with `newText`. */
typedef RenameEdit = {
	final path:String;
	final start:Int;
	final end:Int;
	final newText:String;
}

/**
 * The edits that keep the sources' `package`, `import` and `using` declarations right when files or folders are renamed. The
 * edits are of the files as they are before the rename, at their old paths.
 */
class ModuleRenames {
	final project:ProjectWorkspace;

	/** The text of each source by disk path, an open document's before the file's. */
	final texts:Map<String, String>;

	/** New module by old module, for the sources that move. */
	final modules:Map<String, String> = [];

	/** New package by old package, for the folders that move. */
	final packages:Map<String, String> = [];

	/** Every module there is before the rename. */
	final known:Map<String, Bool> = [];

	final edits:Array<RenameEdit> = [];

	public function new(project:ProjectWorkspace, texts:Map<String, String>) {
		this.project = project;
		this.texts = texts;
	}

	public function plan(renames:Array<PathRename>):Array<RenameEdit> {
		var paths = [for (path in texts.keys()) path];
		std.Comparison.sort(paths);
		var declarations:Map<String, Array<Declaration>> = [];
		for (path in paths) {
			var text = texts.get(path) ?? "";
			declarations.set(path, new DeclarationScanner(text).scan());
			var module = project.moduleAt(path, text);
			if (module != null)
				known.set(module, true);
		}
		for (rename in renames) {
			var oldKey = Paths.key(rename.oldPath), folder:Null<String> = null;
			for (path in paths) {
				var key = Paths.key(path);
				if (key == oldKey)
					move(path, rename.newPath, declarations.get(path) ?? []);
				else if (Paths.keyContains(oldKey, key)) {
					folder = texts.get(path);
					move(path, rename.newPath + ProjectWorkspace.pathBelow(path, rename.oldPath),
						declarations.get(path) ?? []);
				}
			}
			if (folder != null) {
				// A file of the folder, which need not exist, names the folder's package.
				var before = project.moduleAt(Paths.join([rename.oldPath, "_.hx"]), folder),
					after = project.moduleAt(Paths.join([rename.newPath, "_.hx"]), folder);
				if (before != null && after != null) {
					var oldPackage = QualifiedName.parent(before), newPackage = QualifiedName.parentOrEmpty(after);
					if (oldPackage != null && oldPackage != newPackage)
						packages.set(oldPackage, newPackage);
				}
			}
		}
		for (path in paths)
			for (declaration in declarations.get(path) ?? [])
				if (declaration.keyword != "package")
					retarget(path, declaration);
		return edits;
	}

	/** Records that the source at `path` becomes `newPath`, and rewrites its package declaration when its package changes. */
	function move(path:String, newPath:String, declarations:Array<Declaration>):Void {
		if (!path.endsWith(".hx") || !newPath.endsWith(".hx"))
			return;
		var text = texts.get(path) ?? "",
			before = project.moduleAt(path, text),
			after = project.moduleAt(newPath, text);
		if (before == null || after == null || before == after)
			return;
		modules.set(before, after);
		var oldPackage = QualifiedName.parentOrEmpty(before), newPackage = QualifiedName.parentOrEmpty(after);
		if (oldPackage == newPackage)
			return;
		var declared:Null<Declaration> = null;
		for (declaration in declarations)
			if (declared == null && declaration.keyword == "package")
				declared = declaration;
		var newline = text.contains("\r\n") ? "\r\n" : "\n";
		if (declared == null) {
			if (newPackage != "") {
				var at = DeclarationScanner.insertionOffset(text);
				edits.push({path: path, start: at, end: at, newText: 'package $newPackage;$newline$newline'});
			}
		} else if (newPackage == "") {
			edits.push({
				path: path,
				start: declared.start,
				end: DeclarationScanner.afterBlankLines(text, declared.end),
				newText: ""
			});
		} else if (declared.name != newPackage) {
			if (declared.name == "")
				edits.push({path: path, start: declared.start, end: declared.end, newText: 'package $newPackage;'});
			else
				edits.push({path: path, start: declared.nameStart, end: declared.nameEnd, newText: newPackage});
		}
	}

	/** Points an `import` or `using` of a moved module, or of a type in one, at where the module goes. */
	function retarget(path:String, declaration:Declaration):Void {
		var name = declaration.name;
		if (name.endsWith(".*")) {
			var moved = packages.get(name.removeSuffix(".*"));
			if (moved != null) {
				replaceName(path, declaration, moved == "" ? "*" : '$moved.*');
				return;
			}
		}
		// The longest module the path names is the one it means.
		var module:Null<String> = name;
		while (module != null) {
			var moved = modules.get(module);
			if (moved != null) {
				replaceName(path, declaration, moved + name.removePrefix(module));
				return;
			}
			if (known.exists(module))
				return;
			module = QualifiedName.parent(module);
		}
	}

	function replaceName(path:String, declaration:Declaration, name:String):Void {
		if (name != declaration.name)
			edits.push({path: path, start: declaration.nameStart, end: declaration.nameEnd, newText: name});
	}
}

/** A `package`, `import` or `using` declaration: byte offsets of the whole of it and of the path it names. */
private typedef Declaration = {
	final keyword:String;
	final name:String;
	final start:Int;
	final end:Int;
	final nameStart:Int;
	final nameEnd:Int;
}

/**
 * Finds the declarations ahead of a module's first body, in every conditional branch, without parsing: a file that does not
 * parse, or has inactive branches, is renamed through too.
 */
private class DeclarationScanner {
	final text:String;
	final length:Int;
	var index = 0;

	public function new(text:String) {
		this.text = text;
		length = text.byteLength();
	}

	public function scan():Array<Declaration> {
		var result:Array<Declaration> = [];
		skipTrivia();
		while (index < length) {
			var code = byteAt(index);
			if (code == "{".code)
				break;
			if (code == "\"".code || code == "'".code)
				skipString(code);
			else if (isNameByte(code)) {
				var start = index, word = name();
				if (word == "package" || word == "import" || word == "using") {
					var declaration = declaration(word, start);
					if (declaration != null)
						result.push(declaration);
				}
			} else
				index++;
			skipTrivia();
		}
		return result;
	}

	function declaration(keyword:String, start:Int):Null<Declaration> {
		skipTrivia();
		var nameStart = index, nameEnd = index, path = "";
		while (index < length && isNameByte(byteAt(index))) {
			path += name();
			nameEnd = index;
			skipTrivia();
			if (index >= length || byteAt(index) != ".".code)
				break;
			index++;
			path += ".";
			skipTrivia();
			if (index < length && byteAt(index) == "*".code) {
				index++;
				path += "*";
				nameEnd = index;
				skipTrivia();
				break;
			}
		}
		// `import a.B as C;`
		if (keyword == "import" && index < length && isNameByte(byteAt(index))) {
			var mark = index;
			if (name() == "as") {
				skipTrivia();
				name();
				skipTrivia();
			} else
				index = mark;
		}
		if (index >= length || byteAt(index) != ";".code || (path == "" && keyword != "package"))
			return null;
		index++;
		return {
			keyword: keyword,
			name: path,
			start: start,
			end: index,
			nameStart: nameStart,
			nameEnd: nameEnd
		};
	}

	/** Where a new `package` declaration goes: ahead of everything but a byte order mark and a script's `#!` line. */
	public static function insertionOffset(text:String):Int {
		var at = text.utf8Bytes().startsAt(0, "\uFEFF") ? 3 : 0;
		if (text.startsWith("#!"))
			while (at < text.byteLength() && text.utf8Bytes().get(at++) != "\n".code) {}
		return at;
	}

	/** The offset past the line breaks and blank space that follow `offset`, up to the next line with something on it. */
	public static function afterBlankLines(text:String, offset:Int):Int {
		var result = offset, at = offset;
		while (at < text.byteLength()) {
			var code = text.utf8Bytes().get(at++);
			if (code == "\n".code)
				result = at;
			else if (code != " ".code && code != "\t".code && code != "\r".code)
				break;
		}
		return result;
	}

	function skipTrivia():Void {
		while (index < length) {
			var code = byteAt(index);
			if (code == " ".code || code == "\t".code || code == "\r".code || code == "\n".code) {
				index++;
			} else if (text.utf8Bytes().startsAt(index, "\uFEFF")) {
				index += 3;
			} else if (text.utf8Bytes().startsAt(index, "//") || text.utf8Bytes().startsAt(index, "#!")) {
				while (index < length && byteAt(index) != "\n".code)
					index++;
			} else if (text.utf8Bytes().startsAt(index, "/*")) {
				index += 2;
				while (index < length && !text.utf8Bytes().startsAt(index, "*/"))
					index++;
				index += 2;
			} else
				break;
		}
	}

	function skipString(quote:Int):Void {
		index++;
		while (index < length && byteAt(index) != quote)
			index += byteAt(index) == "\\".code ? 2 : 1;
		index++;
	}

	function name():String {
		var start = index;
		while (index < length && isNameByte(byteAt(index)))
			index++;
		return text.utf8Bytes().slice(start, index);
	}

	inline function byteAt(at:Int):Int
		return text.utf8Bytes().get(at);

	static function isNameByte(code:Int):Bool
		return (code >= "a".code && code <= "z".code)
			|| (code >= "A".code && code <= "Z".code)
			|| (code >= "0".code && code <= "9".code)
			|| code == "_".code;
}
