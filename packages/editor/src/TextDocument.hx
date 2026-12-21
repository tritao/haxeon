package haxeon.editor;

import haxeon.editor.SumTree.SeekBias;
import haxeon.editor.SumTree.SumTreeNode;
import std.bytes.Bytes;

/** Zero-based line and code-point column coordinate within a text document. */
struct LineColumn implements Equatable {
	/** Zero-based logical line (paragraph) index. */
	public final line:Int;

	/** Zero-based code-point offset from the start of `line`. */
	public final column:Int;

	/** Creates a line/column coordinate. */
	public function new(line:Int, column:Int) {
		this.line = line;
		this.column = column;
	}
}

/**
 * Immutable, zero-copy snapshot of a `TextDocument` or `TextDocumentBuffer`.
 *
 * Backed by a persistent `SumTree<TextChunk, TextSummary>`, so taking a snapshot
 * is O(1) and subsequent edits to the document never mutate earlier snapshots.
 */
class TextSnapshot {
	/** Revision at which this snapshot was taken. */
	public final revision:Int;

	/** Length in Unicode code points. */
	public final codepointCount:Int;

	/** Length in UTF-8 bytes. */
	public final utf8ByteLength:Int;

	/** Length in UTF-16 code units. */
	public final utf16Length:Int;

	/** Full text materialized lazily on demand. */
	public var text:String {
		get {
			var current = cachedText;
			if (current == null) {
				current = materializeText();
				cachedText = current;
			}
			return current;
		}
	}

	var cachedText:Null<String>;

	internal function new(final tree:SumTree<TextChunk, TextSummary>, revision:Int, ?cachedText:String) {
		this.revision = revision;
		this.cachedText = cachedText;
		var total = tree.summary();
		codepointCount = total.codepoints;
		utf8ByteLength = total.bytes;
		utf16Length = total.utf16;
	}

	/** The longest line in this snapshot, in code points. */
	public function longestLine():Int
		return tree.summary().longestLine;

	/** Reports the first broken structural invariant in the backing rope, or null when valid. */
	public function validate():Null<String>
		return tree.validate();

	/** Returns the text from code point `start` to `end`. Throws when outside the document. */
	public function sliceCodepoints(start:Int, end:Int):String {
		checkRange(start, end);
		if (start == end)
			return "";
		var first = chunkAt(start, SeekBias.Right);
		var last = chunkAt(end, SeekBias.Left);
		var firstOffset = first.chunk.byteOffsetOfCodepoint(start - first.codepoints);
		var lastOffset = last.chunk.byteOffsetOfCodepoint(end - last.codepoints);
		if (first.index == last.index)
			return first.chunk.sliceString(firstOffset, lastOffset);
		var parts = [first.chunk.sliceBytes(firstOffset, first.chunk.bytes.length)];
		for (chunk in tree.slice(first.index + 1, last.index))
			parts.push(chunk.bytes);
		parts.push(last.chunk.sliceBytes(0, lastOffset));
		return TextDocumentBuffer.joinBytes(parts).toString();
	}

	/** Converts a code-point offset to its UTF-8 byte offset in O(log n). */
	public function utf8OffsetForCodepoint(position:Int):Int {
		checkPosition(position);
		var found = chunkAt(position, SeekBias.Right);
		return found.bytes + found.chunk.byteOffsetOfCodepoint(position - found.codepoints);
	}

	/** Converts a code-point offset to its UTF-16 code-unit offset in O(log n). */
	public function utf16OffsetForCodepoint(position:Int):Int {
		checkPosition(position);
		var found = chunkAt(position, SeekBias.Right);
		return found.utf16 + found.chunk.utf16OffsetOfCodepoint(position - found.codepoints);
	}

	/** Converts a UTF-8 byte offset to its code-point offset in O(log n). Throws if inside a multi-byte character. */
	public function codepointOffsetForUtf8(position:Int):Int {
		if (position < 0 || position > utf8ByteLength)
			throw Exception("UTF-8 offset is outside the document");
		var found = chunkIn(Dimension.ByBytes, position, SeekBias.Right);
		return found.codepoints + found.chunk.codepointOfByte(position - found.bytes);
	}

