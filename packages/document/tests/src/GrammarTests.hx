import std.bytes.Bytes;
import std.document.Document;
import std.document.Problem;
import std.expression.Expression;
import std.test.Expect;

function problemOf(source:String):Problem {
	return switch Document.parse(source) {
		case Err(problem): problem;
		case Ok(_): throw Exception('Expected a problem in $source');
	}
}

/** The problem's message, and the very text it points to. */
function expectProblem(source:String, token:String, message:String):Void {
	final problem = problemOf(source);
	Expect.equal(problem.message, message);
	Expect.equal(Bytes.ofString(source).getString(problem.offset, problem.length), token);
}

@:test function readableIds():Void {
	for (id in ["north-bedroom-wall", "ext-153", "gypsum", "b6", "cb3", "1", "ABC", "a_b", "9-", "57b5463d62161253aa"])
		{
		final doc = Document.parse('wall "W" #$id { }').unwrap();
		Expect.that(doc.roots[0].id == id && doc.byId(id) == doc.roots[0], id);
	}
	Expect.that(Document.parse("wall #a{} wall #b/* c */{}").isOk());
	Expect.that(Document.parse("a #x {} b #X {}").isOk());
}

@:test function optionalIds():Void {
	final doc = Document.parse('assembly "Std" { layer { t=1mm } layer { t=2mm } furniture "Sofa" {} }').unwrap();
	Expect.equal(doc.roots[0].children.length, 3);
	Expect.that(doc.roots[0].children.all(block -> block.id == null));
	final first = doc.roots[0].children[0];
	Expect.equal(doc.setField(first, "u", "3").unwrap().source,
		'assembly "Std" { layer { t=1mm u = 3 } layer { t=2mm } furniture "Sofa" {} }');
	Expect.that(doc.setField(first, "u", "3").unwrap().setField(first, "v", "3").isErr());
}

@:test function singleLineNesting():Void {
	final std = Document.parse('assembly "Standard" #std { layer "Core" { thickness = 150mm } }').unwrap().roots[0];
	Expect.that(std.children[0].labels[0] == "Core"
		&& std.children[0].fields[0].expression.match(Decimal("150", "mm")));
	final mixed =
		Document.parse('a { x = 1mm y = b.c layer "L" #l { z = [1, 2] on = true } w = "s" layer {} v = #l layer{q=-1 layer{}} u = 2 * 3 }')
		.unwrap().roots[0];
	Expect.equal(mixed.fields.map(field -> field.name).join(","), "x,y,w,v,u");
	Expect.equal(mixed.children.length, 3);
	Expect.equal(mixed.children[0].fields.length, 2);
	Expect.equal(mixed.children[2].children.length, 1);
}

@:test function idDiagnostics():Void {
	final rule = 'use letters, digits, "-" and "_", starting with a letter or digit';
	expectProblem('wall "W" # { }', "#", 'Empty block ID: write its name after "#", as in #north-wall');
	expectProblem('wall "W" #foo!bar { }', "#foo!bar",
		'Invalid block ID "#foo!bar": "!" is not allowed there; $rule');
	expectProblem("wall #-foo { }", "#-foo", 'Invalid block ID "#-foo": "-" is not allowed there; $rule');
	expectProblem("wall #joão { }", "#joão", 'Invalid block ID "#joão": "ã" is not allowed there; $rule');
	expectProblem("wall #b.width { }", "#b.width", 'Invalid block ID "#b.width": "." is not allowed there; $rule');
	expectProblem("a { x = [#b, #] }", "#", 'Empty block ID: write its name after "#", as in #north-wall');
	expectProblem('wall #w "W" { }', '"', 'Labels come before the ID: move this one ahead of "#w"');
	expectProblem('wall #w #v { }', "#", 'Block already has the ID "#w"');
	expectProblem('wall "One" #w {} wall #w {}', "#w", 'Duplicate block ID "#w": wall "One" already has it');
}

