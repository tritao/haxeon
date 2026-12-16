package compiler.ffi.clang;

import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import sys.FileSystem;
import sys.io.File;

/** Small AST and source-location helpers shared by language importers. */
@:nullSafety(Strict)
class ClangAstTools {
	/** The source files of the import in progress, by path: cleared when an import begins (`beginImport`). */
	@:processWide("the headers of one import, cleared when the next begins, so an edited header is read again; a concurrent import only re-reads")
	static final sourceFiles:Map<String, SourceFile> = [];

	/** Starts an import: what earlier imports read of their headers is forgotten, as a header may have been edited since. */
	public static function beginImport():Void
		sourceFiles.clear();

	/**
	 * Field `name` of the JSON node `value`, null when `value` is null or lacks it. A Dynamic result: give it a type with one of
	 * the typed readers below, never by assigning it to a non-nullable local, which rejects null at run time.
	 */
	public static function field(value:Dynamic, name:String):Dynamic
		return value == null ? null : Reflect.field(value, name);

	/** Field `name` of `value` when it is a string, else null. */
	public static function stringField(value:Dynamic, name:String):Null<String> {
		var result:Dynamic = field(value, name);
		return (result is String) ? result : null;
	}

	/** Field `name` of `value` when it is an array, else null. */
	public static function arrayField(value:Dynamic, name:String):Null<Array<Dynamic>> {
		var result:Dynamic = field(value, name);
		return (result is Array) ? result : null;
	}

	/** Whether field `name` of `value` is `true`: a missing field or any other value is false. */
	public static function boolField(value:Dynamic, name:String):Bool
		return field(value, name) == true;

	/** Field `name` of `value` when it is an integer, else null. */
	public static function intField(value:Dynamic, name:String):Null<Int> {
		var result:Dynamic = field(value, name);
		return (result is Int) ? result : null;
	}

	/** The child nodes of `node` (its `inner`), empty when it has none. */
	public static function children(node:Dynamic):Array<Dynamic>
		return arrayField(node, "inner") ?? [];

	public static function updateFile(node:Dynamic, currentFile:String):String {
		var path = resolvedPath(locationPath(node));
		if (path != null)
			currentFile = path;
		Reflect.setField(node, "_hxiFile", currentFile);
		return currentFile;
	}

	/** The file of `node`'s location: its expansion's, its own, its spelling's, then its range's beginning's. */
	public static function locationPath(node:Dynamic):Null<String> {
		var begin:Dynamic = field(field(node, "range"), "begin");
		return stringField(field(begin, "expansionLoc"), "file") ?? stringField(field(node, "loc"), "file")
			?? stringField(field(begin, "spellingLoc"), "file") ?? stringField(begin, "file");
	}

	public static function sourceSpan(node:Dynamic, fallback:String):SourceSpan {
		var source = sourceFile(stringField(node, "_hxiFile") ?? fallback),
			range:Dynamic = field(node, "range"),
			begin:Dynamic = field(range, "begin"),
			end:Dynamic = field(range, "end"),
			start:Dynamic = field(begin, "offset"),
			finish:Dynamic = field(end, "offset"),
			tokenLength:Dynamic = field(end, "tokLen");
		if (start == null)
			start = field(field(node, "loc"), "offset");
		if (finish == null)
			finish = start;
		if (start == null)
			start = 0;
		if (finish == null)
			finish = start;
		finish += tokenLength == null ? 1 : tokenLength;
		var first = Std.int(Math.max(0, Math.min(source.bytes.length, start))),
			last = Std.int(Math.max(first, Math.min(source.bytes.length, finish)));
		return source.span(first, last);
	}

	public static function sourceText(node:Dynamic, fallback:String):String {
		var span = sourceSpan(node, fallback);
		return span.file.slice(span.start, span.end);
	}

	/** What gives a record, field or typedef other than its natural C layout, which HXI computes, or null for nothing. */
	public static function layoutOverride(node:Dynamic):Null<String> {
		if (boolField(node, "isBitfield"))
			return "a bit-field";
		for (child in children(node)) {
			switch stringField(child, "kind") {
				case "PackedAttr": return "packed";
				case "AlignedAttr": return "an explicit alignment";
				case "MaxFieldAlignmentAttr": return "#pragma pack";
				case _:
			}
		}
		return null;
	}

