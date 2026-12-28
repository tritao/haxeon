import haxeon.ui.Color;
import haxeon.ui.hxon.HxonCodeColors;
import haxeon.ui.hxon.HxonCodeState;
import haxeon.ui.widgets.text.TextEditorState.TextSelection;
import std.document.ImportResolver;
import std.schema.HxonCodeIndex;
import std.schema.HxonSourceLinks;
import std.schema.Schema;
import std.test.Expect;

final CODE_SCHEMA =
	'schema "House" {
  block "House" { labels = 1 children = ["wall", "finish"] }
  block "finish" { labels = 1 }
  block "wall" {
    labels = 1
    field "face" { type = "String" values = ["north", "south"] }
    field "finish" { type = "reference:finish" required = false }
  }
}';

final CODE_SOURCE = 'import "library.hxon"
// Café
House "One" #1 {
  wall "A" #w1 { face = "north" finish = #f1 }
}';

final CODE_LIBRARY = '// Finishes

finish "Oak" #f1 { }';

final CODE_FILES:ImportResolver = path -> path.endsWith("library.hxon") ? Ok(CODE_LIBRARY) : Err("no such file");

function codeState():HxonCodeState
	return new HxonCodeState(Schema.parse(CODE_SCHEMA).unwrap(), CODE_FILES, "plans/house.hxon");

/** The codepoint offset of the first `text` in the sample source. */
function codeOffset(text:String, source:String = CODE_SOURCE):Int
	return (source.splitOnce(text) ?? throw new Exception('Missing "$text"')).before.codePointCount();

function selected(source:String, range:Null<TextSelection>):String
	return range == null ? "" : HxonCodeIndex.slice(source, range.anchor, range.focus);

@:test function linesAndOffsetsAgree():Void {
	final source = "é1\r\ntwo\n";
	Expect.equal(selected(source, HxonCodeState.lineSelection(source, 1)), "é1");
	Expect.equal(selected(source, HxonCodeState.lineSelection(source, 2)), "two");
	Expect.that(HxonCodeState.lineSelection(source, 4) == null && HxonCodeState.lineSelection(source, 0) == null);
	Expect.equal(HxonCodeState.offsetAtLine(source, 2), 4);
	Expect.equal(HxonCodeState.offsetAtLine(source, 0), 0);
	Expect.equal(HxonCodeState.offsetAtLine(source, 9), source.codePointCount());
	for (line in 1...4)
		Expect.equal(HxonCodeState.lineAtOffset(source, HxonCodeState.offsetAtLine(source, line)), line);
}

@:test function focusesABlockWhereItIsNow():Void {
	final state = codeState();
	final edited = CODE_SOURCE.replace("// Café", "// Café\n// more\n");
	Expect.that(state.focusLineInSource(edited, 4, "w1"));
	Expect.that(state.focusLine == 6 && state.focusColumn == 3 && state.focusedBlockId == "w1");
	Expect.that(selected(edited, state.focusRange).startsWith("  wall \"A\""));
	final reveal = state.focusReveal;
	Expect.that(state.focusLineInSource(edited, 1), "a line needs no block");
	Expect.that(state.focusLine == 1 && state.focusReveal != reveal, "the view would not scroll");
	Expect.that(!state.focusLineInSource(edited, 99) && state.focusLine == null);
	state.clearFocus();
	Expect.that(state.focusRange == null && state.focusedBlockId == null);
}

@:test function focusOnAnImportedBlockOnlySaysWhere():Void {
	final state = codeState();
	final place = HxonSourceLinks.sourceLocationInText(CODE_SOURCE, "f1", state.sourcePath, state.importResolver)
		?? throw new Exception("Missing #f1");
	Expect.that(state.focusLocation(CODE_SOURCE, place));
	Expect.that(state.focusImported && state.focusLine == 3 && state.focusRange == null);
	Expect.equal(state.focusNotice, "#f1 is defined in imported file library.hxon:3:1");
	state.focusLocation(CODE_SOURCE, place, "Over there");
	Expect.equal(state.focusNotice, "Over there");
}