@:test function structureDiagnostics():Void {
	expectProblem("width = 3", "width", 'Field "width" is outside any block: move it inside the braces of one');
	expectProblem('house { layer "Core" { t = 1 }', "{", 'Unclosed house: missing the "}" for this "{"');
	expectProblem('house { layer "Core" { t = 1 ', "{", 'Unclosed layer "Core": missing the "}" for this "{"');
	expectProblem("house { } }", "}", 'Unmatched "}": no block is open here');
	expectProblem('house { layer "Core" t = 1 }', "t", 'Expected "{" to open layer "Core", found "t"');
	expectProblem("house { width: 3 }", ":", 'Expected "=" or "{" after "width", found ":"');
	expectProblem("house { x = 1, y = 2 }", ",", 'Unexpected ",": a space or line break separates fields');
	expectProblem('house { "Core" { } }', '"', 'Expected a block kind or field name before a string in house');
	expectProblem("house { x = }", "}", 'Field "x" has no value: found "}" after "="');
	expectProblem("house { x = 1 x = 2 }", "x", 'Duplicate field "x" in house');
	expectProblem("house { x = 1 + }", "}", 'Expected a value, found "}"');
	expectProblem("house { x = [1 2] }", "2", 'Expected "," or "]", found "2"');
	expectProblem("house { x = (1 ", "", 'Expected ")", found the end of the source');
	expectProblem('house { x="a"y=4 }', "y", 'Expected a space or line break after the value of "x"');
	expectProblem('house { x = "a }', '"', 'Unclosed string: missing "');
	expectProblem("house { /* a }", "/*", 'Unclosed comment: missing "*/"');
	expectProblem("", "", "Expected a block: the document is empty");
	expectProblem("a { defaults b { c { } } }", "c", 'defaults b can only hold fields: expected "=" after "c"');
	expectProblem("a { defaults b { x=1 } defaults b { y=1 } }", "b", 'Duplicate defaults for "b" here: merge the two');
	expectProblem("a { defaults b { x=1 }", "{", 'Unclosed a: missing the "}" for this "{"');
}

@:test function referenceTokens():Void {
	final source = 'wall #w1 { assembly = #ext-153 path = [#p1, #p2] color = "#41484D" old = "ext-153" }';
	final doc = Document.parse(source).unwrap();
	final fields = doc.roots[0].fields;
	Expect.that(fields[0].expression.match(Reference("ext-153")));
	Expect.that(fields[1].expression.match(Items([Reference("p1"), Reference("p2")])));
	Expect.that(fields[2].expression.match(Text("#41484D")) && fields[3].expression.match(Text("ext-153")));
	Expect.equal(doc.references.map(reference -> reference.id).join(","), "ext-153,p1,p2");
	final reference = doc.references[0];
	Expect.equal(Bytes.ofString(source).getString(reference.start, reference.end - reference.start), "#ext-153");
	final file = doc.files[0];
	Expect.that(doc.referenceAt(file, reference.start) == reference
		&& doc.referenceAt(file, reference.end - 1) == reference);
	Expect.that(doc.referenceAt(file, reference.end) == null && doc.referenceAt(file,
		byteOffsetOf(source, "#w1")) == null);
	Expect.that(doc.referenceAt(file, byteOffsetOf(source, "#41484D")) == null);
	Expect.equal(doc.referencesTo("p2").length, 1);
	Expect.equal(doc.edit([{field: fields[0], text: "#other"}]).unwrap().references[0].id, "other");
}

@:test function referenceFieldExpressions():Void {
	final source =
		'plan {\n  space "Bedroom" #bedroom_1 { width = 4m }\n  space "Hall" #hall-main { width = #bedroom_1.width + #hall-main.depth }\n  wall #w1 { target = #bedroom_1 path = [#bedroom_1, #hall-main] total = #bedroom_1 /* c */ . width }\n}\n';
	final doc = Document.parse(source).unwrap();
	final plan = doc.roots[0];
	final hall = plan.children[1];
	final wall = plan.children[2];
	Expect.that(hall.fields[0].expression.match(Binary("+", ReferencePath("bedroom_1", ["width"]),
		ReferencePath("hall-main", ["depth"]))));
	Expect.that(wall.fields[2].expression.match(ReferencePath("bedroom_1", ["width"])));
	Expect.equal(doc.references.map(r -> r.id).join(","),
		"bedroom_1,hall-main,bedroom_1,bedroom_1,hall-main,bedroom_1");
	// Exact spans cover `#id` without `.field`.
	final firstRef = doc.references[0];
	Expect.equal(Bytes.ofString(source).getString(firstRef.start, firstRef.end - firstRef.start), "#bedroom_1");
	Expect.that(doc.referenceAt(doc.files[0], firstRef.start) == firstRef);
	Expect.that(doc.referenceAt(doc.files[0], firstRef.end) == null);
	Expect.equal(doc.referencesTo("bedroom_1").length, 4);
	// Formatter preserves `#id` fields, lists, and `#id.field` expressions idempotently.
	final formatted = doc.format().unwrap();
	Expect.equal(formatted.format().unwrap().source, formatted.source);
	Expect.that(formatted.source.contains("#bedroom_1.width + #hall-main.depth"));
	Expect.that(formatted.source.contains("path = [#bedroom_1, #hall-main]"));
	// StructureTransaction Identify rewrites BOTH `#id` fields/lists AND `#id.field` expressions!
	function path(block:std.document.Block):String return block.kind + "." + (block.id ?? "none");
	final renamed = doc.restructure([Identify(plan.children[0], "master_bed")], path).unwrap();
	Expect.that(renamed.source.contains("space \"Bedroom\" #master_bed { width = 4m }"));
	Expect.that(renamed.source.contains("width = #master_bed.width + #hall-main.depth"));
	Expect.that(renamed.source.contains("target = #master_bed path = [#master_bed, #hall-main]"));
	Expect.that(renamed.source.contains("total = #master_bed /* c */ . width"));
	// Deleting a block referenced by `#id.field` is rejected.
	final refOnly = Document.parse('plan { a #a { x = 1 } b #b { x = #a.x + 2 } }').unwrap();
	switch refOnly.restructure([Delete(refOnly.roots[0].children[0])], path) {
		case Err(problem): Expect.equal(problem.message, "Referenced block #a was deleted");
		case Ok(_): throw Exception("Expected dangling #a.x error");
	}
	// Invalid member syntax after `#id`.
	Expect.that(Document.parse("a { x = #b. }").isErr());
	Expect.that(Document.parse("a { x = #b..width }").isErr());
	Expect.that(Document.parse("a { x = #.width }").isErr());
}

