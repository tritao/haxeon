import compiler.Compiler;
import compiler.Frontend;
import compiler.backend.BackendTargets;
import compiler.core.Diagnostic.CompileError;
import compiler.formatter.FormatConfig.FormatConfigTools;
import compiler.formatter.Formatter;
import compiler.ir.inspect.IrInterpreter;
import haxe.Exception;

/**
 * Verifies optional `new` construction syntax (`Point(1, 2)`, `geom.Point(1, 2)`, `Box<Int>(42)`, `Map<String, Int>()`,
 * `LayoutStyle { width = 10 }`, `Box<Int> { value = 7 }`) through parsing, typing, IR execution, error diagnostics,
 * non-ambiguity checks, and formatter round-trip/idempotency.
 */
class OptionalNewMain {
	static function main():Void {
		testClassStructAbstract();
		testQualifiedAndImported();
		testGenericsAndCollections();
		testCollectionTypedefs();
		testInitializerBlocks();
		testNestedUiTree();
		testNonAmbiguity();
		testEnumAbstractShadowing();
		testSamePackageSiblingLoading();
		testPatternLoadsNoModule();
		testErrors();
		testFormatting();
		Sys.println("PASS: optional `new` construction syntax (classes, structs, abstracts, generics, initializers, errors, formatting)");
	}

	static function compileAndRun(files:Array<{path:String, source:String}>, entry:String):Dynamic {
		var c = new Compiler("stdlib");
		c.configure("optional-new-" + entry, "optional-new", BackendTargets.defines("hl"));
		for (f in files)
			c.update(f.path, f.source);
		var program = c.compile(entry).ir;
		return new IrInterpreter(program).run(entry + ".main");
	}

	static function assertEqual(label:String, actual:Dynamic, expected:Dynamic):Void {
		if (actual != expected)
			throw new Exception('$label: expected $expected, got $actual');
	}

	static function testClassStructAbstract():Void {
		var source = [
			'class Point {',
			'\tpublic final x:Int;',
			'\tpublic final y:Int;',
			'\tpublic function new(x:Int, y:Int) {',
			'\t\tthis.x = x;',
			'\t\tthis.y = y;',
			'\t}',
			'\tpublic function sum():Int return x + y;',
			'}',
			'struct Vec2 {',
			'\tpublic final x:Int;',
			'\tpublic final y:Int;',
			'}',
			'abstract Meters(Int) {',
			'\tpublic function new(v:Int) this = v;',
			'\tpublic function raw():Int return this;',
			'}',
			'typedef PtAlias = Point;',
			'function main():Int {',
			'\tvar p1 = Point(1, 2);',
			'\tvar p2 = new Point(3, 4);',
			'\tvar v = Vec2(5, 6);',
			'\tvar m = Meters(7);',
			'\tvar a = PtAlias(8, 9);',
			'\treturn p1.sum() + p2.sum() + v.x + v.y + m.raw() + a.sum();',
			'}'
		].join("\n");
		// (1+2) + (3+4) + 5 + 6 + 7 + (8+9) = 3 + 7 + 11 + 7 + 17 = 45
		assertEqual("class/struct/abstract/alias optional new",
			compileAndRun([{path: "Main.hx", source: source}], "Main"),
			45);
	}

