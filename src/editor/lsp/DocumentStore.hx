package editor.lsp;

import editor.lsp.LspWire.LspPosition;
import editor.lsp.LspWire.LspRange;

import compiler.core.InternalError;
import compiler.core.JsonText;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import editor.lsp.LspProtocol.LspRequestError;
import std.json.JsonValue;
import workspace.FileUri;

/** One version of an open LSP document, with position conversion. Never changed: an edit makes the next version (`edited`). */
class LspDocument {
	public final uri:String;
	public final path:String;
	public final version:Int;
	public final source:String;
	public final snapshot:SourceFile;

	public function new(uri:String, path:String, version:Int, source:String, ?snapshot:SourceFile) {
		this.uri = uri;
		this.path = path;
		this.version = version;
		this.source = source;
		this.snapshot = snapshot ?? new SourceFile(path, source, false, path);
	}

	/** The document with the text `source`, or null when `version` is no later than this one's. */
	public function replaced(version:Int, source:String):Null<LspDocument>
		return version <= this.version ? null : new LspDocument(uri, path, version, source);

	/** The offset of zero-based LSP position `line`:`character` (UTF-16 units). */
	public function offset(line:Int, character:Int):ByteOffset
		return ByteOffset.of(snapshot.byteOffsetAt(line, character));

	/** The offset of zero-based LSP position `line`:`character`, clamped to document bounds for read-only queries. */
	public function clampedOffset(line:Int, character:Int):ByteOffset
		return ByteOffset.of(snapshot.clampedByteOffsetAt(line, character));

	/** The LSP position (zero-based line, UTF-16 character) of `offset`. */
	public function position(offset:ByteOffset):LspPosition
		return snapshot.lspPosition(offset.toInt());

	public function range(start:ByteOffset, end:ByteOffset):LspRange
		return {start: position(start), end: position(end)};

	/** The LSP range of `span`, a span of this document's text. */
	public function spanRange(span:SourceSpan):LspRange
		return range(ByteOffset.of(span.start), ByteOffset.of(span.end));

	/**
		The document with `changes` applied in order, or null when `version` is no later than this one's. A batch edits one `DocumentEdit` (UTF-8 bytes and line starts) and makes the `SourceFile`
		(encoding, line table and content hashes) once at the end, not once per change.
	 **/
	public function edited(version:Int, changes:Array<JsonValue>):Null<LspDocument> {
		if (version <= this.version)
			return null;
		if (changes.length == 0)
			return new LspDocument(uri, path, version, source, snapshot);
		var replaced:Null<String> = null, edit:Null<DocumentEdit> = null;
		for (change in changes) {
			var text = stringField(change, "text"),
				range = LspWire.field(change, "range");
			if (range == null) {
				replaced = text;
				edit = null;
				continue;
			}
			var current:DocumentEdit = if (edit != null) edit else {
				var created = replaced != null ? DocumentEdit.ofText(replaced) : DocumentEdit.ofSnapshot(snapshot,
					source);
				edit = created;
				created;
			};
			var start = positionField(range, "start"),
				end = positionField(range, "end"),
				startOffset = current.offset(start.line, start.character),
				endOffset = current.offset(end.line, end.character);
			if (endOffset < startOffset)
				throw new InternalError("LSP document change range is reversed");
			var rawLength = LspWire.field(change, "rangeLength");
			if (rawLength != null) {
				var length = JsonText.intOf(rawLength);
				if (length == null || length < 0)
					throw new InternalError('Field "rangeLength" must be a non-negative integer');
				if (length != current.utf16Length(startOffset, endOffset))
					throw new InternalError("LSP document change rangeLength does not match the replaced text");
			}
			current.replace(start.line, startOffset, end.line, endOffset, text);
		}
		var finalEdit = edit;
		var candidate = finalEdit != null ? finalEdit.text() : replaced != null ? replaced : source;
		return new LspDocument(uri, path, version, candidate);
	}

	static function positionField(value:JsonValue, name:String):{line:Int, character:Int} {
		var position = LspWire.field(value, name);
		if (position == null)
			throw new InternalError('Missing field "$name"');
		var line = JsonText.intOf(LspWire.field(position, "line")),
			character = JsonText.intOf(LspWire.field(position, "character"));
		if (line == null || character == null)
			throw new InternalError("LSP positions require integer line and character fields");
		return {line: line, character: character};
	}

	static function stringField(value:JsonValue, name:String):String {
		var field = LspWire.text(LspWire.field(value, name));
		if (field == null)
			throw new InternalError('Field "$name" must be a string');
		return field;
	}
}

/**
	The text of an open document while `LspDocument.edited` applies a batch: its UTF-8 bytes and line starts, which each
	change splices, positions resolving as `SourceFile.byteOffsetAt` does.
 **/
private class DocumentEdit {
	var bytes:std.bytes.Bytes;
	var lineStarts:Array<Int>;

	/** Whether `bytes` is known to be ASCII. A change that removes the last other byte leaves it false, which only costs a scan. */
	var isAscii:Bool;

	function new(bytes:std.bytes.Bytes, lineStarts:Array<Int>, isAscii:Bool) {
		this.bytes = bytes;
		this.lineStarts = lineStarts;
		this.isAscii = isAscii;
	}

	public static function ofText(text:String):DocumentEdit {
		var bytes = std.bytes.Bytes.ofString(text), starts = [0];
		var isAscii = scanLines(bytes, 0, starts);
		return new DocumentEdit(bytes, starts, isAscii);
	}

