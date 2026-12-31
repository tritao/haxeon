import std.bytes.Bytes;
import std.document.ImportResolver;
import std.expression.Units;
import std.schema.BlockHeader;
import std.schema.HxonAssist;
import std.schema.HxonAssist.HxonCompletionItem;
import std.schema.HxonAssist.HxonCompletionKind;
import std.schema.HxonAssist.HxonDiagnosticSeverity;
import std.schema.Schema;
import std.schema.meta.Choice;
import std.schema.meta.Default;
import std.schema.meta.Doc;
import std.schema.meta.Quantity;
import std.schema.meta.Range;
import std.schema.meta.Reference;
import std.test.Expect;

struct AssistWall {
	public final header:BlockHeader;
	@:Doc("Wall finish material.")
	@:Choice("oak,cedar,brick")
	@:Default('"brick"')
	public final material:String;
	@:Doc("Wall thickness.")
	@:Quantity("length", "mm")
	@:Range(50, 5000)
	@:Default("150mm")
	public final thickness:Float;
}

struct AssistPipe {
	public final header:BlockHeader;
	@:Doc("Target wall.")
	@:Reference("wall")
	public final through:Null<String>;
	public final hidden:Null<Bool>;
}

struct AssistProject {
	public final header:BlockHeader;
	public final wall:Array<AssistWall>;
	public final pipe:Array<AssistPipe>;
}

final ASSIST_SCHEMA_SOURCE = 'schema "Assembly" {\n'
	+ '  block "Assembly" { labels = 1 children = ["panel", "fastener", "wall", "pipe", "finish"] }\n'
	+ '  block "panel" {\n'
	+ '    labels = 1\n'
	+ '    children = ["cutout"]\n'
	+ '    field "width" { type = "quantity:length" min = 400mm max = 3m default = 1200mm description = "Clear panel width." }\n'
	+ '    field "plies" { type = "Int" min = 1 max = 9 default = 3 description = "Ply count." }\n'
	+ '    field "finish" { type = "String" values = ["raw", "oiled", "lacquered"] default = "raw" description = "Surface finish." }\n'
	+ '  }\n'
	+ '  block "cutout" {\n'
	+ '    field "diameter" { type = "quantity:length" min = 5mm description = "Hole diameter." }\n'
	+ '  }\n'
	+ '  block "fastener" {\n'
	+ '    field "grade" { type = "String" values = ["A2", "A4"] }\n'
	+ '  }\n'
	+ '  block "wall" {\n'
	+ '    labels = 1\n'
	+ '    field "material" { type = "String" values = ["oak", "cedar", "brick"] default = "brick" description = "Wall surface." }\n'
	+ '    field "thickness" { type = "quantity:length" default = 150mm min = 50mm max = 5000mm description = "Total wall thickness." }\n'
	+ '    field "coat" { type = "reference:finish" required = false }\n'
	+ '  }\n'
	+ '  block "finish" {\n'
	+ '    labels = 1\n'
	+ '    field "sheen" { type = "String" values = ["matte", "satin", "gloss"] default = "matte" description = "Surface sheen." }\n'
	+ '  }\n'
	+ '  block "pipe" {\n'
	+ '    labels = 1\n'
	+ '    field "through" { type = "reference:wall" required = false }\n'
	+ '    field "hidden" { type = "Bool" required = false }\n'
	+ '    field "clear" { type = "quantity:length" required = false }\n'
	+ '  }\n'
	+ '}\n';

function assistByteIndex(source:String, needle:String, after:String = ""):Int {
	final anchor = after == "" ? null : source.find(after);
	final found = source.find(needle, anchor);
	if (found == null) throw 'Needle "$needle" not found';
	return source.slice(source.startIndex(), found).byteLength();
}

function assistCursor(marked:String):{source:String, offset:Int} {
	final parts = marked.splitOnce("|");
	if (parts == null) throw "Missing cursor marker |";
	return {source: parts.before + parts.after, offset: parts.before.byteLength()};
}