	static function testQualifiedAndImported():Void {
		var pointFile = [
			'package geom;',
			'class Point {',
			'\tpublic final x:Int;',
			'\tpublic final y:Int;',
			'\tpublic function new(x:Int, y:Int) {',
			'\t\tthis.x = x;',
			'\t\tthis.y = y;',
			'\t}',
			'}'
		].join("\n");
		var boxFile = [
			'package geom;',
			'class Box<T> {',
			'\tpublic var value:T;',
			'\tpublic function new(value:T) this.value = value;',
			'}'
		].join("\n");
		var styleFile = [
			'package haxeon.ui;',
			'struct LayoutStyle {',
			'\tpublic var width:Int = 0;',
			'\tpublic var padding:Int = 0;',
			'}'
		].join("\n");
		var mainFile = [
			'import geom.Point;',
			'function main():Int {',
			'\tvar p1 = Point(2, 3);',
			'\tvar p2 = geom.Point(4, 5);',
			'\tvar b = geom.Box<Int>(10);',
			'\tvar s = haxeon.ui.LayoutStyle {width = 12, padding = 6};',
			'\treturn p1.x + p1.y + p2.x + p2.y + b.value + s.width + s.padding;',
			'}'
		].join("\n");
		// 2+3 + 4+5 + 10 + 12 + 6 = 42
		assertEqual("qualified and imported optional new", compileAndRun([
			{path: "geom/Point.hx", source: pointFile},
			{path: "geom/Box.hx", source: boxFile},
			{path: "haxeon/ui/LayoutStyle.hx", source: styleFile},
			{path: "Main.hx", source: mainFile}
		], "Main"), 42);
	}

	static function testGenericsAndCollections():Void {
		var source = [
			'class Box<T> {',
			'\tpublic var value:T;',
			'\tpublic function new(value:T) this.value = value;',
			'}',
			'struct Pair<A, B> {',
			'\tpublic final first:A;',
			'\tpublic final second:B;',
			'}',
			'abstract Wrap<T>(T) {',
			'\tpublic function new(v:T) this = v;',
			'\tpublic function unwrap():T return this;',
			'}',
			'function main():Int {',
			'\tvar b1 = Box<Int>(42);',
			'\tvar b2 = Box(8);',
			'\tvar pair = Pair<Int, String>(5, "ok");',
			'\tvar pairInferred = Pair(3, 4);',
			'\tvar w = Wrap<Int>(6);',
			'\tvar m = Map<String, Int>();',
			'\tm.set("k", 11);',
			'\tvar m2:Map<String, Int> = Map();',
			'\tm2.set("a", 2);',
			'\tvar arr = Array<Int>();',
			'\tarr.push(9);',
			'\tvar arrSized = Array<Int>(3);',
			'\treturn b1.value + b2.value + pair.first + pairInferred.first + pairInferred.second + w.unwrap() + (m.get("k") ?? 0) + (m2.get("a") ?? 0) + arr[0] + arrSized.length;',
			'}'
		].join("\n");
		// 42 + 8 + 5 + 3 + 4 + 6 + 11 + 2 + 9 + 3 = 93
		assertEqual("generics and collections optional new", compileAndRun([{path: "Main.hx", source: source}], "Main"),
			93);
	}

	/** `new` through a typedef to `Array` or `Map` makes an empty collection, as `new` of the target does. */
	static function testCollectionTypedefs():Void {
		var source = [
			'typedef Ints = Array<Int>;',
			'typedef Counts = Map<String, Int>;',
			'typedef Items<T> = Array<T>;',
			'function main():Int {',
			'\tvar ints = new Ints();',
			'\tints.push(30);',
			'\tvar counts = Counts();',
			'\tcounts.set("k", 10);',
			'\tvar items:Items<Int> = new Items();',
			'\titems.push(2);',
			'\tvar sized = new Items<String>();',
			'\treturn ints[0] + (counts.get("k") ?? 0) + items[0] + sized.length;',
			'}'
		].join("\n");
		assertEqual("collection typedef construction", compileAndRun([{path: "Main.hx", source: source}], "Main"), 42);
	}

