import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.SemanticTokenEncoder;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;

/** One code point of a text under test, with its lengths, which the expected positions are added up from. */
typedef Piece = {
	text:String,
	bytes:Int,
	units:Int
}

/**
 * `SourceFile`'s position conversions, its errors, `LspDocument`'s incremental edits and the runtime's decoding of bytes, over
 * ASCII, CRLF, multibyte and surrogate-pair text: ASCII text takes a shortcut in each, which must answer as the decoder does.
 */
class SourceUtf8PositionsMain {
	static final ALPHABET:Array<Piece> = [
		{text: "a", bytes: 1, units: 1},
		{text: "\r", bytes: 1, units: 1},
		{text: "\n", bytes: 1, units: 1},
		{text: "é", bytes: 2, units: 1},
		{text: "€", bytes: 3, units: 1},
		{text: "😀", bytes: 4, units: 2}
	];

	static function main():Void {
		var texts = shortTexts(3);
		for (pieces in texts) {
			checkPositions(pieces);
			checkEdits(pieces);
		}
		checkLongText();
		checkReleasedText();
		checkDecodedBytes();
		checkClampedAndSemanticTokens();
		println("PASS: UTF-8 and ASCII source positions, incremental edits and byte decoding");
	}

	static function shortTexts(length:Int):Array<Array<Piece>> {
		var texts:Array<Array<Piece>> = [[]], from = 0;
		for (_ in 0...length) {
			var end = texts.length;
			for (index in from...end)
				for (piece in ALPHABET)
					texts.push(texts[index].concat([piece]));
			from = end;
		}
		return texts;
	}

	static function join(pieces:Array<Piece>):String
		return [for (piece in pieces) piece.text].join("");

	static function byteCount(pieces:Array<Piece>):Int {
		var count = 0;
		for (piece in pieces)
			count += piece.bytes;
		return count;
	}

	/** The pieces of each line, without its `\n`. */
	static function linesOf(pieces:Array<Piece>):Array<Array<Piece>> {
		var lines:Array<Array<Piece>> = [[]];
		for (piece in pieces)
			if (piece.text == "\n")
				lines.push([]);
			else
				lines[lines.length - 1].push(piece);
		return lines;
	}

	static function expect(actual:String, expected:String, what:String, pieces:Array<Piece>):Void {
		if (actual != expected)
			throw '$what of ${[for (piece in pieces) piece.bytes]} "${join(pieces)}": got $actual, expected $expected';
	}

	static function answer(run:() -> String):String {
		try
			return run()
		catch (error:InternalError)
			return "error: " + error.message;
	}

	static function checkPositions(pieces:Array<Piece>):Void {
		var text = join(pieces),
			source = new SourceFile("Test.hx", text),
			size = byteCount(pieces),
			units = 0;
		for (piece in pieces)
			units += piece.units;
		if (source.isAscii != (size == pieces.length))
			throw 'isAscii is wrong for "$text"';

		for (offset in -1...units + 3) {
			var expected = "error: String offset is outside the source", byte = 0, unit = 0;
			if (offset == 0)
				expected = "0";
			for (piece in pieces) {
				byte += piece.bytes;
				unit += piece.units;
				if (unit == offset)
					expected = '$byte';
				else if (unit - 1 == offset && piece.units == 2)
					expected = "error: String offset splits a surrogate pair";
			}
			expect(answer(() -> '${source.byteOffsetForStringOffset(offset)}'), expected,
				'byteOffsetForStringOffset($offset)',
				pieces);
		}

		var starts = [0], at = 0;
		for (piece in pieces) {
			at += piece.bytes;
			if (piece.text == "\n")
				starts.push(at);
		}
		expect(source.copyLineStarts().join(","), starts.join(","), "copyLineStarts()", pieces);

		for (offset in -1...size + 2) {
			var expected = "error: Byte offset is outside the source", byte = 0, unit = 0;
			var position = 'error: Source offset $offset is outside "Test.hx"', line = 0, character = 0;
			if (offset == 0) {
				expected = "0";
				position = "0:0";
			}
			for (piece in pieces) {
				var next = byte + piece.bytes;
				if (offset > byte && offset < next) {
					expected = "error: Byte offset splits a UTF-8 sequence";
					position = "error: Compiler position splits a UTF-8 sequence";
				}
				byte = next;
				unit += piece.units;
				if (piece.text == "\n") {
					line++;
					character = 0;
				} else
					character += piece.units;
				if (byte == offset) {
					expected = '$unit';
					position = '$line:$character';
				}
			}
			expect(answer(() -> '${source.stringOffsetForByteOffset(offset)}'), expected,
				'stringOffsetForByteOffset($offset)',
				pieces);
			expect(answer(() -> {
				var found = source.lspPosition(offset);
				return '${found.line}:${found.character}';
			}), position, 'lspPosition($offset)', pieces);
		}

		var lines = linesOf(pieces);
		for (line in -1...lines.length + 1)
			for (character in -1...units + 3) {
				var expected = "error: LSP position is outside the source";
				if (line >= 0 && line < lines.length && character >= 0) {
					var content = lines[line], start = starts[line];
					if (content.length > 0 && content[content.length - 1].text == "\r")
						content = content.slice(0, content.length - 1);
					var byte = start, unit = 0;
					if (character == 0)
						expected = '$byte';
					for (piece in content) {
						byte += piece.bytes;
						unit += piece.units;
						if (unit == character)
							expected = '$byte';
						else if (unit - 1 == character && piece.units == 2)
							expected = "error: LSP position splits a UTF-16 surrogate pair";
					}
				}
				expect(answer(() -> '${source.byteOffsetAt(line, character)}'), expected,
					'byteOffsetAt($line, $character)',
					pieces);
			}
	}