	/** Returns whether Clang attached the requested source annotation to a declaration. */
	public static function hasAnnotation(node:Dynamic, expected:String, ?fallbackFile:String):Bool {
		var file:Null<String> = stringField(node, "_hxiFile") ?? locationPath(node) ?? fallbackFile;
		if (file == null || !FileSystem.exists(file))
			return false;
		for (child in children(node)) {
			if (stringField(child, "kind") != "AnnotateAttr")
				continue;
			var range:Dynamic = field(child, "range"),
				begin:Dynamic = field(range, "begin"),
				end:Dynamic = field(range, "end"),
				spellingBegin:Dynamic = field(begin, "spellingLoc"),
				spellingEnd:Dynamic = field(end, "spellingLoc");
			if (spellingBegin == null)
				spellingBegin = begin;
			if (spellingEnd == null)
				spellingEnd = end;
			if (sourceRange(file, spellingBegin, spellingEnd).indexOf(expected) >= 0)
				return true;
		}
		return false;
	}

	public static function isUserDeclaration(node:Dynamic, roots:Array<String>, currentFile:String):Bool {
		var location:Dynamic = field(node, "loc");
		if (location == null)
			return false;
		var spellingFile = spellingLocationPath(node);
		var resolvedSpellingFile = resolvedPath(spellingFile);
		var resolvedLocationFile = resolvedPath(locationPath(node));
		if (resolvedSpellingFile != null)
			currentFile = resolvedSpellingFile;
		// Clang omits loc.file for declarations from an included file and
		// records that provenance in includedFrom. In that case the inherited
		// currentFile is not reliable enough to classify the declaration as user
		// source; exclude it conservatively instead of importing libstdc++ AST.
		if (resolvedSpellingFile == null && resolvedLocationFile == null && field(location, "includedFrom") != null)
			return false;
		var key = pathKey(currentFile);
		for (root in roots)
			if (key == pathKey(root) || StringTools.startsWith(key, pathKey(root) + "/"))
				return true;
		return false;
	}

	/** Checks a declaration's spelling file, ignoring macro expansion provenance. */
	public static function isSpelledInRoots(node:Dynamic, roots:Array<String>, currentFile:String):Bool {
		var spellingFile = spellingLocationPath(node);
		if (spellingFile == null)
			return isUserDeclaration(node, roots, currentFile);
		var resolvedSpellingFile = resolvedPath(spellingFile);
		if (resolvedSpellingFile == null)
			return false;
		var key = pathKey(resolvedSpellingFile);
		for (root in roots)
			if (key == pathKey(root) || StringTools.startsWith(key, pathKey(root) + "/"))
				return true;
		return false;
	}

	/** Clang uses pseudo-files such as <built-in> and <scratch space> in locations. */
	static function resolvedPath(path:Null<String>):Null<String> {
		if (path == null || path.length == 0 || StringTools.startsWith(path, "<") && StringTools.endsWith(path, ">"))
			return null;
		try {
			return FileSystem.fullPath(path);
		} catch (_:Dynamic) {
			return null;
		}
	}

	static function spellingLocationPath(node:Dynamic):Null<String> {
		var location:Dynamic = field(node, "loc");
		return stringField(field(field(field(node, "range"), "begin"), "spellingLoc"), "file")
			?? stringField(field(location, "spellingLoc"), "file") ?? stringField(location, "file");
	}

	public static function declarationLocation(node:Dynamic):String {
		var location:Dynamic = field(node, "loc"),
			file = stringField(node, "_hxiFile"),
			line:Dynamic = field(location, "line"),
			column:Dynamic = field(location, "col");
		// Clang's line and column are JSON numbers: convert explicitly, since a conditional typed by
		// its "?" branch would cast them to String, which fails on HashLink.
		return '${file == null ? "<header>" : file}:${line == null ? "?" : Std.string(line)}:${column == null ? "?" : Std.string(column)}';
	}

	public static function pathKey(path:String):String
		return StringTools.replace(path, "\\", "/");

	static function sourceFile(path:String):SourceFile {
		var cached = sourceFiles.get(path);
		if (cached != null)
			return cached;
		var source = new SourceFile(path, FileSystem.exists(path) ? File.getContent(path) : "");
		sourceFiles.set(path, source);
		return source;
	}

	static function sourceRange(defaultFile:String, begin:Dynamic, end:Dynamic):String {
		var start:Dynamic = field(begin, "offset"),
			finish:Dynamic = field(end, "offset"),
			tokenLength:Dynamic = field(end, "tokLen");
		if (start == null || finish == null)
			return "";
		var file = sourceFile(stringField(begin, "file") ?? defaultFile),
			first:Int = start,
			last:Int = finish + (tokenLength == null ? 1 : (tokenLength:Int));
		if (first < 0)
			first = 0;
		if (last > file.bytes.length)
			last = file.bytes.length;
		return last > first ? file.slice(first, last) : "";
	}
}
