import haxeon.editor.TextChunk;
import haxeon.editor.TextDocument;
import haxeon.editor.TextOffsetMap;
import haxeon.editor.TextSummary;
import std.bytes.Bytes;
import std.text.StringBuilder;

class DocCheck {
	static var seed:Int = 314159;

	static function check(ok:Bool, label:String):Void
		if (!ok)
			throw Exception(label);

	static function random(limit:Int):Int {
		seed = (seed * 1103515245 + 12345) & 0x7fffffff;
		return (seed >> 8) % limit;
	}

	static function utf16LengthOf(value:String):Int {
		var units = 0;
		for (cp in value.codePoints())
			units += cp >= 0x10000 ? 2 : 1;
		return units;
	}

	static function utf16UnitsOf(value:String):Array<Int> {
		var units:Array<Int> = [];
		for (cp in value.codePoints()) {
			if (cp < 0x10000) {
				units.push(cp);
			} else {
				var v = cp - 0x10000;
				units.push(0xd800 + (v >> 10));
				units.push(0xdc00 + (v & 0x3ff));
			}
		}
		return units;
	}

	static function validate(doc:TextDocument, expected:String, step:Int):Void {
		var map = new TextOffsetMap(expected);
		var expectedBytes = Bytes.ofString(expected).length;
		var expectedUtf16 = utf16LengthOf(expected);
		check(doc.validate() == null, "rope invariants at " + step + ": " + doc.validate());
		check(doc.text == expected, "text at " + step);
		check(doc.codepointCount == map.codepointCount, "code points at " + step);
		check(doc.utf8ByteLength == expectedBytes, "utf8 bytes at " + step);
		check(doc.utf16Length == expectedUtf16, "utf16 units at " + step);
		check(doc.paragraphCount() == map.paragraphCount(), "paragraph count at " + step);
		var expectedLongest = 0;
		for (i in 0...doc.paragraphCount()) {
			var a = doc.paragraphRangeAtIndex(i);
			var b = map.paragraphRangeAtIndex(i);
			check(a.start == b.start && a.end == b.end, "paragraph " + i + " at " + step);
			var len = b.end - b.start;
			if (len > expectedLongest)
				expectedLongest = len;
		}
		check(doc.longestLine() == expectedLongest, "longest line at " + step);
		var position = 0;
		while (position <= doc.codepointCount) {
			var prefix = map.sliceCodepoints(0, position);
			check(doc.sliceCodepoints(0, position) == prefix, "prefix at " + step + ":" + position);
			check(doc.paragraphIndexAtOffset(position) == map.paragraphIndexAtOffset(position),
				"paragraph lookup at " + step + ":" + position);
			var bytePos = Bytes.ofString(prefix).length;
			var utf16Pos = utf16LengthOf(prefix);
			check(doc.utf8OffsetForCodepoint(position) == bytePos, "utf8 offset at " + step + ":" + position);
			check(doc.codepointOffsetForUtf8(bytePos) == position, "cp from utf8 at " + step + ":" + position);
			check(doc.utf16OffsetForCodepoint(position) == utf16Pos, "utf16 offset at " + step + ":" + position);
			check(doc.codepointOffsetForUtf16(utf16Pos) == position, "cp from utf16 at " + step + ":" + position);
			var lc = doc.lineColumnAtOffset(position);
			check(doc.offsetAtLineColumn(lc.line, lc.column) == position,
				"line/column roundtrip at " + step + ":" + position);
			position += 137;
		}
		check(doc.sliceCodepoints(0, doc.codepointCount) == expected, "full slice at " + step);
	}

