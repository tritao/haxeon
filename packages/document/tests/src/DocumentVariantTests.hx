import std.document.Document;
import std.document.DocumentVariant;
import std.test.Expect;

final base =
	'part "Lug" #1 {
  size = 10mm
  body "Core" #2 { length = size * 2 note = "a \\"b\\"" }
  group "Holes" #3 { hole "Left" #4 { x = 1mm } hole "Right" #5 { x = 9mm } }
}';

function change(text:String):Result<String, String>
	return DocumentVariant.compose('variant "Long" { base = "lug.part.hxon" $text }', base);

function rejects(text:String, reason:String):Void switch change(text) {
	case Ok(_): Expect.that(false);
	case Err(error): Expect.that(error.contains(reason));
}

@:test function variantChangesOnlyItsTargets():Void {
	final text =
		change('
    set "1" { size = 12mm }
    set "2" { length = size * 3 width = 4mm }
    replace { hole "Middle" #4 { x = 5mm } }
    add "3" { hole "Extra" #6 { x = 7mm } }
    remove "5" {}')
		.unwrap();
	final doc = Document.parse(text).unwrap();
	Expect.equal(doc.roots[0].labels[0], "Lug · Long");
	final group = doc.byId("3") ?? throw new Exception("Missing group");
	// Replacement keeps the place, additions go last.
	Expect.equal([for (c in group.children) c.labels[0]].join(","), "Middle,Extra");
	Expect.that(text.contains("size = 12mm") && text.contains("length = size * 3") && text.contains("width = 4mm"));
	Expect.that(text.contains('note = "a \\"b\\""'));
}

@:test function aDesignOfItsOwnTakesItsOwnTitle():Void {
	function title(file:String):String {
		final files = [
			"lug.hxon" => base,
			"hook.hxon" => 'variant "Hook" { base = "lug.hxon" title = "Hook 10" set "1" { size = 12mm } }',
			"long.hxon" => 'variant "Long" { base = "hook.hxon" set "2" { width = 4mm } }',
			"blank.hxon" => 'variant "Blank" { base = "lug.hxon" title = " " }'
		];
		return switch DocumentVariant.load(file, path -> Ok(files.get(path) ?? "")) {
			case Ok(variant): Document.parse(variant?.source ?? "").unwrap().roots[0].labels[0];
			case Err(error): error;
		};
	}
	Expect.equal(title("hook.hxon"), "Hook 10");
	Expect.equal(title("long.hxon"), "Hook 10 · Long");
	Expect.that(title("blank.hxon").contains("Expected title as text"));
}

@:test function staleOrAmbiguousChangesStop():Void {
	rejects('set "9" { x = 1mm }', "The base has no such block");
	rejects('remove "9" {}', "The base has no such block");
	rejects('remove "5" {} set "5" { x = 1mm }', "The base has no such block");
	rejects('replace { hole "New" #9 { x = 1mm } }', "The base has no such block");
	rejects('replace { body "New" #4 { } }', "must keep the kind");
	rejects('add "3" { hole "Copy" #4 { x = 1mm } }', "4");
	rejects('set "2" { length = 1mm } set "2" { length = 2mm }', "set twice");
	rejects('remove "1" {}', "root block");
	rejects('move "4" {}', "Unknown change");
}

@:test function variantNamesItsSources():Void {
	function sources(text:String):Result<Null<Array<String>>, String> return DocumentVariant.sourcesOf(text);
	Expect.that(sources(base).unwrap() == null);
	Expect.equal(sources('variant "A" { base = "lug.part.hxon" }').unwrap()?.join(",") ?? "", "lug.part.hxon");
	Expect.equal(sources('variant "A" { base = "a.hxon" overlays = ["b.hxon", "c.hxon"] }').unwrap()?.join(",") ?? "",
		"a.hxon,b.hxon,c.hxon");
	for (wrong in [
		'base = "../lug.part.hxon"',
		'',
		'base = "a.hxon" note = "x"',
		'base = "a.hxon" overlays = "b.hxon"',
		'base = "a.hxon" overlays = [1]',
		'base = "a.hxon" overlays = ["/b.hxon"]',
		'base = "a.hxon" overlays = ["a.hxon"]'
	]) {
		Expect.that(sources('variant "A" { $wrong }').isErr());
	}
	final nested = 'variant "B" { base = "a.hxon" }';
	Expect.that(DocumentVariant.compose(nested, nested).isErr());
}

/** A house in the style of Casa Pátio, with a roof variant and a workshop variant that know nothing of each other. */
final house = [
	"house.hxon"
		=> 'Building "Casa" #1 {
  level "Ground" #10 {
    height = 3m
    wall "North" #b1 { thickness = 100mm }
    wall "Workshop" #b2 { thickness = 100mm lining = "gypsum" }
    ceiling "Workshop" #c1 { elevation = 2600mm board "West" #c2 { x = 0mm } board "East" #c3 { x = 3m } }
  }
  roof "House" #f9 { thickness = 250mm pattern = "WARREN" }
  servicePoint "Bend" #ad1 { z = 2900mm }
}',
	"z-roof.hxon"
		=> '// Fewer, heavier members.
variant "Z purlin roof" {
  base = "house.hxon"
  set "f9" { thickness = 150mm pattern = "" } // No lattice.
  add "f9" { purlins "Z" #ff1 { lines = 3 } }
  set "ad1" { z = 3100mm }
}',
	"panels.hxon"
		=> 'variant "Workshop panels" {
  base = "house.hxon"
  set "b2" { lining = "osb" }
  replace { board "West" #c2 { x = 10mm } }
  add "10" { panel "Bench wall" #d1 { width = 1200mm } }
}',
	"both.hxon"
		=> 'variant "Z roof and workshop" {
  base = "house.hxon"
  overlays = ["z-roof.hxon", "panels.hxon"]
  set "b1" { thickness = 120mm }
}'
];

/** Reads the house files, with some replaced or added. */
function files(?changed:Map<String, String>):(String) -> Result<String, String> return path -> {
	final name = path.split("/").pop() ?? "";
	final text = changed?.get(name) ?? house.get(name);
	return text == null ? Err('Missing $name') : Ok(text);
}

function stack(name:String, ?changed:Map<String, String>):DocumentVariant
	return DocumentVariant.load("houses/" + name, files(changed)).unwrap() ?? throw new Exception("Expected a variant");

function failure(name:String, changed:Map<String, String>):String
	return problem(DocumentVariant.load("houses/" + name, files(changed)));

function problem<T>(result:Result<T, String>):String return switch result {
	case Ok(_): "";
	case Err(error): error;
};

function value(source:String, id:String, field:String):String
	return Document.parse(source).unwrap().byId(id)?.field(field)?.text() ?? "";

@:test function siblingVariantsComposeInOrder():Void {
	final both = stack("both.hxon"), text = both.source;
	Expect.equal(Document.parse(text).unwrap().roots[0].labels[0], "Casa · Z roof and workshop");
	Expect.equal(both.summary(), "Casa + Z purlin roof + Workshop panels + Z roof and workshop");
	Expect.equal([for (layer in both.layers) layer.fileName()].join(","),
		"house.hxon,z-roof.hxon,panels.hxon,both.hxon");
	Expect.equal(value(text, "f9", "thickness"), "150mm");
	Expect.equal(value(text, "ff1", "lines"), "3");
	Expect.equal(value(text, "b2", "lining"), '"osb"');
	Expect.equal(value(text, "c2", "x"), "10mm");
	Expect.equal(value(text, "d1", "width"), "1200mm");
	Expect.equal(value(text, "b1", "thickness"), "120mm");
	Expect.that(DocumentVariant.load("houses/house.hxon", files()).unwrap() == null);
}

@:test function variantsChainAndTheLaterFileWins():Void {
	final low = 'variant "Low roof" { base = "z-roof.hxon" set "f9" { thickness = 120mm } remove "ff1" {} }';
	final chain = stack("low.hxon", ["low.hxon" => low]);
	Expect.equal(value(chain.source, "f9", "thickness"), "120mm");
	Expect.equal(value(chain.source, "ad1", "z"), "3100mm");
	Expect.that(Document.parse(chain.source).unwrap().byId("ff1") == null);
	// An overlay may itself be a chain. The files it shares with the base are read and applied once.
	final top = 'variant "Top" { base = "z-roof.hxon" overlays = ["panels.hxon", "low.hxon"] }';
	final whole = stack("top.hxon", ["low.hxon" => low, "top.hxon" => top]);
	Expect.equal(whole.layers.length, 5);
	Expect.equal(value(whole.source, "f9", "thickness"), "120mm");
}

@:test function siblingVariantsMustAgree():Void {
	function clash(panels:String, ?own:String):String return failure("both.hxon", [
		"panels.hxon" => 'variant "P" { base = "house.hxon" $panels }',
		"both.hxon" => 'variant "Both" { base = "house.hxon" overlays = ["z-roof.hxon", "panels.hxon"] ${own ?? ""} }'
	]);
	final values = clash('set "f9" { thickness = 180mm }');
	for (part in ["both.hxon", "f9.thickness", "z-roof.hxon", "150mm", "panels.hxon", "180mm"])
		Expect.that(values.contains(part));
	// The file that combines them decides, and equal values are no conflict.
	Expect.equal(clash('set "f9" { thickness = 180mm }', 'set "f9" { thickness = 160mm }'), "");
	Expect.equal(clash('set "f9" { thickness = 150mm }'), "");
	for (change in [
		'remove "f9" {}',
		'replace { roof "Flat" #f9 { thickness = 1mm } }',
		'set "ff1" { lines = 4 }',
		'add "f9" { purlins "Other" #ff1 { lines = 2 } }'
	]) {
		final error = clash(change);
		Expect.that(error.contains("panels.hxon: ") && error.contains("z-roof.hxon"));
	}
	// Both may remove or replace a block in the same way.
	final remove = 'variant "R" { base = "house.hxon" remove "ad1" {} replace { board "West" #c2 { x = 5mm } } }';
	Expect.equal(failure("both.hxon", ["z-roof.hxon" => remove, "panels.hxon" => remove]), "");
	Expect.that(failure("both.hxon", ["z-roof.hxon" => remove, "panels.hxon" => remove.replace("5mm", "6mm")])
		.contains("Cannot replace #c2"));
}

@:test function stacksNameTheFileAtFault():Void {
	Expect.that(failure("both.hxon", ["z-roof.hxon" => 'variant "Z" { base = "house.hxon" set "zz" { x = 1 } }'])
		.startsWith("houses/z-roof.hxon: Cannot set #zz"));
	Expect.that(failure("both.hxon", ["panels.hxon" => 'variant "P" { base = '])
		.startsWith("houses/panels.hxon: Line 1"));
	Expect.that(failure("both.hxon", ["panels.hxon" => 'Building "Other" #1 { }']).contains("not a variant"));
	Expect.that(failure("both.hxon", [
		"panels.hxon" => 'variant "P" { base = "other.hxon" }',
		"other.hxon" => 'Building "Other" #1 { }'
	]).contains("changes other.hxon, not house.hxon"));
	Expect.that(failure("z-roof.hxon", ["house.hxon" => 'variant "Loop" { base = "z-roof.hxon" }'])
		.contains("cannot build on itself"));
	// Problems that a kit finds in the composed text lead back to the file as well.
	final both = stack("both.hxon"), text = both.source;
	final offset = text.split("lines = 3")[0].byteLength();
	Expect.that(both.explain('Line 9, column 1 (byte $offset): bad').endsWith("(from z-roof.hxon)"));
	Expect.that(both.explain("Unknown lining on #b2").endsWith("(from panels.hxon)"));
	Expect.equal(both.explain("Something about #c3"), "Something about #c3");
}

@:test function documentDefaultsStay():Void {
	final text = stack("z-roof.hxon", [
		"house.hxon" => 'defaults roof { slope = 30 }\n' + (house.get("house.hxon") ?? "")
	]).source;
	Expect.equal(Document.parse(text).unwrap().byId("f9")?.inherited("slope")?.text() ?? "", "30");
}

/** Edit the composed text of a variant, and expect the edit in the active file only. */
function edit(from:DocumentVariant, change:(String) -> String):DocumentVariant {
	final edited = change(from.source), next = from.revise(edited).unwrap();
	Expect.that(edited != from.source);
	for (i in 0...from.layers.length - 1) Expect.that(next.layers[i] == from.layers[i]);
	// What is written composes to the edited document again.
	final name = next.active.fileName();
	final loaded = stack(name, [name => next.active.document.source]);
	Expect.equal(loaded.source, next.source);
	return next;
}

@:test function editsReturnToTheVariant():Void {
	final roof = stack("z-roof.hxon");
	function text(of:DocumentVariant):String return of.active.document.source;
	Expect.equal(text(roof.revise(roof.source).unwrap()), house.get("z-roof.hxon") ?? "");
	// A value the variant already sets changes in place, and its comments stay.
	final thick = edit(roof, s -> s.replace("150mm", "160mm"));
	Expect.equal(text(thick), (house.get("z-roof.hxon") ?? "").replace("150mm", "160mm"));
	Expect.equal(text(edit(thick, s -> s.replace("160mm", "150mm"))), house.get("z-roof.hxon") ?? "");
	// A block the variant added changes there.
	Expect.that(text(edit(roof, s -> s.replace("lines = 3", "lines = 4"))).contains('#ff1 { lines = 4 }'));
	// A value of the base becomes a change, and leaves again with it.
	final tall = edit(roof, s -> s.replace("height = 3m", "height = 3200mm"));
	Expect.that(text(tall).contains('set "10" { height = 3200mm }'));
	Expect.equal(text(edit(tall, s -> s.replace("height = 3200mm", "height = 3m"))), house.get("z-roof.hxon") ?? "");
}

@:test function structuralEditsReturnToTheVariant():Void {
	final both = stack("both.hxon");
	function text(of:DocumentVariant):String return of.active.document.source;
	function without(source:String, from:String, to:String):String {
		final parts = source.split(from);
		return parts[0] + parts[1].split(to).slice(1).join(to);
	}
	final gone = edit(both, s -> without(s, '    wall "North"', "    }\n"));
	Expect.that(text(gone).contains('remove "b1" {}') && !text(gone).contains('set "b1"'));
	final added = edit(both, s -> s.replace('  roof "House"', '  door "New" #e1 { width = 900mm }\n  roof "House"'));
	Expect.that(text(added).contains('add "1" {') && text(added).contains('door "New" #e1'));
	final widened = edit(added, s -> s.replace("900mm", "800mm"));
	Expect.that(text(widened).contains("800mm") && !text(widened).contains('set "e1"'));
	// Removing what the variant itself added leaves nothing behind.
	Expect.equal(text(edit(added, s -> without(s, '  door "New"', "  }\n"))).trim(), text(both).trim());
	// A renamed block is written whole, and an inserted one keeps its place among its kind.
	Expect.that(text(edit(both, s -> s.replace('"North"', '"Street"'))).contains("replace {"));
	final between = edit(both,
		s -> s.replace('      board "East"', '      board "Middle" #c4 { x = 1m }\n      board "East"'));
	final boards = Document.parse(between.source).unwrap().byId("c1")?.children ?? [];
	Expect.equal([for (b in boards) b.id].join(","), "c2,c4,c3");
	// A block can move to another parent.
	final moved = edit(both, s -> without(s, '      board "East"', "      }\n")
		.replace('    panel "Bench wall" #d1 {\n',
		'    panel "Bench wall" #d1 {\n      board "East" #c3 { x = 3m }\n'));
	Expect.that(text(moved).contains('remove "c3" {}'));
}

@:test function editsOutsideTheVariantAreRefused():Void {
	final both = stack("both.hxon");
	Expect.that(problem(both.revise(both.source.replace('"Casa', '"Villa'))).contains("house.hxon"));
	Expect.that(both.revise('Building "Casa').isErr());
	Expect.that(problem(both.at("houses/house.hxon")).contains("would lose"));
	Expect.that(both.at("houses/z-roof.hxon").isErr());
	Expect.that(problem(both.at("elsewhere/both.hxon")).contains("houses"));
	Expect.equal(both.at("houses/copy.hxon").unwrap().active.path, "houses/copy.hxon");
}

@:test function variantOverlaysBaseWithImportsTracksDependenciesAndRoundTrips():Void {
	final virtualFiles:Map<String, String> = [
		"kits/materials.hxon"
			=> 'material "Gypsum" #m1 { density = 800 }\ndefaults wall { steelBase = "raft" }\ndefaults window { fitted = "workshop" installationGap = 10mm }\n',
		"houses/kits/plan.hxon"
			=> 'defaults window { fitted = "workshop" installationGap = 10mm bracketPitch = 600mm }\nlevel "Ground" #10 {\n  height = 3m\n  space "Living" #a1 { width = 6m depth = 4m }\n}\n',
		"houses/base.hxon"
			=> 'import "../kits/materials.hxon"\nimport "kits/plan.hxon"\nBuilding "Casa" #1 {\n  wall "North" #b1 { thickness = 100mm }\n  roof "Gable" #f9 { thickness = 300mm pattern = "WARREN" }\n}\n',
		"houses/z-roof.hxon"
			=> 'variant "Z purlin roof" {\n  base = "base.hxon"\n  set "f9" { thickness = 150mm pattern = "" }\n  set "m1" { density = 850 }\n  add "b1" { panelBreak "Split" #pb1 { along = 3m } }\n}\n'
	];
	function reader(path:String):Result<String, String> {
		final text = virtualFiles.get(path);
		return text == null ? Err('Missing $path') : Ok(text);
	}

	final variant = DocumentVariant.load("houses/z-roof.hxon",
		reader).unwrap() ?? throw new Exception("Expected variant");
	final composed = Document.parse(variant.source).unwrap();
	Expect.equal(composed.roots[0].labels[0], "Casa · Z purlin roof");
	Expect.equal(variant.layers.length, 2);
	Expect.equal(variant.layers[0].imports.join(","), "kits/materials.hxon,houses/kits/plan.hxon");
	Expect.equal(variant.dependencies().join(","),
		"houses/base.hxon,kits/materials.hxon,houses/kits/plan.hxon,houses/z-roof.hxon");
	Expect.equal(variant.sourceFiles().length, 4);

	// Imported blocks, merged defaults across multiple imports, and overlay edits all compose cleanly.
	Expect.equal(value(variant.source, "m1", "density"), "850");
	Expect.equal(value(variant.source, "a1", "width"), "6m");
	Expect.equal(value(variant.source, "f9", "thickness"), "150mm");
	Expect.equal(value(variant.source, "pb1", "along"), "3m");
	final b1 = composed.byId("b1") ?? throw new Exception("Missing b1");
	Expect.equal(b1.inherited("steelBase")?.text() ?? "", '"raft"');
	final winDefaults = composed.files[0].defaultBlocks().find(d -> d.kind == "window");
	Expect.equal(winDefaults?.field("installationGap")?.text() ?? "", "10mm");
	Expect.equal(winDefaults?.field("bracketPitch")?.text() ?? "", "600mm");

	// Round-trip revise(): editing both an imported block field (#a1) and a base field (#f9) updates only z-roof.hxon.
	final edited = variant.source.replace("width = 6m", "width = 7m").replace("thickness = 150mm", "thickness = 160mm");
	final revised = variant.revise(edited).unwrap();
	Expect.that(revised.active.document.source.contains('set "a1" { width = 7m }'));
	Expect.that(revised.active.document.source.contains("thickness = 160mm"));
	Expect.that(revised.layers[0] == variant.layers[0]);

	final reloadedFiles = virtualFiles.copy();
	reloadedFiles.set("houses/z-roof.hxon", revised.active.document.source);
	final reloaded = DocumentVariant.load("houses/z-roof.hxon", path -> {
		final text = reloadedFiles.get(path);
		return text == null ? Err('Missing $path') : Ok(text);
	}).unwrap() ?? throw new Exception("Expected reloaded variant");
	Expect.equal(reloaded.source, revised.source);

	// Saving over an imported dependency is refused.
	Expect.that(problem(variant.at("houses/kits/plan.hxon")).contains("would lose"));
	// Missing import inside base fails with the exact missing path.
	final broken = virtualFiles.copy();
	broken.remove("kits/materials.hxon");
	final err = problem(DocumentVariant.load("houses/z-roof.hxon", path -> {
		final text = broken.get(path);
		return text == null ? Err('Missing $path') : Ok(text);
	}));
	Expect.that(err.contains("kits/materials.hxon"));
}

@:test function openExpandsImportsOnBaseAndVariantFiles():Void {
	final dir = std.fs.TempDir.create("materia-variant-imports-").unwrap();
	defer dir.dispose();
	final kitsDir = dir.path.join("kits");
	std.fs.Files.createDirectory(kitsDir).unwrap();
	std.fs.Files.writeAtomicText(kitsDir.join("kit.hxon"),
		'material "Gypsum" #m1 { density = 800 }\ndefaults wall { steelBase = "raft" }\n').unwrap();
	final basePath = dir.path.join("house.hxon").toString();
	final varPath = dir.path.join("tall.hxon").toString();
	std.fs.Files.writeAtomicText(basePath,
		'import "kits/kit.hxon"\nBuilding "Casa" #1 {\n  wall "North" #b1 { thickness = 100mm }\n}\n').unwrap();
	std.fs.Files.writeAtomicText(varPath,
		'variant "Tall" {\n  base = "house.hxon"\n  set "b1" { thickness = 140mm }\n}\n').unwrap();

	final openedBase = DocumentVariant.open(basePath).unwrap();
	final baseDoc = Document.parse(openedBase).unwrap();
	Expect.equal(baseDoc.roots[0].labels[0], "Casa");
	Expect.equal(baseDoc.byId("m1")?.field("density")?.text() ?? "", "800");
	Expect.equal(baseDoc.byId("b1")?.inherited("steelBase")?.text() ?? "", '"raft"');

	final openedVariant = DocumentVariant.open(varPath).unwrap();
	final varDoc = Document.parse(openedVariant).unwrap();
	Expect.equal(varDoc.roots[0].labels[0], "Casa · Tall");
	Expect.equal(varDoc.byId("b1")?.field("thickness")?.text() ?? "", "140mm");
	Expect.equal(varDoc.byId("m1")?.field("density")?.text() ?? "", "800");
}