@:test function insertsASuggestion():Void {
	final state = codeState();
	final source = CODE_SOURCE.replace("\"north\"", "\"so\"");
	final found = state.complete(source, codeOffset("so\"", source) + 2) ?? throw new Exception("No values");
	final next = state.insert(source, found, found.items[0]);
	Expect.equal(next, CODE_SOURCE.replace("\"north\"", "\"south\""));
	Expect.that(state.caret == state.inserted && state.caret == codeOffset(" finish = #f1", next));
	state.clearJump();
	Expect.that(state.inserted == null);
}

@:test function findsTheLineOfAProblem():Void {
	final state = codeState();
	final byte = HxonCodeIndex.toByteOffset(CODE_SOURCE, codeOffset("face"));
	Expect.that(selected(CODE_SOURCE,
		state.problemLine(CODE_SOURCE, 'Expected a value (byte $byte)')).contains("wall"));
	Expect.that(selected(CODE_SOURCE, state.problemLine(CODE_SOURCE, "#1 has no level")).startsWith("House"));
	Expect.that(state.problemLine(CODE_SOURCE, "#nope is missing") == null);
	Expect.that(state.problemLine(CODE_SOURCE, "It went wrong") == null);
	final reveal = state.problemReveal;
	state.jumpToProblem();
	Expect.that(state.showProblem && state.problemReveal != reveal);
}

@:test function hoversAndFindsDefinitionsAcrossFiles():Void {
	final state = codeState();
	final reference = codeOffset("#f1");
	final hint = state.hoverAt(CODE_SOURCE, reference) ?? throw new Exception("No hint");
	Expect.that(hint.title.startsWith("finish Oak  #f1") && hint.detail.contains("library.hxon"), '$hint');
	final definition = state.definitionAt(CODE_SOURCE, reference) ?? throw new Exception("No definition");
	Expect.that(definition.imported && definition.blockId == "f1" && definition.line == 3);
	state.configure(sourcePath: "plans/house.hxon");
	Expect.that(state.definitionAt(CODE_SOURCE, reference) == null, "it still reads the files of before");
}

@:test function keepsTheIndexOfATextAndItsSchema():Void {
	final state = codeState();
	final index = state.index(CODE_SOURCE);
	Expect.that(state.index(CODE_SOURCE) == index);
	Expect.that(state.index(CODE_SOURCE + " ") != index);
	final again = state.index(CODE_SOURCE);
	state.configure(schema: Schema.parse(CODE_SCHEMA).unwrap());
	Expect.that(state.index(CODE_SOURCE) != again, "another schema recognizes other references");
}

@:test function revealsASelectionOnce():Void {
	final state = codeState();
	Expect.that(state.reveal("a", 10) == 10);
	Expect.that(state.reveal("a", 25) == 10, "an edit scrolled the text");
	Expect.that(state.reveal("b", 25) == 25 && state.reveal("", null) == null);
}

@:test function colorsTheTokensOfARange():Void {
	final index = new HxonCodeIndex(CODE_SOURCE);
	final foreground = Color.rgba(0.0, 0.0, 0.0, 1.0);
	final muted = Color.rgba(0.5, 0.5, 0.5, 1.0);
	final accent = Color.rgba(0.0, 0.0, 1.0, 1.0);
	final start = codeOffset("fé");
	final end = codeOffset("\"One\"") + 2;
	final runs = HxonCodeColors.runs(index, start, end, foreground, muted, accent);
	Expect.equal([for (run in runs) HxonCodeIndex.slice(CODE_SOURCE, run.start, run.end)].join("|"), "fé|House|\"O");
	final symbols = HxonCodeColors.runs(index, codeOffset("{"), codeOffset("{") + 1, foreground, muted, accent);
	Expect.equal(symbols.length, 0);
}