	static function textChunkChecks():Void {
		// ASCII fast path
		var ascii = TextChunk.ofString("hello\nworld\r\nend");
		check(ascii.ascii, "ASCII chunk sets ascii flag");
		check(ascii.summary.bytes == 16 && ascii.summary.codepoints == 16 && ascii.summary.utf16 == 16,
			"ASCII summary lengths");
		check(ascii.summary.newlines == 2 && ascii.summary.firstLine == 5 && ascii.summary.lastLine == 3
			&& ascii.summary.longestLine == 6, "ASCII summary line counts");
		check(ascii.toString() == "hello\nworld\r\nend", "ASCII toString");
		check(ascii.byteOffsetOfCodepoint(7) == 7 && ascii.codepointOfByte(7) == 7, "ASCII byte conversions");
		check(ascii.utf16OffsetOfCodepoint(7) == 7 && ascii.codepointOfUtf16(7) == 7, "ASCII utf16 conversions");
		check(ascii.utf16UnitAt(0) == 104 && ascii.utf16UnitAt(5) == 10, "ASCII utf16UnitAt");

		// Multi-byte UTF-8, combining marks, CJK, Hebrew, emoji surrogate pairs, sparse checkpoints (> 96 cps)
		var sb = new StringBuilder();
		for (_ in 0...40)
			sb.append('aé漢🙂\n');
		var sample = sb.toString();
		var chunk = TextChunk.ofString(sample);
		check(!chunk.ascii, "non-ASCII chunk clears ascii flag");
		check(chunk.summary.codepoints == 200 && chunk.summary.newlines == 40, "non-ASCII summary counts");
		check(chunk.summary.utf16 == 240, "emoji surrogate pairs add extra utf16 units");
		check(chunk.toString() == sample, "non-ASCII toString");
		var expectedUnits = utf16UnitsOf(sample);
		for (u in 0...expectedUnits.length)
			check(chunk.utf16UnitAt(u) == expectedUnits[u], "chunk utf16UnitAt " + u);
		// Mid-codepoint byte and mid-surrogate UTF-16 must throw
		var threwByte = false;
		try chunk.codepointOfByte(2) catch (_:Exception) threwByte = true;
		check(threwByte, "mid-codepoint UTF-8 offset throws");
		var threwSurrogate = false;
		try chunk.codepointOfUtf16(4) catch (_:Exception) threwSurrogate = true;
		check(threwSurrogate, "mid-surrogate UTF-16 offset throws");

		// Associativity of TextSummary.combine
		var a = TextChunk.ofString("abc\ndef").summary;
		var b = TextChunk.ofString("ghi").summary;
		var c = TextChunk.ofString("j\nklmnop").summary;
		check(a.add(b).add(c) == a.add(b.add(c)), "TextSummary.add is associative");
		check(TextSummary.zero.add(a) == a && a.add(TextSummary.zero) == a, "TextSummary.zero is identity");
	}

	static function snapshotChecks():Void {
		var initial = new StringBuilder();
		for (i in 0...300)
			initial.append('line $i Café 🙂 漢字\n');
		var doc = new TextDocument(initial.toString());
		var history:Array<{snap:TextSnapshot, text:String, rev:Int}> = [];
		var expected = initial.toString();
		history.push({snap: doc.snapshot(), text: expected, rev: doc.revision});

		for (step in 1...120) {
			var map = new TextOffsetMap(expected);
			var start = random(doc.codepointCount + 1);
			var end = doc.codepointCount.min(start + random(40));
			var inserted = switch (step % 5) {
				case 0: "\nnew paragraph 🙂\n";
				case 1: "é\u0301";
				case 2: "";
				case 3: "🧑‍💻漢字 שלום ";
				case _: "plain ascii text ";
			};
			expected = map.replaceCodepoints(start, end, inserted);
			doc.replace(start, end, inserted);
			if (step == 1 || step == 5 || step == 25 || step == 60 || step == 119)
				history.push({snap: doc.snapshot(), text: expected, rev: doc.revision});
		}

		// Every earlier snapshot must remain bit-for-bit unchanged after all later edits.
		for (entry in history) {
			var snap = entry.snap;
			check(snap.validate() == null, "snapshot rope valid at rev " + entry.rev);
			check(snap.revision == entry.rev, "snapshot revision " + entry.rev);
			check(snap.text == entry.text, "snapshot text immutable at rev " + entry.rev);
			var oracle = new TextOffsetMap(entry.text);
			check(snap.codepointCount == oracle.codepointCount, "snapshot cp count at rev " + entry.rev);
			check(snap.paragraphCount() == oracle.paragraphCount(), "snapshot paragraph count at rev " + entry.rev);
			var mid = (snap.codepointCount / 2).toInt();
			check(snap.sliceCodepoints(0, mid) == oracle.sliceCodepoints(0, mid),
				"snapshot slice at rev " + entry.rev);
			var lc = snap.lineColumnAtOffset(mid);
			check(snap.offsetAtLineColumn(lc.line, lc.column) == mid, "snapshot line/col at rev " + entry.rev);
		}
		println("PASS TextDocument O(1) persistent snapshots");
	}