	/** Converts a UTF-16 code-unit offset to its code-point offset in O(log n). Throws if inside a surrogate pair. */
	public function codepointOffsetForUtf16(position:Int):Int {
		if (position < 0 || position > utf16Length)
			throw Exception("UTF-16 offset is outside the document");
		var found = chunkIn(Dimension.ByUtf16, position, SeekBias.Right);
		return found.codepoints + found.chunk.codepointOfUtf16(position - found.utf16);
	}

	/** Returns the UTF-16 code unit at `position` (surrogates included), or -1 when out of bounds. */
	public function utf16UnitAt(position:Int):Int {
		if (position < 0 || position >= utf16Length)
			return -1;
		var found = chunkIn(Dimension.ByUtf16, position, SeekBias.Right);
		return found.chunk.utf16UnitAt(position - found.utf16);
	}

	/** How many paragraphs (logical lines) it has: one more than its line breaks. */
	public function paragraphCount():Int
		return tree.summary().newlines + 1;

	/** The zero-based paragraph index containing code point `position`. */
	public function paragraphIndexAtOffset(position:Int):Int {
		checkPosition(position);
		var found = chunkAt(position, SeekBias.Right);
		return found.newlines + found.chunk.newlinesBefore(position - found.codepoints);
	}

	/** The code points of paragraph `number`, without its trailing line break. Throws when out of bounds. */
	public function paragraphRangeAtIndex(number:Int):TextRange {
		var count = paragraphCount();
		if (number < 0 || number >= count)
			throw Exception("Paragraph index is outside the document");
		var start = number == 0 ? 0 : newlineOffset(number) + 1;
		var end = number + 1 == count ? codepointCount : newlineOffset(number + 1);
		return TextRange(start, end);
	}

	/** Converts a code-point offset to its zero-based line and column in O(log n). */
	public function lineColumnAtOffset(position:Int):LineColumn {
		checkPosition(position);
		var line = paragraphIndexAtOffset(position);
		var lineStart = line == 0 ? 0 : newlineOffset(line) + 1;
		return LineColumn(line, position - lineStart);
	}

	/** Converts a zero-based `line` and `column` (clamped to the line's end) to a code-point offset in O(log n). */
	public function offsetAtLineColumn(line:Int, column:Int):Int {
		var range = paragraphRangeAtIndex(line);
		var clampedColumn = column.clamp(0, range.end - range.start);
		return range.start + clampedColumn;
	}

	internal function backingTree():SumTree<TextChunk, TextSummary>
		return tree;

	internal function chunkAt(position:Int, bias:SeekBias):ChunkHit
		return chunkIn(Dimension.ByCodepoints, position, bias);

	function newlineOffset(number:Int):Int {
		var found = chunkIn(Dimension.ByNewlines, number, SeekBias.Left);
		return found.codepoints + found.chunk.codepointOfNewline(number - found.newlines);
	}

	function chunkIn(dimension:Dimension, target:Int, bias:SeekBias):ChunkHit {
		var node = tree.rootNode();
		var isLeft = bias == SeekBias.Left;
		var codepoints = 0;
		var bytes = 0;
		var utf16 = 0;
		var newlines = 0;
		var index = 0;
		while (node.height > 0) {
			var found:Null<SumTreeNode<TextChunk, TextSummary>> = null;
			for (child in node.children) {
				var summary = child.summary;
				var next = switch dimension {
					case Dimension.ByCodepoints: codepoints + summary.codepoints;
					case Dimension.ByBytes: bytes + summary.bytes;
					case Dimension.ByUtf16: utf16 + summary.utf16;
					case Dimension.ByNewlines: newlines + summary.newlines;
				};
				if (isLeft ? next >= target : next > target) {
					found = child;
					break;
				}
				codepoints += summary.codepoints;
				bytes += summary.bytes;
				utf16 += summary.utf16;
				newlines += summary.newlines;
				index += child.count;
			}
			if (found == null)
				return endHit();
			node = found;
		}
		for (position in 0...node.items.length) {
			var summary = node.itemSummaries[position];
			var next = switch dimension {
				case Dimension.ByCodepoints: codepoints + summary.codepoints;
				case Dimension.ByBytes: bytes + summary.bytes;
				case Dimension.ByUtf16: utf16 + summary.utf16;
				case Dimension.ByNewlines: newlines + summary.newlines;
			};
			if (isLeft ? next >= target : next > target)
				return ChunkHit(index + position, node.items[position], codepoints, bytes, utf16, newlines);
			codepoints += summary.codepoints;
			bytes += summary.bytes;
			utf16 += summary.utf16;
			newlines += summary.newlines;
		}
		return endHit();
	}