	static function testInitializerBlocks():Void {
		var source = [
			'struct LayoutStyle {',
			'\tpublic var width:Int = 1;',
			'\tpublic var height:Int = 2;',
			'}',
			'class Box<T> {',
			'\tpublic var value:T;',
			'\tpublic var extra:Int = 0;',
			'\tpublic function new(?value:T) {',
			'\t\tif (value != null) this.value = value;',
			'\t}',
			'}',
			'class Point3 {',
			'\tpublic final x:Int;',
			'\tpublic final y:Int;',
			'\tpublic var z:Int = 0;',
			'\tpublic function new(x:Int, y:Int) {',
			'\t\tthis.x = x;',
			'\t\tthis.y = y;',
			'\t}',
			'}',
			'function main():Int {',
			'\tvar s = LayoutStyle {width = 10, height = 20};',
			'\tvar empty = LayoutStyle {};',
			'\tvar b = Box<Int> {value = 7};',
			'\tvar b2 = Box<Int>(3) {extra = 4};',
			'\tvar b3:Box<Int> = Box {value = 9};',
			'\tvar p = Point3(1, 2) {z = 5};',
			'\treturn s.width + s.height + empty.width + empty.height + b.value + b2.value + b2.extra + b3.value + p.x + p.y + p.z;',
			'}'
		].join("\n");
		// 10 + 20 + 1 + 2 + 7 + 3 + 4 + 9 + 1 + 2 + 5 = 64
		assertEqual("initializer blocks optional new", compileAndRun([{path: "Main.hx", source: source}], "Main"), 64);
	}

	static function testNestedUiTree():Void {
		var source = [
			'interface Node {',
			'\tfunction score():Int;',
			'}',
			'struct LayoutStyle {',
			'\tpublic var padding:Int = 0;',
			'\tpublic var gap:Int = 0;',
			'}',
			'class Text implements Node {',
			'\tfinal label:String;',
			'\tpublic function new(label:String) this.label = label;',
			'\tpublic function score():Int return label.byteLength();',
			'}',
			'class Button implements Node {',
			'\tfinal label:String;',
			'\tpublic function new(label:String) this.label = label;',
			'\tpublic function score():Int return label.byteLength() * 10;',
			'}',
			'class Row implements Node {',
			'\tfinal children:Array<Node>;',
			'\tpublic function new(children:Array<Node>) this.children = children;',
			'\tpublic function score():Int {',
			'\t\tvar total = 0;',
			'\t\tfor (c in children) total += c.score();',
			'\t\treturn total;',
			'\t}',
			'}',
			'class Column implements Node {',
			'\tfinal children:Array<Node>;',
			'\tfinal style:LayoutStyle;',
			'\tpublic function new(children:Array<Node>, style:LayoutStyle) {',
			'\t\tthis.children = children;',
			'\t\tthis.style = style;',
			'\t}',
			'\tpublic function score():Int {',
			'\t\tvar total = style.padding + style.gap;',
			'\t\tfor (c in children) total += c.score();',
			'\t\treturn total;',
			'\t}',
			'}',
			'function main():Int {',
			'\tvar tree = Column([Row([Text("hi"), Button("ok")])], LayoutStyle {padding = 8, gap = 4});',
			'\treturn tree.score();',
			'}'
		].join("\n");
		// padding(8) + gap(4) + Text("hi")(2) + Button("ok")(20) = 34
		assertEqual("nested UI tree", compileAndRun([{path: "Main.hx", source: source}], "Main"), 34);
	}

	static function testNonAmbiguity():Void {
		var source = [
			'enum Option<T> {',
			'\tSome(v:T);',
			'\tNone;',
			'}',
			'enum Color {',
			'\tRed;',
			'\tBlue;',
			'}',
			'class Point {',
			'\tpublic static final MAX:Int = 5;',
			'\tpublic var x:Int = 0;',
			'\tpublic function new(?x:Int) {',
			'\t\tif (x != null) this.x = x;',
			'\t}',
			'\tpublic static function zero():Point return Point(0);',
			'}',
			'function main():Int {',
			'\tvar c:Color = Color.Red;',
			'\tvar swStmt = 0;',
			'\tswitch c {',
			'\t\tcase Red: swStmt = 1;',
			'\t\tcase Blue: swStmt = 2;',
			'\t}',
			'\tvar swExpr = switch Color.Blue {',
			'\t\tcase Red: 10;',
			'\t\tcase Blue: 20;',
			'\t};',
			'\tvar swParen = switch (Point {x = 3}.x) {',
			'\t\tcase 3: 30;',
			'\t\tdefault: 0;',
			'\t};',
			'\tvar MAX = 5;',
			'\tvar b = 10;',
			'\tvar cNum = 20;',
			'\tvar d = 1;',
			'\tvar cmp = (MAX < b && cNum > d) ? 1 : 0;',
			'\tvar cls:Class<Point> = Point;',
			'\tvar clsOk = cls == Point ? 1 : 0;',
			'\tvar z = Point.zero();',
			'\tvar opt1 = Some(7);',
			'\tvar opt2 = Option.Some(8);',
			'\tvar optSum = switch [opt1, opt2] {',
			'\t\tcase [Some(a), Some(b)]: a + b;',
			'\t\tdefault: 0;',
			'\t};',
			'\treturn swStmt + swExpr + swParen + cmp + clsOk + z.x + optSum;',
			'}'
		].join("\n");
		// 1 + 20 + 30 + 1 + 1 + 0 + 15 = 68
		assertEqual("non-ambiguity checks", compileAndRun([{path: "Main.hx", source: source}], "Main"), 68);
	}