	static function asciiGraphemes():Void {
		// HashLink text strings exclude NUL; exercise every representable ASCII pair.
		for (previous in 1...128) {
			for (current in 1...128) {
				var map = new TextOffsetMap(String.fromCharCode(previous) + String.fromCharCode(current));
				check(map.isGraphemeBoundary(1) == (previous != 13 || current != 10),
					"ASCII grapheme pair " + previous + ":" + current);
			}
		}
		var map = new TextOffsetMap("a\u0301b");
		check(!map.isGraphemeBoundary(1) && map.isGraphemeBoundary(2), "ASCII next to combining mark");
		map = new TextOffsetMap("a\rX");
		map.replaceCodepointsIncremental(2, 3, "\n");
		check(!map.isGraphemeBoundary(2), "edited CR/LF grapheme");
	}

	static function viewportLook():Void {
		for (preset in 0...haxeon.editor.ViewportLook.PresetNames.length) {
			var look = haxeon.editor.ViewportLook.preset(preset);
			check(look.lights.length == 3, "key, fill and rim lights");
			for (light in look.lights) {
				var d = light.direction, length = (d[0] * d[0] + d[1] * d[1] + d[2] * d[2]).sqrt();
				check((length - 1).abs() < 0.000001, "viewport light directions are unit vectors");
				check(light.color.length == 3 && light.intensity >= 0 && light.radius >= 0,
					"lights have an RGB tint, an intensity and a panel size");
			}
			check(look.sky.length == 3 && look.ground.length == 3, "ambient colors are RGB");
			check(look.reflection >= 0 && look.reflection <= 1 && look.roughnessFloor >= 0 && look.roughnessFloor <= 1
				&& look.exposure >= 0, "display parameters are in range");
		}
		var onLight = haxeon.editor.ViewportLook.edgeColor([0.62, 0.64, 0.67]),
			onDark = haxeon.editor.ViewportLook.edgeColor([
				0.18,
				0.19,
				0.20
			]);
		check(onLight[0] < 0.1 && onDark[0] > 0.5, "edges contrast with their surface");
		var rejected = false;
		try haxeon.editor.ViewportLook.preset(haxeon.editor.ViewportLook.PresetNames.length) catch (_:Exception)
			rejected = true;
		check(rejected, "unknown viewport lighting preset is rejected");
		rejected = false;
		try new haxeon.editor.ViewportLook.ViewportLight([0, 0, 0], 1, [1, 1, 1],
			0) catch (_:Exception) rejected = true;
		check(rejected, "a light needs a direction");
	}