	/** The text of `snapshot`, which holds `source`: its bytes are only read, so they are shared unless already let go of. */
	public static function ofSnapshot(snapshot:SourceFile, source:String):DocumentEdit {
		var bytes = snapshot.bytes;
		return bytes.length == snapshot.byteLength
			? new DocumentEdit(bytes, snapshot.copyLineStarts(), snapshot.isAscii) : ofText(source);
	}

	/** Adds the line starts in `bytes`, which are at `base` in the document, to `starts`; answers whether `bytes` is ASCII. */
	static function scanLines(bytes:std.bytes.Bytes, base:Int, starts:Array<Int>):Bool {
		var seenBits = 0;
		for (index in 0...bytes.length) {
			var code = bytes.get(index);
			seenBits |= code;
			if (code == "\n".code)
				starts.push(base + index + 1);
		}
		return seenBits < 0x80;
	}

	/** The UTF-8 offset of zero-based LSP position `line`:`character` (UTF-16 units), as `SourceFile.byteOffsetAt`. */
	public function offset(line:Int, character:Int):Int {
		if (line < 0 || character < 0 || line >= lineStarts.length)
			throw new InternalError("LSP position is outside the source");
		var offset = lineStarts[line], end = lineEnd(line), units = 0;
		if (isAscii) {
			if (character > end - offset)
				throw new InternalError("LSP position is outside the source");
			return offset + character;
		}
		while (offset < end && units < character) {
			var width = SourceFile.utf8Width(bytes.get(offset)),
				utf16 = width == 4 ? 2 : 1;
			if (units + utf16 > character)
				throw new InternalError("LSP position splits a UTF-16 surrogate pair");
			units += utf16;
			offset += width;
		}
		if (units != character)
			throw new InternalError("LSP position is outside the source");
		return offset;
	}

	/** The length in UTF-16 units of the text from `start` to `end`, offsets `offset` gave. */
	public function utf16Length(start:Int, end:Int):Int {
		if (isAscii)
			return end - start;
		var units = 0, cursor = start;
		while (cursor < end) {
			var width = SourceFile.utf8Width(bytes.get(cursor));
			units += width == 4 ? 2 : 1;
			cursor += width;
		}
		return units;
	}

	/** Replaces `startOffset` (on `startLine`) to `endOffset` (on `endLine`) with `text`, keeping the line starts outside it. */
	public function replace(startLine:Int, startOffset:Int, endLine:Int, endOffset:Int, text:String):Void {
		var inserted = std.bytes.Bytes.ofString(text),
			tail = bytes.length - endOffset,
			next = std.bytes.Bytes.alloc(startOffset + inserted.length + tail);
		next.blit(0, bytes, 0, startOffset);
		next.blit(startOffset, inserted, 0, inserted.length);
		next.blit(startOffset + inserted.length, bytes, endOffset, tail);
		var delta = inserted.length - (endOffset - startOffset),
			starts = lineStarts.slice(0, startLine + 1);
		var insertedAscii = scanLines(inserted, startOffset, starts);
		isAscii = isAscii && insertedAscii;
		for (line in endLine + 1...lineStarts.length)
			starts.push(lineStarts[line] + delta);
		bytes = next;
		lineStarts = starts;
	}

	public function text():String
		return bytes.getString(0, bytes.length);

	function lineEnd(line:Int):Int {
		var end = line + 1 < lineStarts.length ? lineStarts[line + 1] - 1 : bytes.length;
		if (end > lineStarts[line] && bytes.get(end - 1) == "\r".code)
			end--;
		return end;
	}
}

/** Owns open-document identity independently of compiler module state. */
class DocumentStore {
	final byUri:Map<String, LspDocument> = [];
	final uriByPath:Map<String, String> = [];

	public function new() {}

	public function open(uri:String, version:Int, source:String):LspDocument {
		var document = new LspDocument(uri, FileUri.toPath(uri), version, source);
		adopt(document);
		return document;
	}

	/** Holds `document`, another store's, in place of what is open at its URI. */
	public function adopt(document:LspDocument):Void {
		var previous = byUri.get(document.uri);
		if (previous != null)
			uriByPath.remove(Paths.key(previous.path));
		byUri.set(document.uri, document);
		uriByPath.set(Paths.key(document.path), document.uri);
	}

	public function iterator():Iterator<LspDocument>
		return byUri.iterator();

	/**
		Applies parsed notification `request`, a `didOpen` when `opening` and else a `didChange`: the document as it is now, or
		null when the change is of a version it is past.
	 **/
	public function synchronize(request:JsonValue, opening:Bool):Null<LspDocument> {
		var params = LspWire.required(request, "params"),
			textDocument = LspWire.required(params, "textDocument"),
			uri = LspWire.requiredString(textDocument, "uri"),
			version = LspWire.requiredInt(textDocument, "version");
		if (opening)
			return open(uri, version, LspWire.requiredString(textDocument, "text"));
		var changes = LspWire.required(params, "contentChanges").asList();
		if (changes == null)
			throw new LspRequestError(-32602, 'Field "contentChanges" must be an array');
		return applyChanges(uri, version, changes);
	}

	public function replace(uri:String, version:Int, source:String):Null<LspDocument> {
		var document = byUri.get(uri);
		if (document == null)
			throw new InternalError('Document is not open: $uri');
		return next(document.replaced(version, source));
	}

	public function applyChanges(uri:String, version:Int, changes:Array<JsonValue>):Null<LspDocument> {
		var document = byUri.get(uri);
		if (document == null)
			throw new InternalError('Document is not open: $uri');
		return next(document.edited(version, changes));
	}

	/** Holds `version`, the next of an open document, when there is one. */
	function next(version:Null<LspDocument>):Null<LspDocument> {
		if (version != null)
			byUri.set(version.uri, version);
		return version;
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