function assistApplyItem(source:String, item:HxonCompletionItem):String {
	final bytes = Bytes.ofString(source);
	return bytes.getString(0, item.replaceStart) + item.insertText
		+ bytes.getString(item.replaceEnd, bytes.length - item.replaceEnd);
}

function assistMapResolver(files:Map<String, String>):ImportResolver {
	return path -> {
		final text = files.get(path);
		return text == null ? Err("no such file") : Ok(text);
	};
}

function assistContains(haystack:String, needle:String):Bool return haystack.contains(needle);

@:test function coordinatesRoundTripUtf8AndCrlf():Void {
	final src = 'Building "Casa é" {\r\n  space "Hall" {\r\n    height = 2m\r\n  }\r\n}\r\n';
	final heightOffset = assistByteIndex(src, "height");
	final pos = HxonAssist.positionAt(src, heightOffset);
	Expect.equal(pos.line, 3);
	Expect.equal(pos.column, 5);
	Expect.equal(HxonAssist.offsetAt(src, 3, 5), heightOffset);

	final accentOffset = assistByteIndex(src, "é");
	final accentPos = HxonAssist.positionAt(src, accentOffset);
	Expect.equal(accentPos.line, 1);
	Expect.equal(accentPos.column, 16);
	Expect.equal(HxonAssist.offsetAt(src, 1, 16), accentOffset);
	Expect.equal(HxonAssist.offsetAt(src, 1, 17), accentOffset + 2);
}

@:test function schemaDrivenCompletionAndStructDerivedSchema():Void {
	final schema = Schema.parse(ASSIST_SCHEMA_SOURCE).unwrap();

	// Root block completion on empty file.
	final rootItems = HxonAssist.complete("", 0, schema);
	Expect.equal([for (i in rootItems) i.label].join(","), "Assembly");
	Expect.that(rootItems[0].kind == HxonCompletionKind.Block);

	// Field names + child blocks inside panel, skipping already-set fields.
	final panelCur = assistCursor('Assembly "Frame" {\n  panel "Side" {\n    plies = 5\n    |\n  }\n}\n');
	final panelItems = HxonAssist.complete(panelCur.source, panelCur.offset, schema);
	Expect.equal([for (i in panelItems) i.label].join(","), "width,finish,cutout");
	final widthItem = panelItems.find(i -> i.label == "width");
	Expect.that(widthItem != null);
	if (widthItem != null) {
		Expect.that(widthItem.kind == HxonCompletionKind.Field);
		Expect.equal(widthItem.insertText, "width = ");
		Expect.that(assistContains(widthItem.detail ?? "", "quantity:length [400mm..3m]"));
		Expect.that(assistContains(widthItem.doc ?? "", "min `400mm`, max `3m`"));
		Expect.that(assistContains(widthItem.doc ?? "", "Clear panel width."));
	}

	// Cutout min-only required field detail.
	final cutCur = assistCursor('Assembly "Frame" {\n  panel "Side" { cutout { | } }\n}\n');
	final cutItems = HxonAssist.complete(cutCur.source, cutCur.offset, schema);
	Expect.equal(cutItems.length, 1);
	Expect.that(assistContains(cutItems[0].detail ?? "", "quantity:length [>= 5mm], required"));

	// Enum/choice value completion on bare assignment and inside quotes.
	final bareChoice = assistCursor('Assembly "Frame" {\n  panel "Side" { finish = | }\n}\n');
	final bareItems = HxonAssist.complete(bareChoice.source, bareChoice.offset, schema);
	Expect.equal([for (i in bareItems) i.label].join(","), "raw,oiled,lacquered");
	Expect.equal(assistApplyItem(bareChoice.source, bareItems[1]),
		'Assembly "Frame" {\n  panel "Side" { finish = "oiled" }\n}\n');

	final quotedChoice = assistCursor('Assembly "Frame" {\n  panel "Side" { finish = "oi|led" }\n}\n');
	final quotedItems = HxonAssist.complete(quotedChoice.source, quotedChoice.offset, schema);
	Expect.equal(assistApplyItem(quotedChoice.source, quotedItems[2]),
		'Assembly "Frame" {\n  panel "Side" { finish = "lacquered" }\n}\n');

	// Boolean value completion.
	final boolCur = assistCursor('Assembly "Frame" {\n  pipe "P" { hidden = | }\n}\n');
	final boolItems = HxonAssist.complete(boolCur.source, boolCur.offset, schema);
	Expect.equal([for (i in boolItems) i.label].join(","), "true,false");

	// Defaults keyword completion.
	final defCur = assistCursor('Assembly "Frame" {\n  defaults |\n}\n');
	final defItems = HxonAssist.complete(defCur.source, defCur.offset, schema);
	Expect.equal([for (i in defItems) i.label].join(","), "Assembly,panel,cutout,fastener,wall,finish,pipe");

	// Struct-derived schema (fromType<AssistProject>) works identically with @:Reference, @:Choice, @:Range, @:Doc!
	final structSchema = Schema.fromType<AssistProject>("Project").unwrap();
	final refCur = assistCursor('Project "P" {\n  wall "W" #w1 { }\n  pipe "P1" #p1 { through = | }\n}\n');
	final refItems = HxonAssist.complete(refCur.source, refCur.offset, structSchema);
	Expect.equal([for (i in refItems) i.label].join(","), "#w1");
	Expect.that(refItems[0].kind == HxonCompletionKind.Reference);
}

