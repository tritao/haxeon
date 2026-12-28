import std.document.Document;
import std.document.ImportResolver;
import std.schema.HxonSourceLinks;
import std.test.Expect;

final LINKS_MAIN =
	'import "parts/library.hxon"

Building "House" #1 {
  level "Ground" #10 {
    space "Hall" #a1 {
      use = "hall"
    }
    space "Plain" { use = "store" }
  }
}';

final LINKS_LIBRARY = 'assembly "Wall" #e0 {
  layer "Block" #e01 { thickness = 200mm }
}';

final LINKS_FILES:ImportResolver = path -> path.endsWith("library.hxon") ? Ok(LINKS_LIBRARY) : Err("no such file");

function linksDocument():Document
	return Document.parseWithImports(LINKS_MAIN, LINKS_FILES, "plans/house.hxon").unwrap();

@:test function locatesABlockInItsFile():Void {
	final hall = HxonSourceLinks.sourceLocation(linksDocument(), " #a1 ") ?? throw new Exception("Missing #a1");
	Expect.that(hall.blockId == "a1" && hall.kind == "space" && hall.label == "Hall" && !hall.imported);
	Expect.that(hall.line == 5 && hall.column == 5 && hall.endLine == 7 && hall.endColumn == 6);
	Expect.equal(hall.describe(), "#a1 (house.hxon:5:5)");
	final block = HxonSourceLinks.sourceLocation(linksDocument(), "e01") ?? throw new Exception("Missing #e01");
	Expect.that(block.imported && block.line == 2 && block.column == 3);
	Expect.equal(block.fileName(), "library.hxon");
	Expect.that(HxonSourceLinks.sourceLocation(linksDocument(), "nope") == null);
	Expect.that(HxonSourceLinks.sourceLocation(linksDocument(), " # ") == null);
}

@:test function namesAMainFileParsedWithoutAPath():Void {
	final document = Document.parse('Building "House" #1 { level "Ground" #10 { } }').unwrap();
	Expect.equal(HxonSourceLinks.sourceLocation(document, "10")?.describe() ?? "", "#10 (1:23)");
	Expect.equal(HxonSourceLinks.sourceLocation(document, "10", "a/b.hxon")?.describe() ?? "", "#10 (b.hxon:1:23)");
}

@:test function locatesABlockInText():Void {
	final path = "plans/house.hxon";
	Expect.that(HxonSourceLinks.sourceLocationInText(LINKS_MAIN, "e0", path) == null,
		"imports are read only with a resolver");
	final imported = HxonSourceLinks.sourceLocationInText(LINKS_MAIN, "e0", path, LINKS_FILES);
	Expect.that(imported != null && imported.imported && imported.fileName() == "library.hxon" && imported.line == 1);
	Expect.that(HxonSourceLinks.sourceLocationInText(LINKS_MAIN, "") == null);
	// A draft that does not parse still has the blocks written in it, but not those of the files it imports.
	final broken = LINKS_MAIN + '\nwall "New" #n1 { face = ';
	final wall = HxonSourceLinks.sourceLocationInText(broken, "#n1", path, LINKS_FILES)
		?? throw new Exception("Missing #n1");
	Expect.that(wall.line == 11 && wall.column == 1 && !wall.imported && wall.file == path);
	Expect.that(HxonSourceLinks.sourceLocationInText(broken, "e0", path, LINKS_FILES) == null);
}

@:test function findsTheBlockOfALine():Void {
	final document = linksDocument();
	final expected:Array<Null<String>> = [null, null, "1", "10", "a1", "a1", "a1", "10", "10", "1", null];
	for (at in 0...expected.length) {
		final line = at + 1;
		Expect.that(HxonSourceLinks.blockIdAtLine(document, line) == expected[at],
			'line $line is in ${HxonSourceLinks.blockIdAtLine(document, line)}');
		Expect.that(HxonSourceLinks.blockIdAtLineInText(LINKS_MAIN, line) == expected[at],
			'line $line of the text is in ${HxonSourceLinks.blockIdAtLineInText(LINKS_MAIN, line)}');
	}
	Expect.that(HxonSourceLinks.blockIdAtLine(document, 0) == null);
	Expect.that(HxonSourceLinks.blockIdAtLine(document, 99) == null);
	Expect.equal(HxonSourceLinks.blockIdAtLineInText('$LINKS_MAIN\nwall "New" #n1 {\n  face = ', 12) ?? "", "n1");
}

@:test function listsBlockIdsInSourceOrder():Void {
	final all = HxonSourceLinks.allBlockIds(linksDocument());
	Expect.that(all.contains("e0") && all.contains("e01") && all.contains("a1"));
	Expect.that(all.indexOf("e0") + 1 == all.indexOf("e01"), "a child comes right after its parent");
	Expect.equal(HxonSourceLinks.allBlockIds(linksDocument(), false).join(","), "1,10,a1");
}

@:test function readsFileNamesWithEitherSlash():Void {
	Expect.equal(HxonSourceLinks.fileName("plans/a/house.hxon"), "house.hxon");
	Expect.equal(HxonSourceLinks.fileName("C:\\plans\\house.hxon"), "house.hxon");
	Expect.equal(HxonSourceLinks.fileName("house.hxon"), "house.hxon");
	Expect.equal(HxonSourceLinks.normalizeId("  #a1 "), "a1");
}