	static function testEnumAbstractShadowing():Void {
		var statusFile = [
			'package native;',
			'enum abstract EventKind(Int) from Int to Int {',
			'\tvar HttpProgress = 1;',
			'\tvar Exception = 7;',
			'}'
		].join("\n");
		var progressFile = [
			'package app;',
			'class HttpProgress {',
			'\tpublic final downloaded:Int;',
			'\tpublic final total:Int;',
			'\tpublic function new(downloaded:Int, total:Int) {',
			'\t\tthis.downloaded = downloaded;',
			'\t\tthis.total = total;',
			'\t}',
			'}'
		].join("\n");
		var mainFile = [
			'package app;',
			'import native.EventKind;',
			'function makeError(flag:Bool):Null<Exception> {',
			'\treturn flag ? Exception("boom") : null;',
			'}',
			'function main():Int {',
			'\tvar k:EventKind = HttpProgress;',
			'\tvar p = HttpProgress(3, 4);',
			'\tvar err = makeError(false);',
			'\tvar code:Int = k;',
			'\treturn code + p.downloaded + p.total + (err == null ? 1 : 0);',
			'}'
		].join("\n");
		// 1 + 3 + 4 + 1 = 9
		assertEqual("enum abstract value does not shadow optional-new constructor", compileAndRun([
			{path: "native/EventKind.hx", source: statusFile},
			{path: "app/HttpProgress.hx", source: progressFile},
			{path: "app/Main.hx", source: mainFile}
		], "app.Main"), 9);
		expectError("qualified enum abstract value is not callable",
			'enum abstract Status(Int) { var Exception = 7; } function main():Int { var e = Status.Exception("x"); return 0; }',
			'Abstract<Status> has no field Exception');
	}

	static function testSamePackageSiblingLoading():Void {
		var helperFile = [
			'package widgets;',
			'class DragController {',
			'\tpublic final step:Int;',
			'\tpublic function new(step:Int = 5) this.step = step;',
			'\tpublic function compute(fn:Int->Int):Int return fn(step);',
			'}'
		].join("\n");
		var badgeFile = [
			'package widgets;',
			'class CountBadge {',
			'\tpublic final count:Int;',
			'\tpublic function new(count:Int) this.count = count;',
			'}'
		].join("\n");
		var mainFile = [
			'package widgets;',
			'class Panel {',
			'\tfinal drag = DragController();',
			'\tpublic function new() {}',
			'\tpublic function score():Int {',
			'\t\tvar badge = CountBadge(7);',
			'\t\treturn drag.compute(delta -> delta * 2) + badge.count;',
			'\t}',
			'}',
			'function main():Int {',
			'\treturn Panel().score();',
			'}'
		].join("\n");
		// (5 * 2) + 7 = 17
		assertEqual("unqualified optional-new loads same-package sibling modules", compileAndRun([
			{path: "widgets/DragController.hx", source: helperFile},
			{path: "widgets/CountBadge.hx", source: badgeFile},
			{path: "widgets/Main.hx", source: mainFile}
		], "widgets.Main"), 17);
	}

