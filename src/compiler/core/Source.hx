package compiler.core;

import std.text.Format;
import std.thread.Mutex;

/** Immutable source text and its diagnostic path for one compiler input. */
@:allow(compiler.core.SourceFileTable)
class SourceFile {
	/** Process-wide dense id for compact `SourceSpan` packing (`SourceFileTable`), assigned lazily on first span. */
	var cachedSpanFileId = -1;
	public final path:String;
	public final physicalPath:String;
	public var text(default, null):String;
	/** True only when the configured source loader resolved this file from its standard-library root. */
	public final isStandardLibrarySource:Bool;
	/** The text's UTF-8, which it shares with `text`: never written. */
	public var bytes(default, null):std.bytes.Bytes;

	/** The length of the text in UTF-8 bytes, which stays when the text is let go of (`releaseText`): lines are found up to it. */
	public final byteLength:Int;

	/** Whether every byte is ASCII, so a byte offset is also a UTF-16 offset. Stays when the text is let go of. */
	public final isAscii:Bool;

	static final EMPTY_BYTES = std.bytes.Bytes.alloc(0);

	/**
	 * Why the compiler-owned code a span in this file covers was made: set only on a view of a file (`generatedView`), which
	 * spans of such code are in, one per file and reason.
	 */
	public final generatedReason:Null<String>;

	/** The file this one is a view of; the file itself when it is no view. */
	public final origin:SourceFile;

	/** FNV-1a of `path`, which identifies the file in a build's key of its sources (`CompilationContext.sourcesKey`). */
	public final pathHash:Int;

	/** One word per pair of line starts when every byte offset fits in 16 bits, otherwise one per line. */
	final lineStarts:IntColumn;
	final lineCount:Int;
	final hash:Int;
	final secondHash:Int;
	var cachedPathKey:Null<String> = null;
	var cachedPhysicalPathKey:Null<String> = null;

	/** This file's views, by reason (`generatedView`). */
	var views:Null<Map<String, SourceFile>> = null;

	/** `anchorIndex` of an anchor that is not this file's. */
	public static inline final NO_ANCHOR = -2;

	/** `anchorAt` of a position in no member declaration: the whole file is its anchor. */
	public static inline final FILE_ANCHOR = -1;

	/**
	 * The file's member declarations (`SourceAnchor`), sorted by start and none inside another, as the parse of this text found
	 * them (`declareAnchors`): their ranges, anchor ids and first lines. Empty until then, which anchors every position to the
	 * whole file.
	 */
	var anchorStarts = NO_ANCHORS;

	var anchorEnds = NO_ANCHORS;
	var anchorIds = NO_ANCHORS;
	var anchorLines = NO_ANCHORS;

	/** Where in `anchorIds` an id is: by slot, a power of two of them, the index plus one, or 0. None is looked through in order. */
	var anchorSlots:Null<IntColumn> = null;

	@:processWide("the empty column of every file without anchors, never written")
	static final NO_ANCHORS = new IntColumn();

	var wholeFile = -1;
	var anchorsDeclared = false;

	/** A source file of `text`, or, given `viewOf`, that file's view for `generatedReason` (`generatedView`). */
	public function new(path:String, text:String, isStandardLibrarySource:Bool = false, ?physicalPath:String,
			?generatedReason:String, ?viewOf:SourceFile) {
		this.path = path;
		var pathHash:Int = cast 0x811C9DC5;
		for (index in 0...path.byteLength())
			pathHash = (pathHash ^ path.utf8Bytes().get(index)) * 16777619;
		this.pathHash = pathHash;
		this.physicalPath = physicalPath ?? path;
		this.text = text;
		this.isStandardLibrarySource = isStandardLibrarySource;
		this.generatedReason = generatedReason;
		if (viewOf != null) {
			origin = viewOf;
			bytes = viewOf.bytes;
			byteLength = viewOf.byteLength;
			isAscii = viewOf.isAscii;
			lineStarts = viewOf.lineStarts;
			lineCount = viewOf.lineCount;
			hash = viewOf.hash;
			secondHash = viewOf.secondHash;
		} else {
			bytes = std.bytes.Bytes.overString(text);
			byteLength = bytes.length;
			var lines = 1;
			var contentHash:Int = cast 0x811C9DC5;
			var second:Int = cast 0x2545F491;
			var seenBits = 0;
			for (index in 0...bytes.length) {
				var code = bytes.get(index);
				seenBits |= code;
				contentHash = (contentHash ^ code) * 16777619;
				second = (((second << 5) | (second >>> 27)) ^ code) * (cast 0x85EBCA6B:Int);
				if (code == "\n".code)
					lines++;
			}
			lineCount = lines;
			lineStarts = new IntColumn();
			var compact = byteLength <= 0xffff, linesWritten = 1;
			lineStarts.reserve(compact ? (lines + 1) >> 1 : lines);
			lineStarts.push(0);
			if (lines > 1)
				for (index in 0...bytes.length)
					if (bytes.get(index) == "\n".code) {
						var offset = index + 1;
						if (compact && linesWritten % 2 == 1) {
							var last = lineStarts.length - 1;
							lineStarts[last] = lineStarts[last] | (offset << 16);
						} else
							lineStarts.push(offset);
						linesWritten++;
					}
			hash = contentHash;
			secondHash = second;
			isAscii = seenBits < 0x80;
			// Last: `this` escapes only once every other field is set.
			origin = this;
		}
	}

