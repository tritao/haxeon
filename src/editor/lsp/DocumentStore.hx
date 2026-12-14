package editor.lsp;

import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;

/** One open LSP document with monotonically versioned text and position conversion. */
@:nullSafety(Strict)
class LspDocument {
	public final uri:String;
	public final path:String;
	public var version(default, null):Int;
	public var source(default, null):String;

	public var snapshot(default, null):SourceFile;

	public function new(uri:String, path:String, version:Int, source:String) {
		this.uri = uri;
		this.path = path;
		this.version = version;
		this.source = source;
		this.snapshot = new SourceFile(path, source, false, path);
	}

	public function replace(version:Int, source:String):Bool {
		if (version <= this.version)
			return false;
		this.version = version;
		this.source = source;
		rebuildLines();
		return true;
	}

	public function offset(line:Int, character:Int):Int {
		return snapshot.byteOffsetAt(line, character);
	}

	public function position(requested:Int):Dynamic
		return snapshot.lspPosition(requested);

	public function range(start:Int, end:Int):Dynamic
		return {start: position(start), end: position(end)};

	public function applyChanges(version:Int, changes:Array<Dynamic>):Bool {
		if (version <= this.version)
			return false;
		if (changes.length == 0)
			throw new InternalError("LSP document change batch is empty");
		var candidate = source;
		for (change in changes) {
			var text = stringField(change, "text"),
				range:Dynamic = Reflect.field(change, "range");
			if (range == null)
				candidate = text;
			else {
				var view = new LspDocument(uri, path, this.version, candidate),
					start = positionField(range, "start"),
					end = positionField(range, "end"),
					startOffset = view.offset(start.line, start.character),
					endOffset = view.offset(end.line, end.character);
				if (endOffset < startOffset)
					throw new InternalError("LSP document change range is reversed");
				var rawLength:Dynamic = Reflect.field(change, "rangeLength");
				if (rawLength != null) {
					if (!(rawLength is Int) || rawLength < 0)
						throw new InternalError('Field "rangeLength" must be a non-negative integer');
					var replaced = view.snapshot.slice(startOffset, endOffset);
					if (rawLength != utf16Length(replaced, 0, replaced.length))
						throw new InternalError("LSP document change rangeLength does not match the replaced text");
				}
				candidate = view.snapshot.slice(0, startOffset) + text + view.snapshot.slice(endOffset,
					view.snapshot.bytes.length);
			}
		}
		this.version = version;
		source = candidate;
		rebuildLines();
		return true;
	}

	static function positionField(value:Dynamic, name:String):{line:Int, character:Int} {
		var position:Dynamic = Reflect.field(value, name);
		if (position == null)
			throw new InternalError('Missing field "$name"');
		var line:Dynamic = Reflect.field(position, "line"),
			character:Dynamic = Reflect.field(position, "character");
		if (!(line is Int) || !(character is Int))
			throw new InternalError("LSP positions require integer line and character fields");
		return {line: cast line, character: cast character};
	}

	static function stringField(value:Dynamic, name:String):String {
		var field:Dynamic = Reflect.field(value, name);
		if (!(field is String))
			throw new InternalError('Field "$name" must be a string');
		return cast field;
	}

	static function utf16Length(value:String, start:Int, end:Int):Int {
		var result = 0;
		for (index in start...end)
			result += utf16Width(value.charCodeAt(index));
		return result;
	}

	static inline function utf16Width(code:Null<Int>):Int
		return code != null && code > 0xffff ? 2 : 1;

	function rebuildLines():Void {
		snapshot = new SourceFile(path, source);
	}
}

/** Owns open-document identity independently of compiler module state. */
@:nullSafety(Strict)
class DocumentStore {
	final byUri:Map<String, LspDocument> = [];
	final uriByPath:Map<String, String> = [];

	public function new() {}

	public function open(uri:String, version:Int, source:String):LspDocument {
		var path = FileUri.toPath(uri), previous = byUri.get(uri);
		if (previous != null)
			uriByPath.remove(Paths.key(previous.path));
		var document = new LspDocument(uri, path, version, source);
		byUri.set(uri, document);
		uriByPath.set(Paths.key(path), uri);
		return document;
	}

	public function replace(uri:String, version:Int, source:String):Null<LspDocument> {
		var document = byUri.get(uri);
		if (document == null)
			throw new InternalError('Document is not open: $uri');
		return document.replace(version, source) ? document : null;
	}

	public function applyChanges(uri:String, version:Int, changes:Array<Dynamic>):Null<LspDocument> {
		var document = byUri.get(uri);
		if (document == null)
			throw new InternalError('Document is not open: $uri');
		return document.applyChanges(version, changes) ? document : null;
	}

	public function close(uri:String):Void {
		var document = byUri.get(uri);
		if (document != null)
			uriByPath.remove(Paths.key(document.path));
		byUri.remove(uri);
	}

	public function get(uri:String):LspDocument {
		var document = byUri.get(uri);
		if (document == null)
			throw new InternalError('Document is not open: $uri');
		return document;
	}

	public function forPath(path:String):Null<LspDocument> {
		var uri = uriByPath.get(Paths.key(path));
		return uri == null ? null : byUri.get(uri);
	}

	public function uri(path:String):String {
		var known = uriByPath.get(Paths.key(path));
		return known == null ? FileUri.fromPath(path) : known;
	}
}