	/** The LSP position before piece `index`. */
	static function positionOf(pieces:Array<Piece>, index:Int):{line:Int, character:Int} {
		var line = 0, character = 0;
		for (at in 0...index)
			if (pieces[at].text == "\n") {
				line++;
				character = 0;
			} else
				character += pieces[at].units;
		return {line: line, character: character};
	}

	static function positionJson(position:{line:Int, character:Int}):JsonValue
		return JsonValue.Object(JsonObject.of([
			new JsonField("line", JsonValue.Integer(position.line)),
			new JsonField("character", JsonValue.Integer(position.character))
		]));

	static function rangeChange(startLine:Int, startCharacter:Int, endLine:Int, endCharacter:Int, text:String,
			?rangeLength:Int):JsonValue {
		var range = JsonValue.Object(JsonObject.of([
			new JsonField("start", positionJson({line: startLine, character: startCharacter})),
			new JsonField("end", positionJson({line: endLine, character: endCharacter}))
		]));
		var fields:Array<JsonField> = [new JsonField("range", range)];
		if (rangeLength != null)
			fields.push(new JsonField("rangeLength", JsonValue.Integer(rangeLength)));
		fields.push(new JsonField("text", JsonValue.Text(text)));
		return JsonValue.Object(JsonObject.of(fields));
	}

	static function fullChange(text:String):JsonValue
		return JsonValue.Object(JsonObject.of([new JsonField("text", JsonValue.Text(text))]));

	/** The change that replaces pieces `from` to `to` with `inserted`. */
	static function change(pieces:Array<Piece>, from:Int, to:Int, inserted:Array<Piece>):JsonValue {
		var units = 0;
		for (index in from...to)
			units += pieces[index].units;
		var start = positionOf(pieces, from), end = positionOf(pieces, to);
		return rangeChange(start.line, start.character, end.line, end.character, join(inserted), units);
	}

	/** `document` with `changes`, as its next version. */
	static function edit(document:LspDocument, changes:Array<JsonValue>):LspDocument {
		var next = document.edited(document.version + 1, changes);
		if (next == null)
			throw "the edit was taken for an old version";
		return next;
	}

	/** Every replacement of a range of `pieces`, followed in the same batch by an insertion at the end and a removal of all. */
	static function checkEdits(pieces:Array<Piece>):Void {
		var document = new LspDocument("file:///Test.hx", "/Test.hx", 1, join(pieces)),
			inserted:Array<Array<Piece>> = [[], [ALPHABET[0], ALPHABET[2]], [ALPHABET[5]]];
		// A position after the `\r` that ends a line, before its `\n` or at the end of the text, is past the line's end.
		function addressable(index:Int):Bool
			return index == 0 || pieces[index - 1].text != "\r" || index < pieces.length && pieces[index].text != "\n";
		for (from in 0...pieces.length + 1)
			for (to in from...pieces.length + 1) {
				if (!addressable(from) || !addressable(to))
					continue;
				for (replacement in inserted) {
					var changed = pieces.slice(0, from).concat(replacement).concat(pieces.slice(to));
					var first = change(pieces, from, to, replacement);
					var result = edit(document, [first]);
					expect(result.source, join(changed), 'edit $from..$to', pieces);
					// A `\r` at the end is not addressable: the insertion goes before it.
					var end = changed.length;
					if (end > 0 && changed[end - 1].text == "\r")
						end--;
					var appended = changed.slice(0, end).concat([ALPHABET[3], ALPHABET[2]]).concat(changed.slice(end));
					var second = change(changed, end, end, [ALPHABET[3], ALPHABET[2]]);
					expect(edit(document, [first, second]).source, join(appended), 'batch $from..$to', pieces);
					var last = appended.length;
					if (last > 0 && appended[last - 1].text == "\r")
						last--;
					var removal = change(appended, 0, last, []);
					expect(edit(document, [first, second, removal]).source, join(appended.slice(last)),
						'batch removal $from..$to',
						pieces);
					expect(edit(document, [fullChange(join(pieces)), first]).source, join(changed),
						'replaced $from..$to',
						pieces);
				}
			}
	}

