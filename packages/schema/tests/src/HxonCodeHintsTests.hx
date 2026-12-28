import std.document.DocumentVariant;
import std.document.ImportResolver;
import std.schema.HxonCodeHints;
import std.schema.HxonCodeIndex;
import std.test.Expect;

/** Hints for `source`, with its values unless it is a `draft`. */
function hintsFor(source:String, draft:Bool = false, ?variant:DocumentVariant):HxonCodeHints
	return new HxonCodeHints(new HxonCodeIndex(source, HxonSampleHouse.schema()), HxonSampleHouse.schema(),
		draft ? null : HxonCodeHints.bind(HxonSampleHouse.bind(source)), variant);

/** What is said about the first `text` after `from` in the sample house, or in `source`. */
function hintAt(text:String, from:String = "", ?hints:HxonCodeHints, ?source:String):HxonHint {
	final document = source ?? HxonSampleHouse.SOURCE;
	final asked = hints ?? hintsFor(document);
	return asked.hover(HxonSampleHouse.offset(document, text, from))
		?? throw new Exception('Nothing to say about "$text"');
}

function expectText(text:String, part:String):Void
	Expect.that(text.contains(part), 'Expected "$part" in "$text"');

/** The labels offered at the `|` in `marked`. */
function offered(marked:String, ?imports:ImportResolver, ?path:String):Array<String> {
	final split = marked.splitOnce("|") ?? throw new Exception("Missing the caret");
	final hints = new HxonCodeHints(new HxonCodeIndex(split.before + split.after, HxonSampleHouse.schema()),
		HxonSampleHouse.schema(), null, null, imports, path);
	final found = hints.complete(split.before.codePointCount());
	return found == null ? [] : found.items.map(item -> item.label);
}

/** `offered` in a wall added to the sample house. */
function offeredInWall(marked:String, ?imports:ImportResolver, ?path:String):Array<String> {
	final before = HxonSampleHouse.SOURCE.splitOnceLast("}")?.before ?? "";
	return offered('$before  wall "New" #n1 { $marked }\n}', imports, path);
}

@:test function aFieldSaysItsValueRuleAndOrigin():Void {
	final set = hintAt("ceilingHeight = 2.6m");
	expectText(set.title, "ceilingHeight = 2.6m");
	expectText(set.detail, "set here");
	expectText(set.detail, "instead of 2.4m from defaults space");
	expectText(set.detail, "Clear height.");
	Expect.equal(hintAt("depth", "#a1").title, "depth = space.id_a2.depth → 3m");
	expectText(hintAt("ceilingHeight", "defaults").detail, "default for every space");
	expectText(hintAt("\"south\"").detail, "one of east, west, north, south");
	Expect.that(hintsFor(HxonSampleHouse.SOURCE).hover(0) == null, "a comment has a hint");
}

@:test function aBlockListsTheValuesItDoesNotSet():Void {
	final hall = hintAt("space", "height = 3m");
	Expect.equal(hall.title, "space Hall  #a1");
	expectText(hall.detail, "ceilingHeight = 2.4m (defaults space, line 4)");
	expectText(hall.detail, "storeys = 1 (schema default)");
	expectText(hintAt("door ").detail, "width = 1m (from doorType #e4)");
}

@:test function aReferenceShowsItsBlock():Void {
	final tiles = hintAt("#e2", "floorFinish");
	Expect.equal(tiles.title, "assembly Tiles  #e2  ·  Ctrl-click to jump");
	expectText(tiles.detail, "finish = \"matte\"");
	expectText(hintAt("\"e0\"").title, "assembly Wall  #e0");
	final missing = HxonSampleHouse.SOURCE.replace("floorFinish = #e2", "floorFinish = #nope");
	Expect.equal(hintAt("#nope", "", hintsFor(missing, true), missing).title, "Unresolved reference #nope");
}