	/** Process-wide dense id for compact `SourceSpan` packing, assigned lazily so unspanned temporary files are not retained. */
	public inline function spanFileId():Int {
		var id = cachedSpanFileId;
		return id >= 0 ? id : SourceFileTable.register(this);
	}

	/**
	 * From now until `discardTransients`, notes which files this thread registers in `SourceFileTable`: a syntax pass whose
	 * `SourceSpan`s never escape it lets go of them there. Other threads register files of their own meanwhile, which stay.
	 */
	public static function trackTransients():Void
		SourceFileTable.trackTransients();

	/**
	 * Discards the non-generated files this thread registered since `trackTransients`, freeing them from `SourceFileTable` and
	 * releasing text/bytes on all but `keepText`. Only for passes on one thread whose `SourceSpan`s never escape.
	 */
	public static function discardTransients(?keepText:SourceFile):Void
		SourceFileTable.discardTransients(keepText);

	public inline function span(start:Int, end:Int):SourceSpan
		return new SourceSpan(this, start, end);

	/**
	 * Releases `text` (and optionally `bytes`, which keeps the text's storage) once parsing and typing no longer read source text, or once a session
	 * holds another version of the file (`Compiler.retireSources`). Spans in this file still find their path, lines and
	 * declarations, which stay.
	 */
	public function releaseText(releaseBytes:Bool = false):Void {
		text = "";
		if (releaseBytes) {
			bytes = EMPTY_BYTES;
			// Retained spans still need the declarations, but no longer need a separate lookup table.
			anchorSlots = null;
		}
		var existingViews = views;
		if (existingViews != null)
			for (view in existingViews) {
				view.text = "";
				if (releaseBytes)
					view.bytes = EMPTY_BYTES;
			}
	}

	/** Canonical lookup key for `path` (`Paths.key`), computed once on demand. */
	public function pathKey():String {
		var cached = cachedPathKey;
		if (cached != null)
			return cached;
		var key = Paths.key(path);
		cachedPathKey = key;
		return key;
	}

	/** Canonical lookup key for `physicalPath` (`Paths.key`), computed once on demand. */
	public function physicalPathKey():String {
		var cached = cachedPhysicalPathKey;
		if (cached != null)
			return cached;
		var key = physicalPath == path ? pathKey() : Paths.key(physicalPath);
		cachedPhysicalPathKey = key;
		return key;
	}

	/**
	 * The view of this file that spans of compiler-owned code made for `reason` are in: the same text, path and declarations,
	 * carrying the reason. One per file and reason.
	 */
	public function generatedView(reason:String):SourceFile {
		var source = origin, views = source.views;
		if (views == null)
			source.views = views = [];
		var view = views.get(reason);
		if (view == null)
			views.set(reason, view = new SourceFile(source.path, source.text, source.isStandardLibrarySource,
				source.physicalPath, reason, source));
		return view;
	}

