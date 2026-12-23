import std.document.Document;
import std.test.Expect;

@:test function architecture():Void {
  final source = Embed.text("../../examples/house.hxd");
  final doc = Document.parse(source).unwrap();
  Expect.equal(doc.roots[0].children.length, 2);
  final field = doc.roots[0].children[1].fields[0];
  Expect.that(field.expression.match(Binary("-", Path(_), Path(_))));
}

@:test function sky():Void {
  final source = Embed.text("sky.bt");
  final doc = Document.parse(source).unwrap();
  final root = doc.roots[0];
  Expect.that(doc.byId("57b5463d62161253") == root.children[1]);
  final haze = root.children[0].fields[0];
  final changed = doc.edit([{field: haze, text: "0.25"}]).unwrap();
  Expect.equal(changed.source, source.replace("0.15", "0.25"));
  Expect.that(changed.edit([{field: haze, text: "0.4"}]).isErr());
  Expect.equal(doc.source, source);
}

@:test function edits():Void {
  final source = 'room "João 🌙" #abc { /* π */ a = 1mm // first\r\n b = (2 * 4) }';
  final doc = Document.parse(source).unwrap();
  final a = doc.roots[0].fields[0];
  final b = doc.roots[0].fields[1];
  final result = doc.edit([{field: b, text: "2mm"}, {field: a, text: "1000mm"}]).unwrap();
  Expect.equal(result.source, source.replace("1mm", "1000mm").replace("(2 * 4)", "2mm"));
  Expect.that(doc.edit([{field: a, text: "1"}, {field: b, text: "4 other = 3"}]).isErr());
  Expect.that(doc.edit([{field: a, text: "1"}, {field: a, text: "2"}]).isErr());
  Expect.that(doc.edit([{field: a, text: "1 // hide"}]).isErr());
  Expect.equal(doc.source, source);
}

@:test function precedence():Void {
  final fields =
    Document.parse('X { x = 1 + 2 * -3 y = (2 - 1) / 4 z = [null, true, "x"] }').unwrap().roots[0].fields;
  Expect.that(fields[0].expression.match(Binary("+", _, Binary("*", _, Negative(_)))));
  Expect.that(fields[1].expression.match(Binary("/", Binary("-", _, _), _)));
  Expect.that(fields[2].expression.match(Items(_)));
}

@:test function invalid():Void {
  for (input in [
    "",
    "A{",
    "A #ABC {}",
    "A #a {} B #a {}",
    "A { x=1 x=2 }",
    "A { x = 1 + }",
    "A { x = [1 2] }",
    "A { x = a. }",
    "A { x = 3. }",
    "A { x = 1 } /*",
    'A "unfinished',
    'A { x="a"y=4 }'
  ])
    Expect.that(Document.parse(input).isErr(), input);
  var nested = "1";
  for (_ in 0...70) nested = "(" + nested + ")";
  Expect.that(Document.parse("A { x = " + nested + " }").isErr());
}

@:test function diagnostic():Void {
  switch Document.parse('A "é" { x = }') {
    case Err(problem): Expect.equal(problem.offset, 13);
    case Ok(_): throw Exception("Expected a missing expression");
  }
}

@:test function exactSource():Void {
  final source = 'A "one" #a { x = 1.20mm /* keep */ y = 1/3 } B "one" #b {}';
  final doc = Document.parse(source).unwrap();
  final x = doc.roots[0].fields[0];
  Expect.that(x.expression.match(Decimal("1.20", "mm")));
  Expect.equal(doc.edit([{field: x, text: "2mm"}]).unwrap().source, source.replace("1.20mm", "2mm"));
  Expect.that(doc.edit([{field: Document.parse(source).unwrap().roots[0].fields[0], text: "3mm"}]).isErr());
}

@:test function scientificNotation():Void {
  final fields = Document.parse("X { a=1e-12 b=2.3E+4mm c=3eV }").unwrap().roots[0].fields;
  Expect.that(fields[0].expression.match(Decimal("1e-12", "")));
  Expect.that(fields[1].expression.match(Decimal("2.3E+4", "mm")));
  Expect.that(fields[2].expression.match(Decimal("3", "eV")));
  Expect.that(Document.parse("X { x=1e+ }").isErr());
}