	/** Past 64 KiB, where `SourceFile` keeps one line start a word. */
	static function checkLongText():Void {
		var line = "0123456789abcdef\r\n",
			text = [for (_ in 0...5000) line].join(""),
			source = new SourceFile("Long.hx", text);
		var starts = source.copyLineStarts(), width = line.byteLength(), last = 4999 * width;
		if (!source.isAscii || starts.length != 5001 || starts[4999] != last || starts[5000] != text.byteLength())
			throw "long source line starts are wrong";
		if (source.byteOffsetAt(4999, 16) != last + 16 || source.lspPosition(last + 3).line != 4999)
			throw "long source positions are wrong";
		var edited = edit(new LspDocument("file:///Long.hx", "/Long.hx", 1, text, source),
			[rangeChange(4999, 0, 4999, 16, "é")]);
		if (edited.source != source.slice(0, last) + "é\r\n" || edited.snapshot.isAscii)
			throw "long source edit is wrong";
	}

	static function checkReleasedText():Void {
		var source = new SourceFile("Released.hx", "ab\ncd"),
			view = source.generatedView("test"),
			document = new LspDocument("file:///Released.hx", "/Released.hx", 1, "ab\ncd", source);
		source.releaseText(true);
		if (!source.isAscii || !view.isAscii || source.copyLineStarts().join(",") != "0,3")
			throw "released source lost its line starts or ASCII flag";
		expect(answer(() -> '${source.byteOffsetForStringOffset(1)}'), "error: String offset is outside the source",
			"released byteOffsetForStringOffset", []);
		expect(answer(() -> '${source.stringOffsetForByteOffset(1)}'), "error: Byte offset is outside the source",
			"released stringOffsetForByteOffset", []);
		expect('${source.byteOffsetForStringOffset(0)} ${source.lspPosition(4).character}', "0 1", "released positions",
			[]);
		var edited = edit(document, [rangeChange(1, 0, 1, 1, "C")]);
		expect(edited.source, "ab\nCd", "edit of a released snapshot", []);
	}

	/** `Bytes.toString` keeps the well-formed start of its bytes, wherever in an 8-byte word the first other byte is. */
	static function checkDecodedBytes():Void {
		for (length in [1, 7, 8, 9, 15, 16, 17, 23, 128, 129, 137])
			for (bad in 0...length) {
				var bytes = std.bytes.Bytes.alloc(length);
				for (index in 0...length)
					bytes.set(index, "a".code);
				bytes.set(bad, 0x80);
				if (bytes.toString().byteLength() != bad)
					throw 'a continuation byte at $bad of $length did not end the text';
				if (bad + 1 < length) {
					bytes.set(bad, 0xC3);
					bytes.set(bad + 1, 0xA9);
					var text = bytes.toString();
					if (text.byteLength() != length || new SourceFile("Bytes.hx", text).isAscii)
						throw 'a two-byte sequence at $bad of $length was not kept';
				}
			}
	}

	static function checkClampedAndSemanticTokens():Void {
		var ascii = new SourceFile("Ascii.hx", "class A {\r\n  var x = 1;\n}");
		if (ascii.clampedByteOffsetAt(0, 0) != 0 || ascii.clampedByteOffsetAt(0, 5) != 5
			|| ascii.clampedByteOffsetAt(0, 99) != 9 || ascii.clampedByteOffsetAt(1, 2) != 13
			|| ascii.clampedByteOffsetAt(99, 0) != ascii.byteLength || ascii.clampedByteOffsetAt(-1, 5) != 0)
			throw "ASCII clampedByteOffsetAt mismatch";
		var encoder = new SemanticTokenEncoder(ascii);
		encoder.add(0, 5, "keyword", []);
		encoder.add(6, 7, "class", ["declaration"]);
		encoder.add(17, 18, "variable", ["readonly"]);
		// Expected relative LSP triples: (0,0,5,15,0), (0,6,1,2,1), (1,6,1,8,4)
		if (encoder.data.join(",") != "0,0,5,15,0,0,6,1,2,1,1,6,1,8,4")
			throw 'SemanticTokenEncoder ASCII output mismatch: ${encoder.data.join(",")}';
		var utf8 = new SourceFile("Utf8.hx", "var é = 1;\nvar 😀 = 2;");
		if (utf8.clampedByteOffsetAt(0, 5) != 6 || utf8.clampedByteOffsetAt(1, 5) != 16)
			throw "UTF-8 clampedByteOffsetAt mismatch";
		var uEncoder = new SemanticTokenEncoder(utf8);
		uEncoder.add(4, 6, "variable", ["declaration"]);
		uEncoder.add(16, 20, "variable", ["declaration"]);
		if (uEncoder.data.join(",") != "0,4,1,8,1,1,4,2,8,1")
			throw 'SemanticTokenEncoder UTF-8 output mismatch: ${uEncoder.data.join(",")}';
	}
}