	function endHit():ChunkHit {
		var last = tree.locateIndex(tree.length - 1);
		var chunk = last.item;
		if (chunk == null)
			throw Exception("Document rope is unexpectedly empty");
		return ChunkHit(last.index, chunk, last.start.codepoints, last.start.bytes, last.start.utf16,
			last.start.newlines);
	}

	function materializeText():String {
		if (utf8ByteLength == 0)
			return "";
		var combined = Bytes.alloc(utf8ByteLength);
		var cursor = 0;
		for (chunk in tree.toArray()) {
			var data = chunk.bytes;
			if (data.length > 0) {
				combined.blit(cursor, data, 0, data.length);
				cursor += data.length;
			}
		}
		return combined.toString();
	}

	function checkPosition(position:Int):Void {
		if (position < 0 || position > codepointCount)
			throw Exception("Code-point offset is outside the document");
	}

	function checkRange(start:Int, end:Int):Void {
		if (start < 0 || end < start || end > codepointCount)
			throw Exception("Code-point range is outside the document");
	}
}

/** Caller-owned editable text whose public revision participates in reactive builds. */
class TextDocument implements Observable {
	/** Counts the changes; a build that reads the document rebuilds when it moves. */
	public private(set) var revision:Int;

	/** Its length, in code points. */
	public var codepointCount:Int {
		get {
			var _ = revision;
			return buffer.codepointCount;
		}
	}

	/** Its length, in UTF-8 bytes. */
	public var utf8ByteLength:Int {
		get {
			var _ = revision;
			return buffer.utf8ByteLength;
		}
	}

	/** Its length, in UTF-16 code units. */
	public var utf16Length:Int {
		get {
			var _ = revision;
			return buffer.utf16Length;
		}
	}

	/** The whole text. */
	public var text:String {
		get {
			var _ = revision;
			return buffer.text;
		}
	}

	@:unobservable var buffer:TextDocumentBuffer;

	/** A document holding `value`. */
	public function new(value:String) {
		buffer = TextDocumentBuffer(value);
		revision = buffer.revision;
	}

	/**
	 * The buffer that holds the text, shared rather than copied, for a view that keeps its own offsets over the
	 * document, such as a text editor. Edit through `replace`: a change made on the buffer does not move `revision`.
	 */
	public function storage():TextDocumentBuffer
		return buffer;

	/** Returns an O(1) zero-copy immutable snapshot of the current text. */
	public function snapshot():TextSnapshot {
		var _ = revision;
		return buffer.snapshot();
	}

	/** Replaces code points `start` to `end` with `replacement`. Returns false when that changes nothing. */
	public function replace(start:Int, end:Int, replacement:String):Bool {
		if (!buffer.replace(start, end, replacement))
			return false;
		revision = buffer.revision;
		return true;
	}

	/**
	 * The one replacement since revision `previous`, or null when there was more than one, so a reader can update
	 * incrementally or else start over.
	 */
	public function editSince(previous:Int):Null<TextDocumentEdit> {
		var _ = revision;
		return buffer.editSince(previous);
	}

	/** The most recent document change description, or null if no edits have occurred. */
	public function lastChange():Null<ChangeDesc> {
		var _ = revision;
		return buffer.lastChange();
	}

	/** The composed change from an earlier `fromRevision` to the current one, or null once no longer retained. */
	public function changeSince(fromRevision:Int):Null<ChangeDesc> {
		var _ = revision;
		return buffer.changeSince(fromRevision);
	}