@:test function recursiveImportsReferencesAndBrokenDrafts():Void {
	final schema = Schema.parse(ASSIST_SCHEMA_SOURCE).unwrap();
	final files:Map<String, String> = [
		"site/kits/parts/finish.hxon" => 'finish "Oil" #oil { sheen = "satin" }\n',
		"site/kits/kit.hxon"
			=> 'import "parts/finish.hxon"\n\nwall "Timber" #timber { material = "oak" thickness = 220mm coat = #oil }\n'
			+ 'wall "Cedar" #cedar { material = "cedar" thickness = 240mm }\n'
	];
	final resolver = assistMapResolver(files);

	// Filtered reference:wall completion includes imported walls and excludes #oil.
	final filteredCur = assistCursor('import "kits/kit.hxon"\nAssembly "Cabin" {\n  pipe "P" { through = #| }\n}\n');
	final filtered = HxonAssist.complete(filteredCur.source, filteredCur.offset, schema, resolver, "site/site.hxon");
	Expect.equal([for (i in filtered) i.label].join(","), "#timber,#cedar");
	Expect.equal(filtered[0].doc ?? "", "kit.hxon");

	// Open `#` completion includes recursively imported #oil too!
	final openCur = assistCursor('import "kits/kit.hxon"\nAssembly "Cabin" {\n  pipe "P" { clear = #| }\n}\n');
	final openItems = HxonAssist.complete(openCur.source, openCur.offset, schema, resolver, "site/site.hxon");
	Expect.equal([for (i in openItems) i.label].join(","), "#timber,#cedar,#oil");

	// `#id.field` completion on imported block inside an incomplete/broken draft!
	final brokenRefField = assistCursor('import "kits/kit.hxon"\nAssembly "Cabin" {\n  pipe "P" { clear = #cedar.|');
	final refFields = HxonAssist.complete(brokenRefField.source, brokenRefField.offset, schema, resolver,
		"site/site.hxon");
	Expect.equal([for (i in refFields) i.label].join(","), "material,thickness,coat");

	// Schema-less `#id.field` fallback on imported block inside an incomplete draft!
	final freeFiles:Map<String, String> = ["kit.hxon" => 'item #k1 { alpha = 1 beta = 2 }\n'];
	final freeCur = assistCursor('import "kit.hxon"\nRoot { x = #k1.|');
	final freeItems = HxonAssist.complete(freeCur.source, freeCur.offset, null, assistMapResolver(freeFiles),
		"main.hxon");
	Expect.equal([for (i in freeItems) i.label].join(","), "alpha,beta");

	// Broken draft with open string and open list still completes.
	final openStr = assistCursor('Assembly "A" {\n  panel "P" { finish = "|\n  }\n}');
	Expect.equal([for (i in HxonAssist.complete(openStr.source, openStr.offset, schema)) i.label].join(","),
		"raw,oiled,lacquered");

	// Import cycle terminates cleanly without hanging.
	final cycleFiles:Map<String, String> = [
		"cycle/a.hxon" => 'import "b.hxon"\nNode #a { next = #b }\n',
		"cycle/b.hxon" => 'import "a.hxon"\nNode #b { next = #a }\n'
	];
	final cycCur = assistCursor('import "b.hxon"\nNode #a { next = #| }\n');
	final cycItems = HxonAssist.complete(cycCur.source, cycCur.offset, null, assistMapResolver(cycleFiles),
		"cycle/a.hxon");
	Expect.equal([for (i in cycItems) i.label].join(","), "#a,#b");
}

