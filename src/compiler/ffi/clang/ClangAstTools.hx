package compiler.ffi.clang;

import compiler.core.DiskFiles;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import std.json.JsonValue;

/** Small AST and source-location helpers shared by language importers. */
class ClangAstTools {
	/** The source files of the import in progress, by path: cleared when an import begins (`beginImport`). */
	@:processWide("the headers of one import, cleared when the next begins, so an edited header is read again; a concurrent import only re-reads")
	static final sourceFiles:Map<String, SourceFile> = [];

	/** Starts an import: what earlier imports read of their headers is forgotten, as a header may have been edited since. */
	public static function beginImport():Void
		sourceFiles.clear();

	/** Field `name` of the JSON object `value`, null when `value` is none, lacks the field or holds `null` in it. */
	public static function field(value:Null<JsonValue>, name:String):Null<JsonValue> {
		var result = value?.field(name);
		return result == null || result.match(JsonValue.Null) ? null : result;
	}

	/** Field `name` of `value` when it is a string, else null. */
	public static function stringField(value:Null<JsonValue>, name:String):Null<String>
		return value?.asObject()?.string(name);

	/** Field `name` of `value` when it is an array, else null. */
	public static function arrayField(value:Null<JsonValue>, name:String):Null<Array<JsonValue>>
		return value?.asObject()?.array(name);

	/** Whether field `name` of `value` is `true`: a missing field or any other value is false. */
	public static function boolField(value:Null<JsonValue>, name:String):Bool
		return value?.asObject()?.bool(name) == true;

	/** Field `name` of `value` when it is an integer that fits an `Int`, else null. */
	public static function intField(value:Null<JsonValue>, name:String):Null<Int>
		return value?.asObject()?.int(name);

	/** Records on `node` the file it is in: its location's, else `currentFile`, which the caller carries on to the next. */
	public static function updateFile(node:ClangNode, currentFile:String):String {
		var path = resolvedPath(locationPath(node));
		if (path != null)
			currentFile = path;
		node.file = currentFile;
		return currentFile;
	}

	/** The file of `node`'s location: its expansion's, its own, its spelling's, then its range's beginning's. */
	public static function locationPath(node:ClangNode):Null<String> {
		var begin = field(node.field("range"), "begin");
		return stringField(field(begin, "expansionLoc"), "file") ?? stringField(node.field("loc"), "file")
			?? stringField(field(begin, "spellingLoc"), "file") ?? stringField(begin, "file");
	}

	public static function sourceSpan(node:ClangNode, fallback:String):SourceSpan {
		var source = sourceFile(node.file ?? fallback),
			range = node.field("range"),
			end = field(range, "end"),
			start:Int = intField(field(range, "begin"), "offset") ?? intField(node.field("loc"), "offset") ?? 0,
			finish:Int = (intField(end, "offset") ?? start) + (intField(end, "tokLen") ?? 1);
		var first = Math.trunc(Math.max(0, Math.min(source.bytes.length, start))),
			last = Math.trunc(Math.max(first, Math.min(source.bytes.length, finish)));
		return source.span(first, last);
	}

	public static function sourceText(node:ClangNode, fallback:String):String {
		var span = sourceSpan(node, fallback);
		return span.file.slice(span.start, span.end);
	}

	/** What gives a record, field or typedef other than its natural C layout, which HXI computes, or null for nothing. */
	public static function layoutOverride(node:ClangNode):Null<String> {
		if (node.boolField("isBitfield"))
			return "a bit-field";
		for (child in node.children()) {
			switch child.stringField("kind") {
				case "PackedAttr": return "packed";
				case "AlignedAttr": return "an explicit alignment";
				case "MaxFieldAlignmentAttr": return "#pragma pack";
				case _:
			}
		}
		return null;
	}

	/** Returns whether Clang attached the requested source annotation to a declaration. */
	public static function hasAnnotation(node:ClangNode, expected:String, ?fallbackFile:String):Bool {
		var file:Null<String> = node.file ?? locationPath(node) ?? fallbackFile;
		if (file == null || !DiskFiles.exists(file))
			return false;
		for (child in node.children()) {
			if (child.stringField("kind") != "AnnotateAttr")
				continue;
			var range = child.field("range"),
				begin = field(range, "begin"),
				end = field(range, "end");
			if (sourceRange(file, field(begin, "spellingLoc") ?? begin, field(end, "spellingLoc") ?? end)
				.contains(expected))
				return true;
		}
		return false;
	}

	public static function isUserDeclaration(node:ClangNode, roots:Array<String>, currentFile:String):Bool {
		var location = node.field("loc");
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
			if (key == pathKey(root) || key.startsWith(pathKey(root) + "/"))
				return true;
		return false;
	}

	/** Checks a declaration's spelling file, ignoring macro expansion provenance. */
	public static function isSpelledInRoots(node:ClangNode, roots:Array<String>, currentFile:String):Bool {
		var spellingFile = spellingLocationPath(node);
		if (spellingFile == null)
			return isUserDeclaration(node, roots, currentFile);
		var resolvedSpellingFile = resolvedPath(spellingFile);
		if (resolvedSpellingFile == null)
			return false;
		var key = pathKey(resolvedSpellingFile);
		for (root in roots)
			if (key == pathKey(root) || key.startsWith(pathKey(root) + "/"))
				return true;
		return false;
	}

	/** Clang uses pseudo-files such as <built-in> and <scratch space> in locations. */
	static function resolvedPath(path:Null<String>):Null<String> {
		if (path == null || path.isEmpty() || (path.startsWith("<") && path.endsWith(">")))
			return null;
		try {
			return DiskFiles.fullPath(path);
		} catch (_:Exception) {
			return null;
		}
	}

	static function spellingLocationPath(node:ClangNode):Null<String> {
		var location = node.field("loc");
		return stringField(field(field(node.field("range"), "begin"), "spellingLoc"), "file")
			?? stringField(field(location, "spellingLoc"), "file") ?? stringField(location, "file");
	}

	public static function declarationLocation(node:ClangNode):String {
		var location = node.field("loc"),
			file = node.file,
			line = intField(location, "line"),
			column = intField(location, "col");
		return '${file == null ? "<header>" : file}:${line == null ? "?" : '$line'}:${column == null ? "?" : '$column'}';
	}

	public static function pathKey(path:String):String
		return path.replace("\\", "/");

	static function sourceFile(path:String):SourceFile {
		var cached = sourceFiles.get(path);
		if (cached != null)
			return cached;
		var source = new SourceFile(path, DiskFiles.exists(path) ? DiskFiles.readText(path) : "");
		sourceFiles.set(path, source);
		return source;
	}

	static function sourceRange(defaultFile:String, begin:Null<JsonValue>, end:Null<JsonValue>):String {
		var start = intField(begin, "offset"),
			finish = intField(end, "offset");
		if (start == null || finish == null)
			return "";
		var file = sourceFile(stringField(begin, "file") ?? defaultFile),
			first:Int = start,
			last:Int = finish + (intField(end, "tokLen") ?? 1);
		if (first < 0)
			first = 0;
		if (last > file.bytes.length)
			last = file.bytes.length;
		return last > first ? file.slice(first, last) : "";
	}
}