	static function editRecords():Void {
		var doc = new TextDocument("one\ntwo 🙂\nthree");
		check(doc.editSince(-1) == null && doc.editSince(0) == null, "a new document has no edit");
		check(doc.lastChange() == null, "a new document has no lastChange");
		var none = doc.changeSince(0);
		check(none != null && none.empty && none.length == 15, "changeSince current revision is empty");
		doc.replace(4, 7, "2🧑‍💻");
		var edit = doc.editSince(0);
		check(edit != null && edit.revision == 1 && edit.start == 4 && edit.oldEnd == 7 && edit.newEnd == 8
			&& edit.previousCodepointCount == 15, "an edit records its range and the length before it");
		var last = doc.lastChange();
		check(last != null && last.length == 15 && last.newLength == 16, "lastChange records lengths");
		check(doc.editSince(1) == null, "no edit since the current revision");
		doc.replace(0, 0, "");
		check(doc.revision == 1 && doc.editSince(0) != null, "a no-op replacement keeps the last edit");
		doc.replace(0, 0, "x");
		check(doc.editSince(0) == null && doc.editSince(1) != null, "two edits since a revision are not one");
		var composed = doc.changeSince(0);
		check(composed != null && composed.length == 15 && composed.newLength == 17,
			"changeSince composes multiple edits");
		if (composed != null)
			check(composed.mapPosition(10, 1) == 12, "composed changeSince maps positions accurately");
	}

	static function lazyGraphemes():Void {
		var source = "🇵🇹🇧🇷 a\u0301 🧑‍💻 x\ny";
		for (computedFirst in [false, true]) {
			var map = new TextOffsetMap(source);
			if (computedFirst) map.graphemeCount();
			var text = source;
			for (edit in [
				{start: 2, end: 2, insert: "🇫🇷"},
				{start: 0, end: 1, insert: ""},
				{start: 5, end: 5, insert: "\u0301"},
				{start: 1, end: 3, insert: "🇩"},
				{start: 9, end: 10, insert: "‍"},
				{start: 0, end: 0, insert: "q"}
			]) {
				text = map.replaceCodepointsIncremental(edit.start, edit.end, edit.insert);
			}
			var fresh = new TextOffsetMap(text);
			check(map.graphemeCount() == fresh.graphemeCount(),
				"graphemes after edits " + (computedFirst ? "with" : "without") + " boundaries computed first: "
				+ map.graphemeCount() + ", fresh " + fresh.graphemeCount());
			for (index in 0...fresh.graphemeBoundaryCount()) {
				check(map.graphemeBoundaryAt(index) == fresh.graphemeBoundaryAt(index),
					"grapheme boundary " + index + " after edits differs from a fresh map");
			}
		}
	}

	static function main():Void {
		SumTreeCheck.run();
		ChangeCheck.run();
		textChunkChecks();
		snapshotChecks();
		lazyGraphemes();
		viewportLook();
		asciiGraphemes();
		editRecords();
		var content = new StringBuilder();
		for (i in 0...260) content.append(('$i').padStart(4, "0") + " Café e\u0301 🙂 🧑‍💻 漢字 שלום\n");
		var expected = content.toString();
		var doc = new TextDocument(expected);
		validate(doc, expected, 0);
		for (step in 1...81) {
			var map = new TextOffsetMap(expected);
			var start = (step * 7919) % (doc.codepointCount + 1);
			var end = doc.codepointCount.min(start + step % 5);
			var insert = switch (step % 5) {
				case 0: "\n";
				case 1: "🧑‍💻";
				case 2: "e\u0301";
				case 3: "";
				case _: "漢🙂";
			};
			var next = map.replaceCodepoints(start, end, insert);
			doc.replace(start, end, insert);
			expected = next;
			validate(doc, expected, step);
		}
		var longParagraph = new StringBuilder();
		for (_ in 0...1800) longParagraph.append("Cafe\u0301 🧑‍💻 漢字 שלום ");
		expected = longParagraph.toString();
		doc = new TextDocument(expected);
		validate(doc, expected, 100);
		for (step in 1...41) {
			var map = new TextOffsetMap(expected);
			var start = (step * 2053) % doc.codepointCount;
			var end = doc.codepointCount.min(start + step % 4);
			var insert = switch (step % 4) {
				case 0: "\n";
				case 1: "🧑‍💻";
				case 2: "e\u0301";
				case _: "漢🙂";
			};
			expected = map.replaceCodepoints(start, end, insert);
			doc.replace(start, end, insert);
			validate(doc, expected, 100 + step);
		}
		println("PASS Unicode document coordinates, 120 edits, and long-paragraph segment seams");
	}
}