@:test function structuralSwaps():Void {
  final source =
    'R "🌙" { a "left" #1 { x=1 } a "right" #2 { x=2 } data=[{left="a.left.x",x=f(a.left.x,a.right.x)}] // a.left.x\r\n}';
  final doc = Document.parse(source).unwrap();
  final root = doc.roots[0];
  final left = root.children[0];
  final right = root.children[1];
  final swapped = doc.restructure([
    Rename(left, 0, "right"),
    Rename(right, 0, "left"),
    Insert(root, 'a "new" #3 { x=a.right.x }')
  ],
    b -> b.kind + "." + b.labels[0]).unwrap();
  Expect.equal(swapped.source,
    'R "🌙" { a "right" #1 { x=1 } a "left" #2 { x=2 } data=[{left="a.left.x",x=f(a.right.x,a.left.x)}] // a.left.x\r\n  a "new" #3 { x=a.right.x }\r\n}');
  Expect.that(swapped.byId("1") == swapped.roots[0].children[0]);
  Expect.that(doc.restructure([Rename(left, 0, "invalid path")], b -> b.kind + "." + b.labels[0]).isErr());
}

@:test function structuralRanges():Void {
  final text = 'R {\r\n\tgroup "π" "v" #b {\r\n\t\tleaf #a {}\r\n\t}\r\n}';
  final doc = Document.parse(text).unwrap();
  final parent = doc.roots[0].children[0];
  final leaf = parent.children[0];
  final changed = doc.restructure([
    Rename(parent, 1, 'x "quoted"'),
    Delete(leaf),
    Insert(parent, 'leaf #c {}'),
    Insert(parent, 'leaf #d {}')
  ], b -> b.id ?? "root").unwrap();
  final node = changed.roots[0].children[0];
  Expect.equal(node.labels[1], 'x "quoted"');
  Expect.that(changed.source.find('\r\n\t\tleaf #c {}\r\n\t\tleaf #d {}\r\n') != null);
  Expect.that(changed.byId("a") == null && changed.byId("b") == node);
  Expect.that(doc.restructure([Insert(parent, "a {} b {}")], b -> b.kind).isErr());
  Expect.that(doc.restructure([Insert(parent, "a {} //")], b -> b.kind).isErr());
  Expect.that(doc.restructure([Insert(parent, "a { k #a {} }")], b -> b.kind).isErr());
  Expect.that(doc.restructure([Delete(parent), Insert(parent, "a {}")], b -> b.kind).isErr());
  Expect.that(doc.restructure([Delete(parent), Delete(leaf)], b -> b.kind).isErr());
  Expect.that(doc.restructure([Delete(doc.roots[0])], b -> b.kind).isErr());
  Expect.that(doc.restructure([Rename(parent, 2, "bad")], b -> b.kind).isErr());
  Expect.that(doc.restructure([Delete(parent), Rename(parent, 0, "bad")], b -> b.kind).isErr());
  Expect.equal(doc.source, text);
}

@:test function formattingAndDiagnostics():Void {
  final source = '  A {\r\n\tB "🌙" {\r\nx = 2 /* keep */ + 3 // note\r\n}\r\n  }';
  final formatted = Document.parse(source).unwrap().format().unwrap();
  Expect.equal(formatted.source, 'A {\r\n  B "🌙" {\r\n    x = 2 /* keep */ + 3 // note\r\n  }\r\n}');
  Expect.equal(formatted.format().unwrap().source, formatted.source);
  final invalid = 'A {\r\n  x = "🌙" + }';
  switch Document.parse(invalid) {
    case Err(problem): Expect.that(problem.describe(invalid).startsWith("Line 2, column 13 "));
    case Ok(_): throw Exception("Expected incomplete expression");
  }
}