@:test function renamingIds():Void {
	final source =
		'root { a "x" #one { to = #two label = "one" } b #two { to = [#one, #two] } c { } defaults a { to = #one } }';
	final doc = Document.parse(source).unwrap();
	final root = doc.roots[0];
	function path(block:std.document.Block):String return block.kind + "." + (block.id ?? "none");
	final swapped = doc.restructure([Identify(root.children[0], "two"), Identify(root.children[1], "one")],
		path).unwrap();
	Expect.equal(swapped.source,
		'root { a "x" #two { to = #one label = "one" } b #one { to = [#two, #one] } c { } defaults a { to = #two } }');
	Expect.equal(doc.restructure([Identify(root.children[2], "new")], path).unwrap().source,
		source.replace("c { }", "c #new { }"));
	Expect.that(doc.restructure([Identify(root.children[2], "one")], path).isErr());
	Expect.that(doc.restructure([Identify(root.children[2], "not ok")], path).isErr());
	Expect.that(swapped.restructure([Identify(root.children[2], "late")], path).isErr());
	switch doc.restructure([Delete(root.children[1])], path) {
		case Err(problem): Expect.equal(problem.message, "Referenced block #two was deleted");
		case Ok(_): throw Exception("Expected a dangling reference");
	}
}

@:test function sharedPaths():Void {
	final doc = Document.parse('r { a "x" { v=1 } a "x" { v=2 } a "y" #y { v=3 } b "z" { v=a.y.v } }').unwrap();
	final nodes = doc.roots[0].children;
	function path(block:std.document.Block):String return block.kind + "."
		+ (block.labels.length > 0 ? block.labels[0] : "_");
	Expect.equal(doc.restructure([Delete(nodes[0])], path).unwrap().roots[0].children.length, 3);
	switch doc.restructure([Rename(nodes[2], 0, "x")], path) {
		case Err(problem): Expect.equal(problem.message, "Reference to a.x would match several blocks");
		case Ok(_): throw Exception("Expected an ambiguous reference");
	}
	Expect.that(doc.restructure([Rename(nodes[0], 0, "w")], path).unwrap().source.contains("v=a.y.v"));
}

@:test function inheritedFields():Void {
	final doc =
		Document.parse('defaults space { finish = 0 height = 1 } house {
  space "A" { }
  defaults space { height = 2650mm }
  storey { defaults space { finish = 7 } space "B" { height = 3m } space "C" { } wall { } }
}')
		.unwrap();
	final house = doc.roots[0], a = house.children[0], storey = house.children[1];
	Expect.equal(house.children.length, 2);
	Expect.that(a.field("height") == null && a.inherited("height") == house.defaults[0].fields[0]);
	Expect.that(a.inherited("finish")?.expression.match(Decimal("0", "")) == true);
	final b = storey.children[0], c = storey.children[1], wall = storey.children[2];
	Expect.that(b.field("height") != null && c.inherited("height") == a.inherited("height"));
	Expect.that(c.inherited("finish") == storey.defaults[0].fields[0]);
	Expect.that(wall.inherited("height") == null && house.inherited("height") == null);
	// Neither word is reserved.
	final plain =
		Document.parse('x { defaults = 1 import = 2 defaults "a" { } import "b" { } import #c { } }').unwrap();
	Expect.that(plain.roots[0].fields.length == 2 && plain.roots[0].children.length == 3 && plain.imports.length == 0);
}

