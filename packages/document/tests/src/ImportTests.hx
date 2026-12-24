import std.document.Block;
import std.document.Document;
import std.document.ImportResolver;
import std.document.Problem;
import std.test.Expect;

function library(files:Map<String, String>):ImportResolver return path -> {
	final text = files.get(path);
	return text == null ? Err("no such file") : Ok(text);
};

function importProblem(source:String, files:Map<String, String>, path:String = ""):Problem {
	return switch Document.parseWithImports(source, library(files), path) {
		case Err(problem): problem;
		case Ok(_): throw Exception('Expected a problem in $source');
	}
}

function kinds(block:Block):String return block.children.map(child -> child.id ?? child.kind).join(",");

@:test function composition():Void {
	final files = [
		"catalog/walls.hxon" => 'import "../materials.hxon"\nassembly #ext { layer { of = #brick } }',
		"materials.hxon" => "// Shared\nmaterial #brick { }",
		"power.hxon" => 'import "materials.hxon" socket #s1 { }'
	];
	final source =
		'import "catalog/walls.hxon"\nhouse { wall #w { assembly = #ext }\n  import "./power.hxon"\n  door #d { }\n}';
	final doc = Document.parseWithImports(source, library(files)).unwrap();
	Expect.equal(doc.roots.length, 1);
	Expect.equal(kinds(doc.roots[0]), "brick,ext,w,s1,d");
	Expect.equal(doc.files.map(file -> file.path).join(","), ",catalog/walls.hxon,materials.hxon,power.hxon");
	Expect.equal(doc.references[0].file.path, "catalog/walls.hxon");
	Expect.that(doc.byId("brick")?.file == doc.files[2]);
	Expect.equal(doc.references.map(reference -> reference.file.path + "#" + reference.id).join(","),
		"catalog/walls.hxon#brick,#ext");
	Expect.that(doc.unresolvedImport() == null && doc.imports.length == 4);
	final alone = Document.parse(source).unwrap();
	Expect.that(alone.unresolvedImport()?.target == "catalog/walls.hxon" && kinds(alone.roots[0]) == "w,d");
	// Without a root of its own, the main file takes the imported ones.
	final roots = Document.parseWithImports('import "materials.hxon" import "power.hxon"', library(files)).unwrap();
	Expect.equal(roots.roots.map(root -> root.id ?? "").join(","), "brick,s1");
	final placed = Document.parseWithImports('import "b.hxon" a { }',
		path -> path == "site/b.hxon" ? Ok("b { }") : Err(path),
		"site/a.hxon").unwrap();
	Expect.equal(kinds(placed.roots[0]), "b");
}

@:test function importFailures():Void {
	final cycle = importProblem('import "b.hxon" a { }', [
		"b.hxon" => 'b { }\nimport "c.hxon"',
		"c.hxon" => 'import "a.hxon"'
	],
		"a.hxon");
	Expect.equal(cycle.message, "Import cycle: a.hxon -> b.hxon -> c.hxon -> a.hxon");
	Expect.equal(cycle.describe("unused"),
		"c.hxon: Line 1, column 8 (byte 7): Import cycle: a.hxon -> b.hxon -> c.hxon -> a.hxon");
	Expect.equal(importProblem('a { import "b.hxon" }', ["b.hxon" => 'c { import "b.hxon" }']).message,
		"Import cycle: the main document -> b.hxon -> b.hxon");
	Expect.equal(importProblem('a { import "x/../gone.hxon" }', []).message, 'Cannot import "gone.hxon": no such file');
	for (target in ["", "/etc/passwd", "C:/a", "a\\\\b", "https://a.b/c"])
		Expect.that(importProblem('a { import "$target" }', []).message.startsWith("Invalid import "), target);
	final broken = importProblem('a { import "b.hxon" }', ["b.hxon" => "b {\n  x = \n}"]);
	Expect.equal(broken.describe(""),
		'b.hxon: Line 3, column 1 (byte 11): Field "x" has no value: found "}" after "="');
	Expect.equal(importProblem('a { b #x { } import "b.hxon" }', ["b.hxon" => "c #x { }"]).message,
		'Duplicate block ID "#x": b #x in the main document already has it');
	Expect.equal(importProblem('a { b { import "k.hxon" } c { import "k.hxon" } }', ["k.hxon" => "k { }"]).message,
		'"k.hxon" is already imported into b: its blocks can only be in one place');
	var nested = 0;
	final endless = Document.parseWithImports('a { import "0" }', _ -> Ok('import "${++nested}"'));
	Expect.that(endless.isErr() && nested < 100);
}

@:test function editsGoToTheirFile():Void {
	final files = ["parts.hxon" => "// Parts\npart #p { size = 1mm }\npart #q { of = #p }\n"];
	final source = 'root { group #g { }\n import "parts.hxon"\n}';
	var reads = 0;
	final doc = Document.parseWithImports(source, path -> {
		reads++;
		return library(files)(path);
	}).unwrap();
	function path(block:Block):String return block.kind + "." + (block.id ?? "root");
	final part = doc.byId("p");
	if (part == null) throw Exception("Missing part");
	final edited = doc.edit([{field: part.fields[0], text: "2mm"}]).unwrap();
	Expect.that(edited.source == source && edited.files[1].text == doc.files[1].text.replace("1mm", "2mm"));
	Expect.that(!edited.sameText(doc) && doc.sameText(doc) && reads == 1);
	Expect.that(edited.edit([{field: part.fields[0], text: "3mm"}]).isErr());
	Expect.equal(doc.setField(part, "note", '"n"').unwrap().files[1].text,
		"// Parts\npart #p { size = 1mm note = \"n\" }\npart #q { of = #p }\n");
	// A rename follows references into other files, and a move takes the text from one file to another.
	final group = doc.byId("g");
	if (group == null) throw Exception("Missing group");
	final moved = doc.restructure([Move(part, group)], path).unwrap();
	Expect.equal(moved.source, 'root { group #g { part #p { size = 1mm } }\n import "parts.hxon"\n}');
	Expect.equal(moved.files[1].text, "// Parts\npart #q { of = #p }\n");
	final renamed = doc.restructure([Identify(part, "panel")], path).unwrap();
	Expect.equal(renamed.files[1].text, "// Parts\npart #panel { size = 1mm }\npart #q { of = #panel }\n");
	final emptied = doc.withSource("root { }").unwrap();
	Expect.that(emptied.files.length == 1 && kinds(emptied.roots[0]) == "");
	Expect.equal(kinds(emptied.withSource(source).unwrap().roots[0]), "g,p,q");
}

@:test function importedDefaults():Void {
	final files = ["rooms.hxon" => "defaults room { floor = 1 } room #r { }"];
	final doc =
		Document.parseWithImports('import "rooms.hxon" house { defaults room { floor = 2 height = 3 } room #s { } }',
		library(files)).unwrap();
	final imported = doc.byId("r"), own = doc.byId("s");
	if (imported == null || own == null) throw Exception("Missing rooms");
	Expect.that(imported.inherited("floor")?.expression.match(Decimal("1", "")) == true);
	Expect.that(imported.inherited("height")?.expression.match(Decimal("3", "")) == true);
	Expect.that(own.inherited("floor")?.expression.match(Decimal("2", "")) == true);
}