@:test function transferSubtree():Void {
  final payload = 'item #c { name="façade" /* } */\r\n    nested #d { x=2 } }';
  final doc = Document.parse('root #f { a #a { ' + payload + ' } b #b { x=item.c.name } }').unwrap();
  final a = doc.roots[0].children[0], b = doc.roots[0].children[1], item = a.children[0];
  function path(block:std.document.Block):String return block.kind + "." + block.id;
  final moved = doc.restructure([Move(item, b)], path).unwrap();
  Expect.that(moved.source.contains(payload) && moved.source.contains("x=item.c.name"));
  Expect.equal(moved.roots[0].children[0].children.length, 0);
  Expect.that(moved.roots[0].children[1].children[0] == moved.byId("c"));
  Expect.that(doc.restructure([Delete(a), Move(item, b)], path).unwrap().source.contains(payload));
  Expect.that(doc.restructure([Move(item, b), Delete(a)], path).unwrap().source.contains(payload));
  Expect.that(doc.restructure([Move(item, item.children[0])], path).isErr());
  Expect.that(doc.restructure([Move(item, b), Move(item, b)], path).isErr());
  Expect.that(doc.restructure([Move(item, b), Delete(b)], path).isErr());
  Expect.that(doc.restructure([Move(item, b), Delete(item.children[0])], path).isErr());
  Expect.that(moved.restructure([Move(item, b)], path).isErr());
  Expect.that(doc.source.contains(payload));
}

@:test function setField():Void {
  final source = 'X "João" #a {\r\n  size /* note */ = 3mm\r\n}';
  final doc = Document.parse(source).unwrap();
  final root = doc.roots[0];
  final added = doc.setField(root, "color", '"red"').unwrap();
  Expect.equal(added.source, source.replace("}", '  color = "red"\r\n}'));
  Expect.that(added.setField(root, "color", "1").isErr());
  Expect.that(added.setField(added.roots[0], "color", "2", "size").isErr());
  Expect.that(doc.setField(root, "bad key", "1").isErr());
  Expect.that(doc.setField(root, "color", "1 x = 2").isErr());
  Expect.that(doc.setField(root, "color", "1", "unknown").isErr());
  final next = doc.setField(root, "type", '"wide"', "size").unwrap();
  Expect.equal(next.source, source.replace("size", "type").replace("3mm", '"wide"'));
  final inlineDoc = Document.parse("X #a {}").unwrap();
  Expect.equal(inlineDoc.setField(inlineDoc.roots[0], "size", "1").unwrap().source, "X #a { size = 1 }");
}

@:test function removeAssignment():Void {
  final doc = Document.parse('room "Café" { width = 2m // keep\n depth = 1m }').unwrap();
  final field = doc.roots[0].fields[0];
  final next = doc.removeField(field).unwrap();
  Expect.equal(next.source, 'room "Café" {  // keep\n depth = 1m }');
  Expect.that(next.removeField(field).isErr());
}

@:test function swapSiblings():Void {
  final a = 'part "João" #a { detail #c {} } // α';
  final b = '// β\r\n  part "Two" #b {}';
  final source = 'root {\r\n  $a\r\n\r\n  $b\r\n}';
  final doc = Document.parse(source).unwrap();
  final children = doc.roots[0].children;
  final next = doc.swapSiblings(children[1], children[0]).unwrap();
  Expect.equal(next.source, 'root {\r\n  $b\r\n\r\n  $a\r\n}');
  Expect.that(next.swapSiblings(children[0], children[1]).isErr());
  Expect.that(doc.swapSiblings(children[0].children[0], children[1]).isErr());
  final sameLine = Document.parse('root { a {} // note\n b {} c {}\n}').unwrap();
  final nodes = sameLine.roots[0].children;
  Expect.that(sameLine.swapSiblings(nodes[0], nodes[1]).isErr());
}

@:test function reorderSiblings():Void {
  final doc = Document.parse("root { a {} fixed {} b {} c {} }").unwrap();
  final n = doc.roots[0].children;
  Expect.equal(doc.reorderSiblings([n[3], n[0], n[2]]).unwrap().source, "root { c {} fixed {} a {} b {} }");
  Expect.that(doc.reorderSiblings([n[0], n[1], n[0]]).isErr());
}
