package haxeon.editor;

import std.bytes.Bytes;
import std.text.StringBuilder;

/** Caller-owned editable text whose public revision participates in reactive builds. */
class TextDocument implements Observable {
	/** Counts the changes; a build that reads the document rebuilds when it moves. */
	public var revision(default, null):Int;

	/** Its length, in code points. */
	public var codepointCount(get, never):Int;


	/** The whole text. */
	public var text(get, never):String;
	@:unobservable var buffer:TextDocumentBuffer;

	/** A document holding `value`. */
	public function new(value:String) {
		buffer = new TextDocumentBuffer(value);
		revision = buffer.revision;
	}

	/**
	 * The buffer that holds the text, shared rather than copied, for a view that keeps its own offsets over the document, such
	 * as a text editor. Edit through `replace`: a change made on the buffer does not move `revision`.
	 */
	public function storage():TextDocumentBuffer return buffer;

	function get_codepointCount():Int {
		var _ = revision;
		return buffer.codepointCount;
	}
	function get_text():String {
		var _ = revision;
		return buffer.text;
	}

	/** Replaces code points `start` to `end` with `replacement`. Returns false when that changes nothing. */
	public function replace(start:Int, end:Int, replacement:String):Bool {
		if (!buffer.replace(start, end, replacement)) return false;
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
}

/** Text storage and indexes used by a widget's private editor state. */
class TextDocumentBuffer {
	static inline var targetBytes:Int = 2048;
	/** Incremented after each non-no-op replacement. */
	public var revision(default, null):Int;

	/** Its length, in code points. */
	public var codepointCount(default, null):Int = 0;


	/** The whole text. */
	public var text(get, never):String;

	var segments:Array<TextOffsetMap>;
	var codepointStarts:Array<Int>;
	var paragraphStarts:Array<Int>;
	var cachedText:Null<String>;
	var lastEdit:Null<TextDocumentEdit>;

	/** A buffer holding `value`. */
	public function new(value:String) {
		revision = 0;
		segments = split(value == null ? "" : value);
		codepointStarts = [];
		paragraphStarts = [];
		cachedText = value == null ? "" : value;
		reindex();
	}

	/** The whole text, joined from its segments. */
	public function get_text():String {
		if (cachedText == null) {
			var buffer = new StringBuilder();
			for (segment in segments)
				buffer.append(segment.text);
			cachedText = buffer.toString();
		}
		return cachedText;
	}

	/** Replaces code points `start` to `end` with `replacement`. Returns false when that changes nothing. */
	public function replace(start:Int, end:Int, replacement:String):Bool {
		checkRange(start, end);
		var inserted = replacement == null ? "" : replacement;
		if (start == end && inserted.isEmpty())
			return false;
		if (inserted == sliceCodepoints(start, end))
			return false;
		var first = segmentAt(start);
		var last = segmentAt(end);
		var localStart = start - codepointStarts[first];
		var localEnd = end - codepointStarts[last];
		var changed = segments[first].sliceCodepoints(0,
			localStart) + inserted + segments[last].sliceCodepoints(localEnd, segments[last].codepointCount);
		var replacementSegments = split(changed);
		// A trailing empty segment belongs only at the document end. The next
		// retained segment already owns the paragraph after this newline.
		if (last + 1 < segments.length && replacementSegments.length > 0
			&& replacementSegments[replacementSegments.length - 1].codepointCount == 0)
			replacementSegments.pop();
		var result:Array<TextOffsetMap> = [];
		for (index in 0...first)
			result.push(segments[index]);
		for (segment in replacementSegments)
			result.push(segment);
		for (index in last + 1...segments.length)
			result.push(segments[index]);
		var previousCount = codepointCount;
		segments = result;
		cachedText = null;
		revision++;
		reindex();
		lastEdit = new TextDocumentEdit(revision, start, end, start + inserted.codePointCount(),
			previousCount);
		return true;
	}

	/** The replacement that turned revision `previous` into the current one, or null when that took more than one
		replacement (or none). Lets a view of the document update only what the edit touched. */
	public function editSince(previous:Int):Null<TextDocumentEdit> {
		var edit = lastEdit;
		return edit != null && edit.revision == revision && previous == revision - 1 ? edit : null;
	}