@:test function hoverCoversBlocksFieldsDefaultsAndImportedReferences():Void {
	final schema = Schema.parse(ASSIST_SCHEMA_SOURCE).unwrap();
	final files:Map<String, String> = [
		"site/kits/parts/finish.hxon" => 'finish "Oil" #oil { sheen = "satin" }\n',
		"site/kits/kit.hxon"
			=> 'import "parts/finish.hxon"\nwall "Cedar" #cedar { material = "cedar" thickness = 240mm }\n'
			+ 'wall "Bare" #bare { }\n'
	];
	final resolver = assistMapResolver(files);
	final doc = 'import "kits/kit.hxon"\n'
		+ 'Assembly "Cabin" {\n'
		+ '  defaults panel { width = 1600mm }\n'
		+ '  panel "Side" #side { width = 1500mm plies = 5 finish = "oiled" }\n'
		+ '  panel "Other" #other { }\n'
		+ '  pipe "Supply" #sup { through = #cedar clear = #cedar.thickness }\n'
		+ '  wall "Gable" #gable { coat = #oil material = #bare.material }\n'
		+ '}\n';

	// Hover on field with range, default, description, and defaults override.
	final widthHover = HxonAssist.hover(doc, assistByteIndex(doc, "width = 1500mm"), schema, resolver,
		"site/site.hxon");
	Expect.that(widthHover != null);
	if (widthHover != null) {
		Expect.equal(widthHover.title, "width = 1500mm");
		Expect.that(assistContains(widthHover.detail ?? "", "quantity:length [400mm..3m]"));
		Expect.that(assistContains(widthHover.doc, "min `400mm`, max `3m`, default `1200mm`"));
		Expect.that(assistContains(widthHover.doc, "Clear panel width."));
		Expect.that(assistContains(widthHover.doc, "over `1600mm` from `defaults panel`"));
	}

	// Hover on block kind shows effective fields & provenance.
	final otherHover = HxonAssist.hover(doc, assistByteIndex(doc, 'panel "Other"'), schema, resolver,
		"site/site.hxon");
	Expect.that(otherHover != null);
	if (otherHover != null) {
		Expect.equal(otherHover.title, 'panel "Other" #other');
		Expect.that(assistContains(otherHover.doc, "`width = 1600mm`, `defaults panel`"));
		Expect.that(assistContains(otherHover.doc, "`plies = 3`, schema default"));
	}

	// Hover on recursively imported `#oil`.
	final oilHover = HxonAssist.hover(doc, assistByteIndex(doc, "#oil", "coat = "), schema, resolver,
		"site/site.hxon");
	Expect.that(oilHover != null);
	if (oilHover != null) {
		Expect.equal(oilHover.title, 'finish "Oil" #oil');
		Expect.that(assistContains(oilHover.doc, 'sheen = "satin"'));
		Expect.that(assistContains(oilHover.doc, "site/kits/parts/finish.hxon:1:1"));
	}

	// Hover on imported `#cedar.thickness`.
	final refFieldHover = HxonAssist.hover(doc, assistByteIndex(doc, "thickness", "#cedar."), schema, resolver,
		"site/site.hxon");
	Expect.that(refFieldHover != null);
	if (refFieldHover != null) {
		Expect.equal(refFieldHover.title, "thickness = 240mm");
		Expect.that(assistContains(refFieldHover.doc, "min `50mm`, max `5000mm`"));
		Expect.that(assistContains(refFieldHover.doc, "Total wall thickness."));
		Expect.that(assistContains(refFieldHover.doc, "site/kits/kit.hxon:2:42"));
	}

	// Hover on unset `#bare.material` falls back to schema default info.
	final unsetRefHover = HxonAssist.hover(doc, assistByteIndex(doc, "material", "#bare."), schema, resolver,
		"site/site.hxon");
	Expect.that(unsetRefHover != null);
	if (unsetRefHover != null) {
		Expect.equal(unsetRefHover.title, "#bare.material");
		Expect.that(assistContains(unsetRefHover.doc, 'default `"brick"`'));
	}

	// 1-based line/column convenience entry point (`hoverAt`).
	final pos = HxonAssist.positionAt(doc, assistByteIndex(doc, "#oil", "coat = "));
	final viaLineCol = HxonAssist.hoverAt(doc, pos.line, pos.column, schema, resolver, "site/site.hxon");
	Expect.equal(viaLineCol?.title ?? "", 'finish "Oil" #oil');
}