	/** A constructor pattern matches by the subject's type and constructs nothing, so a module of its name stays unloaded. */
	static function testPatternLoadsNoModule():Void {
		var kindFile = [
			'package kinds;',
			'enum Kind {',
			'\tLeaf(value:Int);',
			'\tEmpty;',
			'}'
		].join("\n");
		var leafFile = [
			'class Leaf {',
			'\tpublic static function broken():Int return NotDeclared.anywhere();',
			'}'
		].join("\n");
		var mainFile = [
			'package app;',
			'function kind():kinds.Kind return kinds.Kind.Leaf(4);',
			'function main():Int {',
			'\treturn switch kind() {',
			'\t\tcase Leaf(value): value;',
			'\t\tcase Empty: 0;',
			'\t};',
			'}'
		].join("\n");
		assertEqual("a constructor pattern loads no module of its name", compileAndRun([
			{path: "kinds/Kind.hx", source: kindFile},
			{path: "Leaf.hx", source: leafFile},
			{path: "app/Main.hx", source: mainFile}
		], "app.Main"), 4);
	}

	static function testErrors():Void {
		expectError("private constructor rejected outside class",
			'class Secret { private function new() {} } function main():Int { var s = Secret(); return 0; }',
			"Cannot access private");
		expectError("interface cannot be constructed",
			'interface MyInterface { function run():Void; } function main():Int { var x = MyInterface(); return 0; }',
			'Cannot construct interface "MyInterface"');
		expectError("abstract class cannot be constructed",
			'abstract class Base { public function new() {} } function main():Int { var b = Base(); return 0; }',
			'Class "Base" is abstract');
		expectError("class with no constructor rejected",
			'class NoCtor {} function main():Int { var n = NoCtor(); return 0; }',
			'Class "NoCtor" does not have a constructor');
	}

	static function expectError(label:String, source:String, expectedSubstring:String):Void {
		try {
			Frontend.compile(source);
		} catch (error:CompileError) {
			if (!error.diagnostic.message.contains(expectedSubstring))
				throw new Exception('$label: expected substring "$expectedSubstring", got ${error.diagnostic.format()}');
			return;
		}
		throw new Exception('$label: expected compile error containing "$expectedSubstring"');
	}

	static function testFormatting():Void {
		var config = FormatConfigTools.make(4, false);
		var input = [
			'abstract Id(Int) {}',
			'class Demo {',
			'\tfunction run():Void {',
			'\t\tvar p = Point(1, 2);',
			'\t\tvar q = geom.Point(3, 4);',
			'\t\tvar b = Box<Int>(42);',
			'\t\tvar m = Map<String, Int>();',
			'\t\tvar s = LayoutStyle {width = 10, height = 20};',
			'\t\tvar g = Box<Int> {value = 7};',
			'\t\tvar u = haxeon.ui.LayoutStyle {width = 10};',
			'\t}',
			'}',
			''
		].join("\n");
		var first = Formatter.format(input, config);
		if (first == null)
			throw new Exception("Formatter.format returned null for optional new syntax");
		if (first != input)
			throw new Exception('Formatter.format changed already-formatted optional new syntax:\n--- got ---\n$first\n--- want ---\n$input');
		var second = Formatter.format(first, config);
		if (second != first)
			throw new Exception('Formatter.format was not idempotent:\n$second');

		var messy =
			'class Demo { function run():Void { var b = Box < Int > ( 42 ); var s = LayoutStyle{width=10,height=20}; } }\n';
		var formatted = Formatter.format(messy, config);
		if (formatted == null)
			throw new Exception("Formatter.format returned null for messy optional new syntax");
		if (!formatted.contains("Box<Int>(42)"))
			throw new Exception('Expected normalized generic construction in:\n$formatted');
		if (!formatted.contains("LayoutStyle {width = 10, height = 20}"))
			throw new Exception('Expected normalized initializer block in:\n$formatted');
		if (Formatter.format(formatted, config) != formatted)
			throw new Exception('Formatter.format was not idempotent on messy input:\n$formatted');
	}
}