@:test function aDraftHasHintsWithoutValues():Void {
	final draft = hintAt("face", "", hintsFor(HxonSampleHouse.SOURCE, true));
	expectText(draft.title, "face = \"south\"");
	expectText(draft.detail, "one of east");
	final broken = HxonSampleHouse.SOURCE + "\nwall \"Broken\" #b2 {\n  face = ";
	final hint = hintAt("face", "#b2", hintsFor(broken, true), broken);
	Expect.equal(hint.title, "wall.face");
	expectText(hint.detail, "one of east");
	// The values are those of the text they were bound from, and say nothing of another.
	final stale = new HxonCodeHints(new HxonCodeIndex(broken, HxonSampleHouse.schema()), HxonSampleHouse.schema(),
		HxonCodeHints.bind(HxonSampleHouse.bind(HxonSampleHouse.SOURCE)));
	Expect.equal(hintAt("face", "#b2", stale, broken).title, "wall.face");
}

@:test function aVariantNamesTheFileOfAValue():Void {
	final option = "variant \"Tall\" { base = \"house.hxon\" set \"a2\" { ceilingHeight = 2.8m } }";
	final variant = DocumentVariant.load("plans/tall.hxon",
		path -> Ok(path.endsWith("tall.hxon") ? option : HxonSampleHouse.SOURCE)).unwrap()
		?? throw new Exception("Missing the variant");
	final source = variant.source;
	final hints = hintsFor(source, variant:);
	expectText(hintAt("ceilingHeight = 2.8m", "", hints, source).detail, "set in tall.hxon");
	expectText(hintAt("width = 4m", "#a2", hints, source).detail, "set in house.hxon");
	expectText(hintAt("space", "#10", hints, source).detail, "of house.hxon)");
}

@:test function completesValuesAndReferences():Void {
	Expect.equal(offeredInWall("face = |").join(","), "east,west,north,south");
	Expect.equal(offeredInWall("face = \"s|").join(","), "south");
	Expect.equal(offeredInWall("face = \"south\"|").join(","), "east,west,north");
	Expect.equal(offeredInWall("assembly = |").join(","), "#e0 Wall,#e2 Tiles");
	Expect.equal(offeredInWall("owner = #a|").join(","), "#a1 Hall,#a2 Study");
	Expect.equal(offeredInWall("supports = [#b1, |]").join(","), "#b1 South,#n1 New");
	final fields = offeredInWall("along = #a2.|");
	Expect.that(fields.contains("width") && fields.contains("ceilingHeight"), 'fields of #a2: $fields');
	Expect.equal(offeredInWall("along = #a2.ceilingH|").join(","), "ceilingHeight");
}

@:test function completesFieldsAndBlocks():Void {
	final parts = offeredInWall("face = \"south\" |");
	Expect.that(parts.contains("owner") && parts.contains("door { }") && !parts.contains("face"), 'parts: $parts');
	Expect.that(parts.indexOf("owner") < parts.indexOf("supports"), "the required fields come first");
	Expect.equal(offeredInWall("ow|").join(","), "owner");
	Expect.that(offered(HxonSampleHouse.SOURCE.replace("defaults space", "defaults sp|")).contains("space"));
	for (text in ["// fa|", "wall \"Other\" |", "width = 3 + |", "width = 3|"])
		Expect.equal(offeredInWall(text).join(","), "");
}

@:test function aCompletionReplacesWhatIsTyped():Void {
	final source = "// é\nwall \"A\" #w1 { face = \"so\" }";
	final hints = hintsFor(source, true);
	final found = hints.complete(HxonSampleHouse.offset(source, "\" }")) ?? throw new Exception("No values");
	Expect.equal(found.title, "wall.face");
	Expect.equal(HxonCodeIndex.slice(source, found.start, found.end), "\"so\"");
	Expect.equal([for (item in found.items) item.text].join(","), "\"south\"");
}

@:test function followsImportedFiles():Void {
	final library = "assembly \"Brick\" #f1 { finish = \"gloss\" }";
	final imports:ImportResolver = path -> path.endsWith("library.hxon") ? Ok(library) : Err("no such file");
	final source = "import \"library.hxon\"\nBuilding \"House\" #1 { exterior = #f1 }";
	final hints = new HxonCodeHints(new HxonCodeIndex(source, HxonSampleHouse.schema()), HxonSampleHouse.schema(), null,
		null, imports, "plans/house.hxon");
	final hint = hintAt("#f1", "", hints, source);
	expectText(hint.title, "assembly Brick  #f1  ·  Ctrl-click to jump");
	expectText(hint.detail, "library.hxon");
	Expect.equal(offered(source.replace("= #f1", "= |"), imports, "plans/house.hxon").join(","), "#f1 Brick");
}