	/** The text from code point `start` to `end`. Throws when the range is outside the text. */
	public function sliceCodepoints(start:Int, end:Int):String {
		checkRange(start, end);
		if (start == end)
			return "";
		var buffer = new StringBuilder();
		var first = segmentAt(start);
		var last = segmentAt(end);
		for (index in first...last + 1) {
			var localStart = index == first ? start - codepointStarts[index] : 0;
			var localEnd = index == last ? end - codepointStarts[index] : segments[index].codepointCount;
			if (localEnd > localStart)
				buffer.append(segments[index].sliceCodepoints(localStart, localEnd));
		}
		return buffer.toString();
	}

	/** How many paragraphs it has: one more than its line breaks. */
	public function paragraphCount():Int
		return paragraphStarts[paragraphStarts.length - 1] + segments[segments.length - 1].paragraphCount();

	/** The paragraph that code point `position` is in. */
	public function paragraphIndexAtOffset(position:Int):Int {
		checkPosition(position);
		var index = segmentAt(position);
		return paragraphStarts[index] + segments[index].paragraphIndexAtOffset(position - codepointStarts[index]);
	}

	/** The code points of paragraph `number`, without its line break. Throws when there is no such paragraph. */
	public function paragraphRangeAtIndex(number:Int):TextRange {
		if (number < 0 || number >= paragraphCount())
			throw new Exception("Paragraph index is outside the document");
		var first = segmentAtPrefix(paragraphStarts, number);
		while (first > 0 && paragraphStarts[first - 1] + segments[first - 1].paragraphCount() - 1 >= number)
			first--;
		var firstRange = segments[first].paragraphRangeAtIndex(number - paragraphStarts[first]);
		var start = codepointStarts[first] + firstRange.start;
		var end = codepointStarts[first] + firstRange.end;
		for (index in (first + 1)...segments.length) {
			if (paragraphStarts[index] > number)
				break;
			var localParagraph = number - paragraphStarts[index];
			if (localParagraph < segments[index].paragraphCount()) {
				var range = segments[index].paragraphRangeAtIndex(localParagraph);
				end = codepointStarts[index] + range.end;
			}
		}
		return new TextRange(start, end);
	}

	function segmentAt(position:Int):Int
		return segmentAtPrefix(codepointStarts, position);

	static function segmentAtPrefix(starts:Array<Int>, position:Int):Int {
		var low = 0;
		var high = starts.length - 1;
		while (low <= high) {
			var middle = (low + high) >> 1;
			if (starts[middle] <= position)
				low = middle + 1;
			else
				high = middle - 1;
		}
		return high;
	}

	function reindex():Void {
		var codepoints = 0;
		var paragraphs = 0;
		codepointStarts = [];
		paragraphStarts = [];
		for (segment in segments) {
			codepointStarts.push(codepoints);
			paragraphStarts.push(paragraphs);
			codepoints += segment.codepointCount;
			paragraphs += segment.paragraphCount() - 1;
		}
		codepointCount = codepoints;
	}

	static function split(value:String):Array<TextOffsetMap> {
		var bytes = Bytes.ofString(value);
		var result:Array<TextOffsetMap> = [];
		var start = 0;
		while (bytes.length - start > targetBytes) {
			var boundary = start + targetBytes;
			var searchEnd = bytes.length.min(boundary + targetBytes);
			var end = -1;
			for (index in boundary...searchEnd)
				if (bytes.get(index) == 10) {
					end = index + 1;
					break;
				}
			if (end < 0) {
				end = boundary;
				while (end > start && (bytes.get(end) & 0xc0) == 0x80)
					end--;
			}
			if (end <= start)
				throw new Exception("Document segment boundary did not advance");
			result.push(new TextOffsetMap(bytes.sub(start, end - start).toString()));
			start = end;
		}
		if (start < bytes.length || result.length == 0)
			result.push(new TextOffsetMap(bytes.sub(start, bytes.length - start).toString()));
		else
			result.push(new TextOffsetMap(""));
		return result;
	}

	function checkPosition(position:Int):Void {
		if (position < 0 || position > codepointCount)
			throw new Exception("Code-point offset is outside the document");
	}

	function checkRange(start:Int, end:Int):Void {
		if (start < 0 || end < start || end > codepointCount)
			throw new Exception("Code-point range is outside the document");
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
