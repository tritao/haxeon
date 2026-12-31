import std.document.Document;
import std.test.Expect;

/** Formats to the expected text, which is its own layout and holds the same document. */
function expectFormat(source:String, expected:String):Void {
	final formatted = Document.parse(source).unwrap().format().unwrap();
	Expect.equal(formatted.source, expected);
	Expect.that(formatted.format().unwrap() == formatted, "formatting again changed " + expected);
}

@:test function compactLeaves():Void {
	expectFormat('assembly "Standard"   #std{layer "Core"{\n thickness=150mm\n} layer "Skin" { } }\n',
		'assembly "Standard" #std {\n  layer "Core" { thickness = 150mm }\n  layer "Skin" {}\n}\n');
	expectFormat("a { x=1 y=2 z=3 }", "a { x = 1 y = 2 z = 3 }");
	expectFormat("a { w=0 x=1 y=2 z=3 }", "a {\n  w = 0\n  x = 1\n  y = 2\n  z = 3\n}");
	final long = '"' + [for (_ in 0...88) "x"].join("") + '"';
	expectFormat('a { x = $long }', 'a { x = $long }');
	expectFormat('wall { x = $long }', 'wall {\n  x = $long\n}');
	expectFormat('r { wall #w { x = $long } }', 'r {\n  wall #w {\n    x = $long\n  }\n}');
}

@:test function commentsAndFormulas():Void {
	expectFormat('// Top\n\n\n\nroot {// open\n\n  /* one */ a=2*(b.c  +1) // why\n\n\n  // own line   \n  c=1 /* tail */ d = /* inside */ 3\n\n  // last\n\n}  // end\n',
		'// Top\n\nroot { // open\n  /* one */ a = 2*(b.c  +1) // why\n\n  // own line\n  c = 1 /* tail */\n  d = /* inside */ 3\n\n  // last\n} // end\n');
	expectFormat('a /* why */ "L" #i // x\n { b { } }', 'a /* why */ "L" #i // x\n {\n  b {}\n}');
	expectFormat("a {}\n\n\n\nb {}\nc {}\n// tail\n", "a {}\n\nb {}\nc {}\n// tail\n");
}

@:test function furtherLines():Void {
	expectFormat("a {\n      b {\n        path = [\n          #p1,\n          #p2\n        ]\n        /* two\n           lines */\n      }\n}\n",
		"a {\n  b {\n    path = [\n      #p1,\n      #p2\n    ]\n    /* two\n       lines */\n  }\n}\n");
	expectFormat("a { x = [\n 1,\n 2] /* t\n u */ y = { k = 1 } }",
		"a {\n  x = [\n   1,\n   2] /* t\n u */\n  y = { k = 1 }\n}");
	expectFormat("a {\r\n\tb { x = 1 }\r\n\r\n\r\n\tc { x = [1,\r\n\t\t2] }\r\n}\r\n",
		"a {\r\n  b { x = 1 }\r\n\r\n  c {\r\n    x = [1,\r\n    \t2]\r\n  }\r\n}\r\n");
}

@:test function directives():Void {
	expectFormat('import   "a.hxon"\nimport "b.hxon"\nroot { import "c.hxon" defaults  space{height=2650mm} space "A" { } }',
		'import "a.hxon"\nimport "b.hxon"\nroot {\n  import "c.hxon"\n  defaults space { height = 2650mm }\n  space "A" {}\n}');
	final files = ["b.hxon" => "b  {x=1}\n", "c.hxon" => "// none\n"];
	final doc = Document.parseWithImports('a{import "b.hxon" import "c.hxon"}',
		path -> Ok(files.get(path) ?? "")).unwrap();
	Expect.equal(doc.format().unwrap().files.map(file -> file.text).join("|"),
		'a {\n  import "b.hxon"\n  import "c.hxon"\n}|b { x = 1 }\n|// none\n');
}

@:test function trailingCommaLayout():Void {
	expectFormat("a { x=[1, 2,] y={k=1, m=[2 , ] ,} }", "a { x = [1, 2] y = {k=1, m=[2]} }");
	expectFormat("a { x = { k = 1, m = 2, } }", "a { x = { k = 1, m = 2 } }");
	expectFormat("a { x = [1, /* last */ 2, /* none */] }", "a { x = [1, /* last */ 2 /* none */] }");
	expectFormat("a {\n    x = [\n      1,\n      2,\n    ]\n}", "a {\n  x = [\n    1,\n    2,\n  ]\n}");
	expectFormat("a {\n  x = [\n    [1,],\n    2, ]\n}", "a {\n  x = [\n    [1],\n    2]\n}");
	expectFormat("a { x=if (b.c>=1m&&!d.e)  1 else 2 }", "a { x = if (b.c>=1m&&!d.e)  1 else 2 }");
}

@:test function letDirectiveLayout():Void {
	expectFormat('let   root = "src"\nlet items = [1, 2,]\nroot {\n  let   margin=200mm\n  x = margin\n}\n',
		'let root = "src"\nlet items = [1, 2]\nroot {\n  let margin = 200mm\n  x = margin\n}\n');
	// A block with a `let` binding never collapses onto one line.
	expectFormat("a { let x = 1 y = x }", "a {\n  let x = 1\n  y = x\n}");
	expectFormat("a { let /* note */ x = 1 y = x }", "a {\n  let /* note */ x = 1\n  y = x\n}");
}