	/** The text from code point `start` to `end`. Throws when the range is outside the text. */
	public function sliceCodepoints(start:Int, end:Int):String {
		var _ = revision;
		return buffer.sliceCodepoints(start, end);
	}

	/** How many paragraphs it has: one more than its line breaks. */
	public function paragraphCount():Int {
		var _ = revision;
		return buffer.paragraphCount();
	}

	/** The paragraph that code point `position` is in. */
	public function paragraphIndexAtOffset(position:Int):Int {
		var _ = revision;
		return buffer.paragraphIndexAtOffset(position);
	}

	/** The code points of paragraph `number`, without its line break. Throws when there is no such paragraph. */
	public function paragraphRangeAtIndex(number:Int):TextRange {
		var _ = revision;
		return buffer.paragraphRangeAtIndex(number);
	}

	/** The longest line in the document, in code points. */
	public function longestLine():Int {
		var _ = revision;
		return buffer.longestLine();
	}

	/** Converts a code-point offset to its UTF-8 byte offset in O(log n). */
	public function utf8OffsetForCodepoint(position:Int):Int {
		var _ = revision;
		return buffer.utf8OffsetForCodepoint(position);
	}

	/** Converts a code-point offset to its UTF-16 code-unit offset in O(log n). */
	public function utf16OffsetForCodepoint(position:Int):Int {
		var _ = revision;
		return buffer.utf16OffsetForCodepoint(position);
	}

	/** Converts a UTF-8 byte offset to its code-point offset in O(log n). */
	public function codepointOffsetForUtf8(position:Int):Int {
		var _ = revision;
		return buffer.codepointOffsetForUtf8(position);
	}

	/** Converts a UTF-16 code-unit offset to its code-point offset in O(log n). */
	public function codepointOffsetForUtf16(position:Int):Int {
		var _ = revision;
		return buffer.codepointOffsetForUtf16(position);
	}

	/** Returns the UTF-16 code unit at `position`, or -1 at or past the end. */
	public function utf16UnitAt(position:Int):Int {
		var _ = revision;
		return buffer.utf16UnitAt(position);
	}

	/** Converts a code-point offset to its zero-based line and column in O(log n). */
	public function lineColumnAtOffset(position:Int):LineColumn {
		var _ = revision;
		return buffer.lineColumnAtOffset(position);
	}

	/** Converts a zero-based `line` and `column` to a code-point offset in O(log n). */
	public function offsetAtLineColumn(line:Int, column:Int):Int {
		var _ = revision;
		return buffer.offsetAtLineColumn(line, column);
	}

	/** Reports the first broken structural invariant in the backing rope, or null when valid. */
	public function validate():Null<String> {
		var _ = revision;
		return buffer.validate();
	}
}

/**
 * Text storage and indexes backed by a persistent `SumTree<TextChunk, TextSummary>` rope.
 *
 * Each edit path-copies only the touched chunks and tree spine, leaving previous
 * `TextSnapshot` instances untouched in O(1) space and time.
 */
class TextDocumentBuffer {
	static inline var maximumChunkBytes:Int = 2048;
	static inline var minimumChunkBytes:Int = 1024;
	static inline var retainedChanges:Int = 64;

	/** Incremented after each non-no-op replacement. */
	public private(set) var revision:Int;

	/** Its length, in code points. */
	public private(set) var codepointCount:Int = 0;

	/** Its length, in UTF-8 bytes. */
	public private(set) var utf8ByteLength:Int = 0;

	/** Its length, in UTF-16 code units. */
	public private(set) var utf16Length:Int = 0;

	/** The whole text, materialized lazily on demand. */
	public var text:String {
		get return current.text;
	}

	var current:TextSnapshot;
	var lastEdit:Null<TextDocumentEdit>;
	var changeHistory:Array<ChangeDesc>;

	/** A buffer holding `value`. */
	public function new(value:String) {
		var initial = value == null ? "" : value;
		revision = 0;
		lastEdit = null;
		changeHistory = [];
		var tree = SumTree(chunkSummary, TextSummary.combine, TextSummary.zero,
			splitBytes(Bytes.ofString(initial)));
		current = TextSnapshot(tree, 0, initial);
		refreshTotals();
	}