@:test function definitionResolvesImportsLocalAndImportedIdsAndFields():Void {
	final files:Map<String, String> = [
		"site/kits/parts/finish.hxon" => 'finish "Oil" #oil { sheen = "satin" }\n',
		"site/kits/kit.hxon" => 'import "parts/finish.hxon"\nwall "Timber" #timber { material = "oak" }\n'
	];
	final resolver = assistMapResolver(files);
	final doc = 'import "kits/kit.hxon"\n'
		+ 'Assembly "Cabin" {\n'
		+ '  defaults panel { width = 1600mm }\n'
		+ '  panel "Side" #side { }\n'
		+ '  pipe "Supply" #sup { through = #timber clear = #side.width }\n'
		+ '  wall "Gable" #gable { coat = #oil material = #oil.sheen }\n'
		+ '}\n';

	// 1. Import path jump.
	final impDef = HxonAssist.definition(doc, assistByteIndex(doc, "kits/kit.hxon"), resolver, "site/site.hxon");
	Expect.that(impDef != null);
	if (impDef != null) {
		Expect.equal(impDef.file, "site/kits/kit.hxon");
		Expect.equal(impDef.imported, true);
		Expect.equal(impDef.line, 1);
		Expect.equal(impDef.column, 1);
		Expect.that(impDef.blockId == null);
	}

	// 2. Recursively imported `#oil` jump.
	final oilDef = HxonAssist.definition(doc, assistByteIndex(doc, "#oil", "coat = "), resolver, "site/site.hxon");
	Expect.that(oilDef != null);
	if (oilDef != null) {
		Expect.equal(oilDef.file, "site/kits/parts/finish.hxon");
		Expect.equal(oilDef.imported, true);
		Expect.equal(oilDef.line, 1);
		Expect.equal(oilDef.blockId ?? "", "oil");
	}

	// 3. Recursively imported `#oil.sheen` jump to explicit field.
	final sheenDef = HxonAssist.definition(doc, assistByteIndex(doc, "sheen", "#oil."), resolver, "site/site.hxon");
	Expect.that(sheenDef != null);
	if (sheenDef != null) {
		Expect.equal(sheenDef.file, "site/kits/parts/finish.hxon");
		Expect.equal(sheenDef.imported, true);
		Expect.equal(sheenDef.line, 1);
		Expect.equal(sheenDef.column, 21);
		Expect.equal(sheenDef.blockId ?? "", "oil");
	}

	// 4. Local `#side.width` jumps to inherited `defaults panel` field.
	final inheritedDef = HxonAssist.definition(doc, assistByteIndex(doc, "width", "#side."), resolver,
		"site/site.hxon");
	Expect.that(inheritedDef != null);
	if (inheritedDef != null) {
		Expect.equal(inheritedDef.file, "site/site.hxon");
		Expect.equal(inheritedDef.imported, false);
		Expect.equal(inheritedDef.line, 3);
		Expect.equal(inheritedDef.blockId ?? "", "side");
	}

	// 5. Import path jump works even inside an incomplete/broken host file.
	final broken = 'import "kits/kit.hxon"\nAssembly "Broken" {\n  pipe "P" { through = #';
	final brokenImpDef = HxonAssist.definition(broken, assistByteIndex(broken, "kits/kit.hxon"), resolver,
		"site/broken.hxon");
	Expect.equal(brokenImpDef?.file ?? "", "site/kits/kit.hxon");
	Expect.that(brokenImpDef?.imported == true);

	// 6. Missing import returns null when resolver rejects it.
	final missing = 'import "kits/missing.hxon"\nAssembly "X" { }\n';
	Expect.that(HxonAssist.definition(missing, assistByteIndex(missing, "missing"), resolver, "site/site.hxon")
		== null);
}