	/**
	 * Records the member declarations a parse of this text found, by range and name (`SourceAnchor.key`), once: every parse of
	 * one text under one set of defines finds the same. A range inside one already taken is left out, so no two overlap.
	 */
	public function declareAnchors(starts:Array<Int>, ends:Array<Int>, keys:Array<String>):Void {
		if (origin != this) {
			origin.declareAnchors(starts, ends, keys);
			return;
		}
		if (anchorsDeclared)
			return;
		var order = [for (index in 0...starts.length) index], ordered = true;
		for (index in 1...starts.length)
			if (starts[index] <= starts[index - 1]) {
				ordered = false;
				break;
			}
		// A total order: of two declarations with one range, the one kept must not depend on the sort. A store gives them in order.
		if (!ordered)
			order.sort((a, b) -> starts[a] != starts[b] ? starts[a] - starts[b] : ends[a] != ends[b] ? ends[b]
				- ends[a] : std.Comparison.compare(keys[a], keys[b]));
		var kept = new IntColumn(),
			keptEnds = new IntColumn(),
			ids = new IntColumn(),
			lines = new IntColumn(),
			lastEnd = -1;
		for (column in [kept, keptEnds, ids, lines])
			column.reserve(order.length);
		for (index in order) {
			var start = starts[index], end = ends[index];
			if (start < lastEnd || start < 0 || end < start || end > byteLength)
				continue;
			var id = SourceAnchor.of(path, keys[index]).id;
			kept.push(start);
			keptEnds.push(end);
			ids.push(id);
			lines.push(lineAt(start));
			lastEnd = end;
		}
		anchorStarts = kept;
		anchorEnds = keptEnds;
		anchorIds = ids;
		anchorLines = lines;
		// Tiny files use the same short reverse scan as retired sources.
		anchorSlots = ids.length <= 8 ? null : slotsOf(ids);
		anchorsDeclared = true;
	}

	/** The declaration whose range holds `offset`, as an index for `anchorId` and the others, or `FILE_ANCHOR`. */
	public function anchorAt(offset:Int):Int {
		if (origin != this)
			return origin.anchorAt(offset);
		var low = 0, high = anchorStarts.length;
		while (low < high) {
			var middle = low + ((high - low) >> 1);
			if (anchorStarts[middle] <= offset)
				low = middle + 1;
			else
				high = middle;
		}
		return low > 0 && offset < anchorEnds[low - 1] ? low - 1 : FILE_ANCHOR;
	}

	/** The index of anchor `id` in this file (`FILE_ANCHOR` for the whole file), or `NO_ANCHOR`. */
	public function anchorIndex(id:Int):Int {
		if (origin != this)
			return origin.anchorIndex(id);
		if (id == anchorId(FILE_ANCHOR))
			return FILE_ANCHOR;
		var slots = anchorSlots;
		if (slots == null) {
			// As `slotsOf` has it for repeated ids: the last declaration wins.
			var i = anchorIds.length;
			while (i > 0) {
				i--;
				if (anchorIds[i] == id)
					return i;
			}
			return NO_ANCHOR;
		}
		var found = slots[slotOf(slots, anchorIds, id)];
		return found == 0 ? NO_ANCHOR : found - 1;
	}

	/** The slots of `ids` (`anchorSlots`), at most half of them taken. */
	static function slotsOf(ids:IntColumn):IntColumn {
		var size = 4, slots = new IntColumn();
		while (size < ids.length * 2)
			size <<= 1;
		slots.reserve(size);
		slots.resize(size);
		for (index in 0...ids.length)
			slots[slotOf(slots, ids, ids[index])] = index + 1;
		return slots;
	}

	/** The slot that holds `id`, or the free one it goes in. */
	static function slotOf(slots:IntColumn, ids:IntColumn, id:Int):Int {
		var mask = slots.length - 1, mixed = id * -1640531535, slot = (mixed ^ (mixed >>> 16)) & mask;
		while (true) {
			var held = slots[slot];
			if (held == 0 || ids[held - 1] == id)
				return slot;
			slot = slot + 1 & mask;
		}
	}

	/**
	 * Moves the text, and what is found by position or declaration, out of the heap when a waiting server does so (`ColdArena`): the
	 * text for all that hold it, and `bytes` with it.
	 */
	public function keepCold():Void {
		if (origin != this) {
			origin.keepCold();
			return;
		}
		lineStarts.keepCold();
		anchorStarts.keepCold();
		anchorEnds.keepCold();
		anchorIds.keepCold();
		anchorLines.keepCold();
		var slots = anchorSlots;
		if (slots != null)
			slots.keepCold();
		if (!text.isEmpty())
			ColdArena.keepText(text, bytes);
	}

	/** The member declaration ranges and anchor keys recorded by `declareAnchors`, for store persistence without reparsing. */
	public function anchorDeclarations():{starts:Array<Int>, ends:Array<Int>, keys:Array<String>} {
		if (origin != this)
			return origin.anchorDeclarations();
		var count = anchorStarts.length;
		return {
			starts: [for (i in 0...count) anchorStarts[i]],
			ends: [for (i in 0...count) anchorEnds[i]],
			keys: [for (i in 0...count) SourceAnchor.at(anchorIds[i]).key]
		};
	}