	/** Returns an O(1) zero-copy immutable snapshot of the current buffer state. */
	public function snapshot():TextSnapshot
		return current;

	/** Replaces code points `start` to `end` with `replacement`. Returns false when that changes nothing. */
	public function replace(start:Int, end:Int, replacement:String):Bool {
		if (start < 0 || end < start || end > codepointCount)
			throw Exception("Code-point range is outside the document");
		var inserted = replacement == null ? "" : replacement;
		if (start == end && inserted.isEmpty())
			return false;
		if (inserted == current.sliceCodepoints(start, end))
			return false;
		var oldCount = codepointCount;
		var tree = current.backingTree();
		var first = current.chunkAt(start, SeekBias.Right);
		var last = end == start ? first : current.chunkAt(end, SeekBias.Left);
		var firstIndex = first.index;
		var lastIndex = last.index;
		var prefix = first.chunk.sliceBytes(0, first.chunk.byteOffsetOfCodepoint(start - first.codepoints));
		var suffix = last.chunk.sliceBytes(last.chunk.byteOffsetOfCodepoint(end - last.codepoints),
			last.chunk.bytes.length);
		var middle = Bytes.ofString(inserted);
		// A small remainder joins a neighbor so edits cannot leave a trail of tiny chunks.
		if (prefix.length + middle.length + suffix.length < minimumChunkBytes) {
			if (lastIndex + 1 < tree.length) {
				lastIndex++;
				suffix = joinBytes([suffix, tree.get(lastIndex).bytes]);
			} else if (firstIndex > 0) {
				firstIndex--;
				prefix = joinBytes([tree.get(firstIndex).bytes, prefix]);
			}
		}
		var chunks = splitBytes(joinBytes([prefix, middle, suffix]));
		var nextTree = tree.withReplaced(firstIndex, lastIndex + 1, chunks);
		revision++;
		current = TextSnapshot(nextTree, revision);
		refreshTotals();
		var insertedCodepoints = codepointCount - oldCount + (end - start);
		lastEdit = TextDocumentEdit(revision, start, end, start + insertedCodepoints, oldCount);
		changeHistory.push(ChangeDesc.replacement(oldCount, start, end, insertedCodepoints));
		if (changeHistory.length > retainedChanges)
			changeHistory.shift();
		return true;
	}

	/**
	 * The replacement that turned revision `previous` into the current one, or null when that took more than one
	 * replacement (or none). Lets a view of the document update only what the edit touched.
	 */
	public function editSince(previous:Int):Null<TextDocumentEdit> {
		var edit = lastEdit;
		return edit != null && edit.revision == revision && previous == revision - 1 ? edit : null;
	}

	/** The most recent document change description, or null if no edits have occurred. */
	public function lastChange():Null<ChangeDesc>
		return changeHistory.length == 0 ? null : changeHistory[changeHistory.length - 1];

	/** The composed change from an earlier `fromRevision` to the current one, or null once no longer retained. */
	public function changeSince(fromRevision:Int):Null<ChangeDesc> {
		if (fromRevision > revision || fromRevision < 0)
			return null;
		if (fromRevision == revision)
			return ChangeDesc.none(codepointCount);
		var needed = revision - fromRevision;
		if (needed > changeHistory.length)
			return null;
		var composed = changeHistory[changeHistory.length - needed];
		for (index in changeHistory.length - needed + 1...changeHistory.length)
			composed = composed.compose(changeHistory[index]);
		return composed;
	}

	/** The text from code point `start` to `end`. Throws when the range is outside the text. */
	public function sliceCodepoints(start:Int, end:Int):String
		return current.sliceCodepoints(start, end);

	/** How many paragraphs it has: one more than its line breaks. */
	public function paragraphCount():Int
		return current.paragraphCount();

	/** The paragraph that code point `position` is in. */
	public function paragraphIndexAtOffset(position:Int):Int
		return current.paragraphIndexAtOffset(position);

	/** The code points of paragraph `number`, without its line break. Throws when there is no such paragraph. */
	public function paragraphRangeAtIndex(number:Int):TextRange
		return current.paragraphRangeAtIndex(number);