@:test function diagnosticsReportParseSchemaRangeAndUnresolvedReferences():Void {
	final schema = Schema.parse(ASSIST_SCHEMA_SOURCE).unwrap();

	// Clean document -> no diagnostics.
	final clean = 'Assembly "A" {\n  panel "P" #p1 { width = 1200mm finish = "raw" }\n}\n';
	Expect.equal(HxonAssist.diagnose(clean, schema).length, 0);

	// Parse error -> Error diagnostic with accurate line/column.
	final syntaxErr = 'Assembly "A" {\n  panel "P" {\n';
	final parseDiags = HxonAssist.diagnose(syntaxErr, schema);
	Expect.equal(parseDiags.length, 1);
	Expect.that(parseDiags[0].severity == HxonDiagnosticSeverity.Error);

	// Schema error (bad choice + bad field + bad reference kind).
	final badSchemaDoc = 'Assembly "A" {\n'
		+ '  panel "P" #p1 { finish = "glossy" typo = 1 }\n'
		+ '  pipe "S" { through = #p1 }\n'
		+ '}\n';
	final schemaDiags = HxonAssist.diagnose(badSchemaDoc, schema);
	Expect.equal(schemaDiags.length, 3);
	Expect.that(schemaDiags.any(d -> assistContains(d.message, '"glossy" is not allowed')));
	Expect.that(schemaDiags.any(d -> assistContains(d.message, "#p1 is a panel, expected wall")));

	// Quantity range check when SI context is provided.
	final outOfRangeDoc = 'Assembly "A" {\n  panel "P" { width = 50mm }\n}\n';
	final rangeDiags = HxonAssist.diagnose(outOfRangeDoc, schema, null, null, Units.si());
	Expect.equal(rangeDiags.length, 1);
	Expect.that(assistContains(rangeDiags[0].message, "below minimum"));

	// Schema-less document warns on unresolved `#id`.
	final schemaless = 'Thing { to = #missing }\n';
	final warnDiags = HxonAssist.diagnose(schemaless);
	Expect.equal(warnDiags.length, 1);
	Expect.that(warnDiags[0].severity == HxonDiagnosticSeverity.Warning);
	Expect.that(assistContains(warnDiags[0].message, "#missing"));

	// Self-checking a `.schema.hxon` document.
	final badSchemaText = 'schema "S" { block "S" { field "x" { type = "Nope" } } }\n';
	final metaDiags = HxonAssist.diagnose(badSchemaText, null, null, "s.schema.hxon", null, true);
	Expect.equal(metaDiags.length, 1);
	Expect.that(assistContains(metaDiags[0].message, "Unknown type Nope"));
}