	/** How many member declarations the file has (`anchorId` and the others take an index below it). */
	public function anchorCount():Int
		return origin.anchorIds.length;

	/** The anchor id of declaration `index`. */
	public function anchorId(index:Int):Int {
		if (origin != this)
			return origin.anchorId(index);
		if (index != FILE_ANCHOR)
			return anchorIds[index];
		if (wholeFile < 0)
			wholeFile = SourceAnchor.file(path);
		return wholeFile;
	}

	/**
	 * A name for byte `offset` that text outside the member declaration holding it leaves as it is: the offset within the
	 * declaration and a digest of the declaration's name (the anchor's id is one process's number, which a restart gives another).
	 * For generated names that code kept across an edit or a restart holds.
	 */
	public function placeName(offset:Int):String {
		var index = anchorAt(offset);
		var digest = TextDigest.sha256(SourceAnchor.at(anchorId(index)).key);
		return '${offset - anchorOffset(index)}.${digest.slice(digest.startIndex(), digest.utf8Bytes().textIndex(8))}';
	}

	/** The byte offset declaration `index` starts at. */
	public inline function anchorOffset(index:Int):Int
		return index == FILE_ANCHOR ? 0 : origin.anchorStarts[index];

	/** The length in bytes of declaration `index`. */
	public inline function anchorLength(index:Int):Int
		return index == FILE_ANCHOR ? byteLength : origin.anchorEnds[index] - origin.anchorStarts[index];

	/**
	 * Where the member declaration at `start`...`end` is in `current`, another text of this file: its start there, or -1 when the
	 * range is no member declaration's, or `current` has none of that name and length. Reads neither text, which may be released.
	 */
	public function declarationStartIn(current:SourceFile, start:Int, end:Int):Int {
		if (origin != this)
			return origin.declarationStartIn(current, start, end);
		var index = anchorAt(start);
		if (index == FILE_ANCHOR || anchorStarts[index] != start || anchorEnds[index] != end)
			return -1;
		var there = current.origin, found = there.anchorIndex(anchorIds[index]);
		return found >= 0 && there.anchorEnds[found] - there.anchorStarts[found] == end - start
			? there.anchorStarts[found] : -1;
	}

	/** The line declaration `index` starts on. */
	public inline function anchorLine(index:Int):Int
		return index == FILE_ANCHOR ? 1 : origin.anchorLines[index];

	/**
	 * The length in bytes of `text` when the source holds exactly it at byte `offset`, or -1 when it does not. Compares in place:
	 * it costs no allocation.
	 */
	public function utf8LengthAt(offset:Int, text:String):Int {
		var length = text.byteLength();
		if (offset < 0 || offset + length > bytes.length)
			return -1;
		for (index in 0...length)
			if (bytes.get(offset + index) != text.utf8Bytes().get(index))
				return -1;
		return length;
	}

	public function slice(start:Int, end:Int):String {
		if (start < 0 || end < start || end > bytes.length)
			throw new InternalError('Source range $start...$end is outside "$path"');
		return bytes.getString(start, end - start);
	}

	public function byteOffsetForStringOffset(offset:Int):Int {
		if (offset < 0)
			throw new InternalError("String offset is outside the source");
		if (isAscii) {
			if (offset > bytes.length)
				throw new InternalError("String offset is outside the source");
			return offset;
		}
		var cursor = 0, characters = 0;
		while (characters < offset) {
			if (cursor >= bytes.length)
				throw new InternalError("String offset is outside the source");
			var width = utf8Width(bytes.get(cursor));
			characters += width == 4 ? 2 : 1;
			if (characters > offset)
				throw new InternalError("String offset splits a surrogate pair");
			cursor += width;
		}
		return cursor;
	}

	public function stringOffsetForByteOffset(offset:Int):Int {
		if (offset < 0 || offset > bytes.length)
			throw new InternalError("Byte offset is outside the source");
		if (isAscii)
			return offset;
		var cursor = 0, characters = 0;
		while (cursor < offset) {
			var width = utf8Width(bytes.get(cursor));
			if (cursor + width > offset)
				throw new InternalError("Byte offset splits a UTF-8 sequence");
			characters += width == 4 ? 2 : 1;
			cursor += width;
		}
		return characters;
	}