	/** The longest line in the buffer, in code points. */
	public function longestLine():Int
		return current.longestLine();

	/** Converts a code-point offset to its UTF-8 byte offset in O(log n). */
	public function utf8OffsetForCodepoint(position:Int):Int
		return current.utf8OffsetForCodepoint(position);

	/** Converts a code-point offset to its UTF-16 code-unit offset in O(log n). */
	public function utf16OffsetForCodepoint(position:Int):Int
		return current.utf16OffsetForCodepoint(position);

	/** Converts a UTF-8 byte offset to its code-point offset in O(log n). */
	public function codepointOffsetForUtf8(position:Int):Int
		return current.codepointOffsetForUtf8(position);

	/** Converts a UTF-16 code-unit offset to its code-point offset in O(log n). */
	public function codepointOffsetForUtf16(position:Int):Int
		return current.codepointOffsetForUtf16(position);

	/** Returns the UTF-16 code unit at `position`, or -1 at or past the end. */
	public function utf16UnitAt(position:Int):Int
		return current.utf16UnitAt(position);

	/** Converts a code-point offset to its zero-based line and column in O(log n). */
	public function lineColumnAtOffset(position:Int):LineColumn
		return current.lineColumnAtOffset(position);

	/** Converts a zero-based `line` and `column` to a code-point offset in O(log n). */
	public function offsetAtLineColumn(line:Int, column:Int):Int
		return current.offsetAtLineColumn(line, column);

	/** Reports the first broken structural invariant in the backing rope, or null when valid. */
	public function validate():Null<String>
		return current.validate();

	function refreshTotals():Void {
		codepointCount = current.codepointCount;
		utf8ByteLength = current.utf8ByteLength;
		utf16Length = current.utf16Length;
	}

	static function chunkSummary(chunk:TextChunk):TextSummary
		return chunk.summary;

	internal static function joinBytes(parts:Array<Bytes>):Bytes {
		var length = 0;
		for (part in parts)
			length += part.length;
		var result = Bytes.alloc(length);
		var cursor = 0;
		for (part in parts) {
			if (part.length > 0) {
				result.blit(cursor, part, 0, part.length);
				cursor += part.length;
			}
		}
		return result;
	}

	static function splitBytes(bytes:Bytes):Array<TextChunk> {
		var count = ((bytes.length + maximumChunkBytes - 1) / maximumChunkBytes).toInt();
		if (count <= 1)
			return [TextChunk(bytes)];
		var chunks:Array<TextChunk> = [];
		var each = (bytes.length / count).toInt();
		var start = 0;
		for (index in 1...count) {
			var cut = each * index;
			while (cut > start && (bytes.get(cut) & 0xc0) == 0x80)
				cut--;
			if (cut <= start)
				throw Exception("Document chunk boundary did not advance");
			chunks.push(TextChunk(bytes.sub(start, cut - start)));
			start = cut;
		}
		chunks.push(TextChunk(bytes.sub(start, bytes.length - start)));
		return chunks;
	}
}

/** One replacement, in code points: `[start, oldEnd)` of the previous text became `[start, newEnd)`. */
class TextDocumentEdit {
	/** The revision the replacement produced. */
	public final revision:Int;

	/** Where the replaced range starts, in code points. */
	public final start:Int;

	/** Where it ended before the replacement. */
	public final oldEnd:Int;

	/** Where the inserted text ends now. */
	public final newEnd:Int;

	/** The document's length before the replacement. */
	public final previousCodepointCount:Int;

	/** A replacement at `revision`. */
	public function new(revision:Int, start:Int, oldEnd:Int, newEnd:Int, previousCodepointCount:Int) {
		this.revision = revision;
		this.start = start;
		this.oldEnd = oldEnd;
		this.newEnd = newEnd;
		this.previousCodepointCount = previousCodepointCount;
	}
}

private struct ChunkHit {

	public function new(public final index:Int, public final chunk:TextChunk, public final codepoints:Int,
			public final bytes:Int, public final utf16:Int, public final newlines:Int) {}
}

private enum Dimension {
	ByCodepoints;
	ByBytes;
	ByUtf16;
	ByNewlines;
}