@:test function renameAndBlockLookupWorkAcrossFilesAndBrokenDrafts():Void {
	final files:Map<String, String> = [
		"catalog/walls.hxon" => 'wall "North" #north-wall { material = "oak" }\nwall "South" #south { }\n'
	];
	final resolver = assistMapResolver(files);
	final doc = 'import "catalog/walls.hxon"\n'
		+ 'Assembly "Frame" {\n'
		+ '  panel "Side" #side {\n'
		+ '    width = 1500mm\n'
		+ '    cutout #hole { diameter = 12mm }\n'
		+ '  }\n'
		+ '  pipe "P" #p1 { through = #north-wall clear = #north-wall.material }\n'
		+ '}\n';

	// Prepare rename strips leading `#`.
	final prep = HxonAssist.prepareRename(doc, assistByteIndex(doc, "#north-wall"), resolver, "main.hxon");
	Expect.that(prep != null);
	if (prep != null) {
		Expect.equal(prep.id, "north-wall");
		Expect.equal(prep.range.start, prep.fullRange.start + 1);
	}
	Expect.that(HxonAssist.prepareRename(doc, assistByteIndex(doc, "width"), resolver, "main.hxon") == null);

	// Rename across main file AND imported catalog file.
	final edits = HxonAssist.rename(doc, assistByteIndex(doc, "#north-wall"), "#n1", resolver, "main.hxon").unwrap();
	Expect.that(edits.any(e -> e.file == "main.hxon" && e.newText == "n1"));
	Expect.that(edits.any(e -> e.file == "catalog/walls.hxon" && e.newText == "n1"));

	// Refuses duplicate ID.
	final dup = HxonAssist.rename(doc, assistByteIndex(doc, "#north-wall"), "south", resolver, "main.hxon");
	Expect.that(dup.isErr());

	// Block index and reverse lookup (`blocks`, `blockAtOffset`, `blockAtLine`).
	final localBlocks = HxonAssist.blocks(doc, resolver, "main.hxon");
	Expect.equal([for (b in localBlocks) b.kind].join(","), "Assembly,panel,cutout,pipe");
	final allBlocks = HxonAssist.blocks(doc, resolver, "main.hxon", true);
	Expect.equal(allBlocks.length, 6);

	final cutoutBlock = HxonAssist.blockAtOffset(doc, assistByteIndex(doc, "diameter"), resolver, "main.hxon");
	Expect.equal(cutoutBlock?.kind ?? "", "cutout");
	Expect.equal(cutoutBlock?.id ?? "", "hole");
	Expect.equal(cutoutBlock?.depth ?? -1, 2);

	final panelByLine = HxonAssist.blockAtLine(doc, 4, resolver, "main.hxon");
	Expect.equal(panelByLine?.kind ?? "", "panel");
	Expect.equal(panelByLine?.id ?? "", "side");

	final cutoutByLine = HxonAssist.blockAtLine(doc, 5, resolver, "main.hxon");
	Expect.equal(cutoutByLine?.kind ?? "", "cutout");

	// Broken draft block lookup falls back to token scanner.
	final draft = 'Assembly "Draft" {\n  panel "S" #s1 {\n    width = ';
	final draftBlock = HxonAssist.blockAtLine(draft, 3);
	Expect.equal(draftBlock?.kind ?? "", "panel");
	Expect.equal(draftBlock?.id ?? "", "s1");

	// Canonical format helper.
	Expect.equal(HxonAssist.format('A{x=1}').unwrap(), "A { x = 1 }");
	Expect.that(HxonAssist.format('A {').isErr());
}

@:test function scanHandlesLetAndIn():Void {
	final schema = Schema.parse(ASSIST_SCHEMA_SOURCE).unwrap();
	// `let` bindings do not hide schema fields of the same name from completion or pollute `blockFields`.
	final withLet = assistCursor('Assembly "A" {\n  wall "W" #w1 {\n    let material = "oak"\n    |\n  }\n}\n');
	final scan = new std.schema.HxonAssist.HxonScan(withLet.source);
	Expect.that(!(scan.blockFields.get("w1")?.contains("material") ?? false));
	final items = HxonAssist.complete(withLet.source, withLet.offset, schema);
	Expect.that(items.any(item -> item.kind == Field && item.label == "material"));

	// Cursor right after `in` is in expression/value position, not block-header position.
	final afterIn = assistCursor('Assembly "A" {\n  pipe "P" {\n    hidden = "oak" in |\n  }\n}\n');
	final inPlace = new std.schema.HxonAssist.HxonScan(afterIn.source).at(afterIn.offset).place;
	Expect.that(inPlace.match(Value(_, _)));
}
