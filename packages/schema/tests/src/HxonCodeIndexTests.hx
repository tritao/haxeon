import std.schema.HxonCodeIndex;
import std.test.Expect;

function sampleIndex(?source:String):HxonCodeIndex
	return new HxonCodeIndex(source ?? HxonSampleHouse.SOURCE, HxonSampleHouse.schema());

/** The kind of the token at the first `text` after `from`. */
function kindAt(index:HxonCodeIndex, text:String, from:String = ""):Null<HxonCodeTokenKind>
	return index.tokenAt(HxonSampleHouse.offset(index.source, text, from))?.kind;

@:test function classifiesEveryKindOfToken():Void {
	final index = sampleIndex(HxonSampleHouse.SOURCE + "\n/* open");
	final expected:Array<{text:String, from:String, kind:HxonCodeTokenKind}> = [
		{text: "// Café", from: "", kind: Comment},
		{text: "/* open", from: "", kind: Comment},
		{text: "Building", from: "", kind: Declaration},
		{text: "defaults", from: "", kind: Declaration},
		{text: "\"House\"", from: "", kind: StringValue},
		{text: "#1", from: "", kind: Id},
		{text: "exterior", from: "", kind: Field},
		{text: "2.4", from: "", kind: NumberValue},
		{text: "m }", from: "2.4", kind: Unit},
		{text: "{", from: "", kind: Symbol},
		{text: "#e0", from: "exterior", kind: Reference},
		{text: "\"e0\"", from: "partition", kind: Reference},
		{text: "\"south\"", from: "face", kind: StringValue}
	];
	for (entry in expected) {
		final kind = kindAt(index, entry.text, entry.from);
		Expect.that(kind == entry.kind, '"${entry.text}" is $kind, not ${entry.kind}');
	}
	Expect.that(kindAt(sampleIndex("wall { on = true }"), "true") == Literal);
	final letSource = 'let base = ["a"]\nwall { let = 1 y = let on = "a" in base }';
	final letIndex = sampleIndex(letSource);
	Expect.that(kindAt(letIndex, "let") == Declaration);
	Expect.that(kindAt(letIndex, "let", "wall { ") == Field);
	Expect.that(kindAt(letIndex, "let", "y = ") == Symbol);
	Expect.that(kindAt(letIndex, "in", "on = ") == Symbol);
}

@:test function referencesNameTheirBlock():Void {
	final index = sampleIndex();
	Expect.equal(index.tokenAt(HxonSampleHouse.offset(index.source, "#e0", "exterior"))?.target ?? "", "e0");
	Expect.equal(index.tokenAt(HxonSampleHouse.offset(index.source, "\"e0\""))?.target ?? "", "e0");
	// Every token of a path refers to the block it starts from.
	for (part in ["space", ".id_a2", "id_a2", ".depth", "depth floorFinish"]) {
		final token = index.tokenAt(HxonSampleHouse.offset(index.source, part, "depth = "));
		Expect.that(token?.kind == Reference && token?.target == "a2", '"$part" does not refer to #a2');
	}
	// The ID in a header is the block's own.
	Expect.that(index.tokenAt(HxonSampleHouse.offset(index.source, "#a2", "level"))?.target == null);
}

@:test function quotedIdsAreReferencesOnlyInReferenceFields():Void {
	final lists = 'wall "A" #w1 { supports = ["w2", "w3"] face = "south" }';
	final index = sampleIndex(lists);
	Expect.equal(index.tokenAt(HxonSampleHouse.offset(lists, "\"w3\""))?.target ?? "", "w3");
	Expect.that(kindAt(index, "\"south\"") == StringValue);
	Expect.that(kindAt(new HxonCodeIndex(lists), "\"w3\"") == StringValue, "a schema is needed to tell a quoted ID");
}

@:test function findsTheBlockAnOffsetIsIn():Void {
	final index = sampleIndex();
	final source = index.source;
	Expect.that(index.blockAt(0) == null, "the comment above is in no block");
	Expect.equal(index.blockAt(HxonSampleHouse.offset(source, "use = \"hall\""))?.description() ?? "",
		"space Hall  #a1");
	Expect.equal(index.blockAt(HxonSampleHouse.offset(source, "height = 3m"))?.description() ?? "",
		"level Ground  #10");
	// Past the end of its last child an offset is in the parent again.
	Expect.equal(index.blockAt(HxonSampleHouse.offset(source, "wall \"South\"") - 1)?.header?.text ?? "", "Building");
	final hall = index.definition("a1");
	Expect.equal(hall?.parent?.id?.text ?? "", "#10");
	Expect.equal(hall?.label ?? "", "Hall");
	Expect.that(index.definition("nope") == null);
	Expect.that(index.definition("#a1") == null, "an ID is given without its #");
}

@:test function indexesTextThatDoesNotParse():Void {
	final open = 'Building "House" #1 {\n  wall "New" #n1 { face = "so';
	final index = sampleIndex(open);
	final wall = index.definition("n1") ?? throw new Exception("The open block is missing");
	Expect.equal(wall.end, open.codePointCount() + 1);
	Expect.that(index.blockAt(open.codePointCount()) == wall, "a caret at the end is in the open block");
	Expect.that(sampleIndex("} } {").blockAt(4) == null, "stray braces open no block");
	Expect.that(sampleIndex("").tokenAt(0) == null);
	// A record is a value, not a block.
	final record = sampleIndex("wall #w { size = { width = 2m } }");
	Expect.equal(record.blockAt(HxonSampleHouse.offset(record.source, "width"))?.header?.text ?? "", "wall");
}

@:test function returnsTheTokensOfARange():Void {
	final source = "a = 12 // é\nb = 3";
	final index = new HxonCodeIndex(source);
	Expect.equal([for (token in index.tokensIn(0, source.codePointCount())) token.text].join("|"),
		"a|=|12|// é|b|=|3");
	Expect.equal([for (token in index.tokensIn(5, 8)) token.text].join("|"), "12|// é");
	Expect.equal(index.tokensIn(3, 4).length, 0);
	Expect.that(index.tokenAt(3) == null, "the space between two tokens is in neither");
}

@:test function convertsBetweenBytesAndCodepoints():Void {
	final text = "é€😀z";
	final bytes = [0, 2, 5, 9, 10];
	for (offset in 0...bytes.length) {
		Expect.equal(HxonCodeIndex.toByteOffset(text, offset), bytes[offset]);
		Expect.equal(HxonCodeIndex.toCodepointOffset(text, bytes[offset]), offset);
	}
	Expect.equal(HxonCodeIndex.toByteOffset(text, 99), 10);
	Expect.equal(HxonCodeIndex.toByteOffset(text, -1), 0);
	Expect.equal(HxonCodeIndex.toCodepointOffset(text, 99), 4);
	Expect.equal(HxonCodeIndex.slice(text, 1, 3), "€😀");
	Expect.equal(HxonCodeIndex.slice(text, 3, 99), "z");
}