/** The expression of field x in `a { x = SOURCE }`. */
function valueOf(source:String):Expression return Document.parse('a { x = $source }').unwrap().roots[0].fields[0]
	.expression;

@:test function trailingCommas():Void {
	Expect.that(valueOf("[1, 2,]").match(Items([Decimal("1", ""), Decimal("2", "")])));
	Expect.that(valueOf("[[1,], {k = [#a,],},]").match(Items([Items([_]), Record(_)])));
	switch valueOf("{ x = 1, y = 2, }") {
		case Record(fields): Expect.equal([for (key in fields.keys()) key].join(","), "x,y");
		default: throw Exception("Expected a record");
	}
	expectProblem("a { x = [,] }", ",", 'Expected a value, found ","');
	expectProblem("a { x = [1,,] }", ",", 'Expected a value, found ","');
	expectProblem("a { x = {,} }", ",", 'Expected a name, found ","');
	expectProblem("a { x = f(1,) }", ")", 'Expected a value, found ")"');
	expectProblem("a { x = [1, }", "}", 'Expected a value, found "}"');
	expectProblem("a { x = { k = 1 m = 2 } }", "m", 'Expected "," or "}", found "m"');
}

@:test function operators():Void {
	Expect.that(valueOf("a.b + 1 < 2 * c.d").match(Binary("<", Binary("+", _, _), Binary("*", _, _))));
	Expect.that(valueOf("a.x || b.x && !c.x == d.x")
		.match(Binary("||", _, Binary("&&", _, Binary("==", Not(_), _)))));
	Expect.that(valueOf("!(a.x || b.x)").match(Not(Binary("||", _, _))));
	Expect.that(valueOf("-a.x<=-1mm").match(Binary("<=", Negative(_), Negative(_))));
	for (op in ["==", "!=", "<", "<=", ">", ">="]) {
		switch valueOf('#a $op "b"') {
			case Binary(found, Reference("a"), Text("b")): Expect.equal(found, op);
			default: throw Exception(op);
		}
	}
	expectProblem("a { x = 1 < 2 < 3 }", "<", 'Comparisons do not chain: join two with "&&"');
	expectProblem("a { x = 1 == 2 != true }", "!=", 'Comparisons do not chain: join two with "&&"');
	Expect.that(valueOf("(1 < 2) == true").match(Binary("==", Binary("<", _, _), Boolean(true))));
	expectProblem("a { x = b.c & d.e }", "&", 'Expected a field, a nested block or "}" in a, found "&"');
	expectProblem("a { x = = 1 }", "=", 'Expected a value, found "="');
}

@:test function conditionals():Void {
	Expect.that(valueOf("if (a.x > 1m) 2m else 3m").match(Conditional(Binary(">", _, _), Decimal("2", "m"),
		Decimal("3", "m"))));
	Expect.that(valueOf("if (a.x) 1 else if (b.x) 2 else 3 + 4")
		.match(Conditional(_, _, Conditional(_, _, Binary("+", _, _)))));
	Expect.that(valueOf("2 * (if (a.x) 1 else 2)").match(Binary("*", _, Conditional(_, _, _))));
	// Neither word is reserved.
	final plain = Document.parse("a { if = 1 else = 2 x = if y = if.x if { } }").unwrap().roots[0];
	Expect.equal(plain.fields.length, 4);
	Expect.that(plain.fields[3].expression.match(Path(["if", "x"])) && plain.children[0].kind == "if");
	expectProblem("a { x = if (b.c) 1 }", "}", 'Expected "else" after the first value of an "if"');
	expectProblem("a { x = if (b.c) 1 y = 2 }", "y", 'Expected "else" after the first value of an "if"');
	final source = "a { x = if (b.c) #one else [#two] }";
	Expect.equal(Document.parse(source).unwrap().references.map(use -> use.id).join(","), "one,two");
}

@:test function positions():Void {
	final doc = Document.parse('a {\r\n  "é"\n}'.replace('"é"', 'b "é" #i { x = 1 }')).unwrap();
	final block = doc.roots[0].children[0], field = block.fields[0];
	final range = field.range();
	Expect.that(range.from().line == 2 && range.from().column == 14 && range.to().column == 19);
	Expect.equal(range.describe(), "2:14");
	Expect.equal(block.idRange()?.describe() ?? "", "2:9");
	Expect.that(block.range().from().column == 3 && block.interior().from().column == 13);
}

/** The byte of `source` where `needle`, which it holds, starts: what a span of the source counts. */
function byteOffsetOf(source:String, needle:String):Int {
	var parts = source.splitOnce(needle);
	if (parts == null)
		throw 'Needle "$needle" not found';
	return parts.before.byteLength();
}