	/** The byte offset each line starts at, in a new array the caller may change. */
	public function copyLineStarts():Array<Int>
		return [for (line in 0...lineCount) lineStart(line)];

	inline function lineStart(line:Int):Int
		return byteLength > 0xffff ? lineStarts[line] : (lineStarts[line >> 1] >>> ((line & 1) << 4)) & 0xffff;

	/** One-based line containing an offset, found without rescanning source text. */
	public function lineAt(offset:Int):Int {
		if (offset < 0 || offset > byteLength)
			throw new InternalError('Source offset $offset is outside "$path"');
		var low = 0, high = lineCount;
		while (low < high) {
			var middle = low + ((high - low) >> 1);
			if (lineStart(middle) <= offset)
				low = middle + 1;
			else
				high = middle;
		}
		return low;
	}

	/**
	 * One-based line containing `offset`, checking `hintLine` first (one array read instead of a binary search for
	 * single-line spans).
	 */
	public inline function lineAtFrom(offset:Int, hintLine:Int):Int
		return (offset >= 0 && offset <= byteLength && hintLine > 0 && hintLine <= lineCount
			&& offset >= lineStart(hintLine - 1)
			&& (hintLine == lineCount || offset < lineStart(hintLine))) ? hintLine : lineAt(offset);

	/** One-based column containing an offset. */
	public function columnAt(offset:Int):Int {
		var line = lineAt(offset);
		return offset - lineStart(line - 1) + 1;
	}

	/** One-based column of an offset on a line already found with `lineAt`. */
	public inline function columnOnLine(offset:Int, line:Int):Int
		return offset - lineStart(line - 1) + 1;

	/** One-based line and column containing an offset, using a single line lookup. */
	public function lineColumnAt(offset:Int):{line:Int, column:Int} {
		var line = lineAt(offset);
		return {line: line, column: offset - lineStart(line - 1) + 1};
	}

	/** Convert a zero-based LSP UTF-16 position to the compiler's UTF-8 byte offset, clamping past-EOF positions. */
	public function clampedByteOffsetAt(line:Int, character:Int):Int {
		if (line < 0 || lineCount == 0)
			return 0;
		if (line >= lineCount)
			return bytes.length;
		if (character <= 0)
			return lineStart(line);
		var offset = lineStart(line), end = lineEnd(line), units = 0;
		if (isAscii) {
			var max = end - offset;
			return max <= 0 ? offset : offset + (character < max ? character : max);
		}
		while (offset < end && units < character) {
			var code = bytes.get(offset),
				width = utf8Width(code),
				utf16 = width == 4 ? 2 : 1;
			if (units + utf16 > character)
				break;
			units += utf16;
			offset += width;
		}
		return offset;
	}

	/** Convert a zero-based LSP UTF-16 position to the compiler's UTF-8 byte offset. */
	public function byteOffsetAt(line:Int, character:Int):Int {
		if (line < 0 || character < 0 || line >= lineCount)
			throw new InternalError("LSP position is outside the source");
		var offset = lineStart(line), end = lineEnd(line), units = 0;
		if (isAscii) {
			// Character 0 is on every line, even one whose `end` is before its start because the bytes were let go of.
			if (character > 0 && character > end - offset)
				throw new InternalError("LSP position is outside the source");
			return offset + character;
		}
		while (offset < end && units < character) {
			var code = bytes.get(offset),
				width = utf8Width(code),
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

	/** Convert a compiler UTF-8 byte offset to a zero-based LSP UTF-16 position. */
	public function lspPosition(offset:Int):{line:Int, character:Int} {
		var line = lineAt(offset) - 1, cursor = lineStart(line);
		if (isAscii || bytes.length < offset)
			return {line: line, character: offset - cursor};
		var units = 0;
		while (cursor < offset) {
			var width = utf8Width(bytes.get(cursor));
			if (cursor + width > offset)
				throw new InternalError("Compiler position splits a UTF-8 sequence");
			units += width == 4 ? 2 : 1;
			cursor += width;
		}
		return {line: line, character: units};
	}

	function lineEnd(line:Int):Int {
		var end = line + 1 < lineCount ? lineStart(line + 1) - 1 : bytes.length;
		if (end > lineStart(line) && bytes.get(end - 1) == "\r".code)
			end--;
		return end;
	}

	/** The length of the UTF-8 sequence that lead byte `code` starts, in well-formed text. */
	public static inline function utf8Width(code:Int):Int
		return code < 0x80 ? 1 : code < 0xE0 ? 2 : code < 0xF0 ? 3 : 4;

	/** The same identity as `strongHash` for bytes that are not a source file. */
	public static function hashBytes(bytes:std.bytes.Bytes):String {
		var first:Int = cast 0x811C9DC5, second:Int = cast 0x2545F491;
		for (index in 0...bytes.length) {
			var code = bytes.get(index);
			first = (first ^ code) * 16777619;
			second = (((second << 5) | (second >>> 27)) ^ code) * (cast 0x85EBCA6B:Int);
		}
		return Format.hex(first, 8).toUpperCase() + Format.hex(second, 8).toUpperCase() + "-" + bytes.length;
	}

	/**
	 * A 64-bit identity of the source bytes (two independent 32-bit hashes) plus their length, as text. Strong enough to tell
	 * two edits of one file apart for cache keys; `contentHash` alone (32 bits) is not.
	 */
	public function strongHash():String
		return Format.hex(hash, 8).toUpperCase() + Format.hex(secondHash, 8).toUpperCase() + "-" + byteLength;

	/** Stable FNV-1a identity of the UTF-8 source snapshot used for compilation. */
	public function contentHash():Int
		return hash;

	/** The second, independent hash of the snapshot: with `contentHash`, its 64-bit identity. */
	public function secondContentHash():Int
		return secondHash;
}

/**
 * Process-wide registry of `SourceFile` instances and overflow spans for compact 64-bit `SourceSpan` values.
 * Chunks never move once allocated, so hot reads (`at`, `overflowField`) need no lock.
 */
@:threadSafe
@:allow(compiler.core.SourceFile)
@:allow(compiler.core.SourceSpan)
private class SourceFileTable {
	static inline final FAST_SIZE = 4096;
	static inline final CHUNK_BITS = 10;
	static inline final CHUNK_SIZE = 1 << CHUNK_BITS;
	static inline final CHUNK_MASK = CHUNK_SIZE - 1;

	static inline final OVERFLOW_FIELDS = 3;
	static inline final OVERFLOW_CHUNK_BITS = 10;
	static inline final OVERFLOW_CHUNK_SIZE = 1 << OVERFLOW_CHUNK_BITS;
	static inline final OVERFLOW_CHUNK_MASK = OVERFLOW_CHUNK_SIZE - 1;

	@:processWide("guards registration of SourceFile instances and overflow SourceSpan entries across parallel workers")
	static final lock = new Mutex();

	@:processWide("first 4096 registered SourceFile instances for single-load lock-free lookup")
	static final fastFiles:Array<Null<SourceFile>> = {var slots: Array<Null<SourceFile>> = [];
	slots.resize(FAST_SIZE);
	slots;
	};

	@:processWide("registered SourceFile instances beyond FAST_SIZE by id: chunks never move once allocated")
	static final chunks:Array<Null<Array<Null<SourceFile>>>> = {var slots: Array<Null<Array<Null<SourceFile>>>> = [];
	slots.resize(1 << 11);
	slots;
	};

	@:processWide("number of registered SourceFile instances, written under lock")
	static var count = 0;

	@:processWide("interned synthetic SourceFiles for SourceSpan.generated(reason), guarded by lock")
	static final generatedByReason:Map<String, SourceFile> = [];

	@:processWide("overflow SourceSpan entries (fileId, start, end) by index: chunks never move once allocated")
	static final overflowChunks:Array<Null<Array<Int>>> = {var slots: Array<Null<Array<Int>>> = [];
	slots.resize(1 << 10);
	slots;
	};

	@:processWide("number of overflow SourceSpan entries, written under lock")
	static var overflowCount = 0;

	/** The ids of the files the running thread registered since `trackTransients`, null while it tracks none. */
	@:threadScoped("active transient file registrations on this thread between SourceFile.trackTransients and discardTransients")
	static final transients = new std.thread.ThreadLocal<Null<Array<Int>>>();

	static function trackTransients():Void
		transients.value = [];

	static function discardTransients(keepText:Null<SourceFile>):Void {
		var ids = transients.value;
		transients.value = null;
		if (ids == null)
			return;
		lock.acquire();
		for (id in ids) {
			var entry = id < FAST_SIZE ? fastFiles[id] : slowAt(id);
			if (id < FAST_SIZE)
				fastFiles[id] = null;
			else {
				var overflowId = id - FAST_SIZE, chunk = chunks[overflowId >> CHUNK_BITS];
				if (chunk != null)
					chunk[overflowId & CHUNK_MASK] = null;
			}
			if (entry != null) {
				entry.cachedSpanFileId = -1;
				if (entry != keepText)
					entry.releaseText(true);
			}
		}
		// The ids at the end that no file has any more are given out again; one below another thread's file is not.
		while (count > 0 && (count <= FAST_SIZE ? fastFiles[count - 1] : slowAt(count - 1)) == null)
			count--;
		lock.release();
	}

	static function register(file:SourceFile):Int {
		lock.acquire();
		var existing = file.cachedSpanFileId;
		if (existing >= 0) {
			lock.release();
			return existing;
		}
		var id = count;
		if (id < FAST_SIZE) {
			fastFiles[id] = file;
		} else {
			var overflowId = id - FAST_SIZE, ci = overflowId >> CHUNK_BITS;
			var chunk = chunks[ci];
			if (chunk == null) {
				if (ci >= chunks.length) {
					lock.release();
					throw new InternalError('More than ${FAST_SIZE + chunks.length * CHUNK_SIZE} source files');
				}
				chunk = [];
				chunk.resize(CHUNK_SIZE);
				chunks[ci] = chunk;
			}
			chunk[overflowId & CHUNK_MASK] = file;
		}
		file.cachedSpanFileId = id;
		count = id + 1;
		var tracked = file.generatedReason == null ? transients.value : null;
		if (tracked != null)
			tracked.push(id);
		lock.release();
		return id;
	}

	static inline function at(id:Int):SourceFile {
		var file = id < FAST_SIZE ? fastFiles[id] : slowAt(id);
		return file != null ? file : missingFile(id);
	}

	static function slowAt(id:Int):Null<SourceFile> {
		var overflowId = id - FAST_SIZE;
		var chunk = chunks[overflowId >> CHUNK_BITS];
		return chunk == null ? null : chunk[overflowId & CHUNK_MASK];
	}

	static function missingFile(id:Int):SourceFile
		throw new InternalError('No source file $id');

	static function generatedFile(reason:String):SourceFile {
		lock.acquire();
		var existing = generatedByReason.get(reason);
		if (existing != null) {
			lock.release();
			return existing;
		}
		lock.release();
		var made = new SourceFile("<generated:" + reason + ">", "").generatedView(reason);
		lock.acquire();
		var winner = generatedByReason.get(reason);
		if (winner == null) {
			generatedByReason.set(reason, made);
			winner = made;
		}
		lock.release();
		return winner;
	}

	static function addOverflow(fileId:Int, start:Int, end:Int):Int {
		lock.acquire();
		var index = overflowCount, ci = index >> OVERFLOW_CHUNK_BITS;
		var chunk = overflowChunks[ci];
		if (chunk == null) {
			if (ci >= overflowChunks.length) {
				lock.release();
				throw new InternalError('More than ${overflowChunks.length * OVERFLOW_CHUNK_SIZE} overflow source spans');
			}
			chunk = [];
			chunk.resize(OVERFLOW_CHUNK_SIZE * OVERFLOW_FIELDS);
			overflowChunks[ci] = chunk;
		}
		var base = (index & OVERFLOW_CHUNK_MASK) * OVERFLOW_FIELDS;
		chunk[base] = fileId;
		chunk[base + 1] = start;
		chunk[base + 2] = end;
		overflowCount = index + 1;
		lock.release();
		return index;
	}

	static function overflowField(index:Int, field:Int):Int {
		var chunk = overflowChunks[index >> OVERFLOW_CHUNK_BITS];
		if (chunk == null)
			throw new InternalError('No overflow source span $index');
		return chunk[(index & OVERFLOW_CHUNK_MASK) * OVERFLOW_FIELDS + field];
	}

	static function overflowFile(raw:Int64):SourceFile
		return at(overflowField(std.Int64.toInt(raw & (0x7FFFFFFF:Int64)), 0));

	static function overflowStart(raw:Int64):Int
		return overflowField(std.Int64.toInt(raw & (0x7FFFFFFF:Int64)), 1);

	static function overflowEnd(raw:Int64):Int
		return overflowField(std.Int64.toInt(raw & (0x7FFFFFFF:Int64)), 2);
}

/**
 * Half-open UTF-8 byte range within a single {@link SourceFile}, packed into an unboxed 64-bit integer:
 * - bit 63 == 0 (inline): `fileId` (19 bits, bits 44..62) | `start` (22 bits, bits 22..43) | `end` (22 bits, bits 0..21)
 * - bit 63 == 1 (overflow): index into `SourceFileTable.overflowChunks` in bits 0..30 for spans exceeding inline limits.
 *
 * What was written at a reference is the AST node's (`AstReference`), not its span's.
 */
abstract SourceSpan(Int64) {
	static inline final OFFSET_BITS = 22;
	static inline final FILE_SHIFT = 44;
	static inline final OFFSET_MASK = 0x3FFFFF;
	static inline final FILE_MASK = 0x7FFFF;
	static inline final INV_OFFSET_MASK = -4194304;
	static inline final INV_FILE_MASK = -524288;

	public var file(get, never):SourceFile;
	public var start(get, never):Int;
	public var end(get, never):Int;

	/** Why compiler-owned syntax was made, which its file says (`SourceFile.generatedView`); null for source syntax. */
	public var generatedReason(get, never):Null<String>;

	public inline function new(file:SourceFile, start:Int, end:Int) {
		this = pack(file.spanFileId(), start, end);
	}

	static inline function fromRaw(raw:Int64):SourceSpan
		return cast raw;

	static inline function pack(fileId:Int, start:Int, end:Int):Int64 {
		return if (((start | end) & INV_OFFSET_MASK) == 0 && (fileId & INV_FILE_MASK) == 0) {
			((fileId:Int64) << FILE_SHIFT) | ((start:Int64) << OFFSET_BITS) | (end:Int64);
		} else {
			packOverflow(fileId, start, end);
		}
	}

	static function packOverflow(fileId:Int, start:Int, end:Int):Int64 {
		var index = SourceFileTable.addOverflow(fileId, start, end);
		return std.Int64.make(cast 0x80000000, index);
	}

	inline function get_file():SourceFile {
		return this >= (0:Int64)
			? SourceFileTable.at(std.Int64.toInt(this >>> FILE_SHIFT)) : SourceFileTable.overflowFile(this);
	}

	inline function get_start():Int {
		return this >= (0:Int64)
			? std.Int64.toInt((this >>> OFFSET_BITS) & (OFFSET_MASK:Int64)) : SourceFileTable.overflowStart(this);
	}

	inline function get_end():Int {
		return this >= (0:Int64)
			? std.Int64.toInt(this & (OFFSET_MASK:Int64)) : SourceFileTable.overflowEnd(this);
	}

	inline function get_generatedReason():Null<String>
		return file.generatedReason;

	public static function generated(reason:String):SourceSpan
		return new SourceSpan(SourceFileTable.generatedFile(reason), 0, 0);

	/** A span of compiler-owned code placed in `file`, made for `reason`. */
	public static function generatedIn(file:SourceFile, start:Int, end:Int, reason:String):SourceSpan
		return new SourceSpan(file.generatedView(reason), start, end);

	/** The range covering both spans, in this one's file; it stays generated only when both were, for the same reason. */
	public inline function merge(other:SourceSpan):SourceSpan {
		var otherRaw:Int64 = cast other;
		return if (this >= (0:Int64) && otherRaw >= (0:Int64)
			&& (this >>> FILE_SHIFT) == (otherRaw >>> FILE_SHIFT)) {
				var s1 = std.Int64.toInt((this >>> OFFSET_BITS) & (OFFSET_MASK:Int64)),
					s2 = std.Int64.toInt((otherRaw >>> OFFSET_BITS) & (OFFSET_MASK:Int64)),
					e1 = std.Int64.toInt(this & (OFFSET_MASK:Int64)),
					e2 = std.Int64.toInt(otherRaw & (OFFSET_MASK:Int64));
				fromRaw((this & ((FILE_MASK:Int64) << FILE_SHIFT))
					| (((s1 < s2 ? s1 : s2):Int64) << OFFSET_BITS)
					| ((e1 > e2 ? e1 : e2):Int64));
			} else {
			mergeSlow(other);
		}
	}

	function mergeSlow(other:SourceSpan):SourceSpan {
		var mergedStart = start < other.start ? start : other.start,
			mergedEnd = end > other.end ? end : other.end,
			source = file,
			reason = source.generatedReason;
		return new SourceSpan(reason != null && reason == other.generatedReason ? source : source.origin, mergedStart,
			mergedEnd);
	}
}
