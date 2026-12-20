import compiler.Compiler;
import compiler.Frontend;
import compiler.backend.BackendTargets;
import compiler.core.Diagnostic.CompileError;
import compiler.formatter.FormatConfig.FormatConfigTools;
import compiler.formatter.Formatter;
import compiler.ir.inspect.IrInterpreter;
import haxe.Exception;

/**
 * Verifies modern parser-desugared syntax features end-to-end:
 * 1. Constructor parameter properties (`public final x:Float`, `public private(set) var y:Float = 0`)
 * 2. Pattern-matching `is` (`if (result is Ok(value))`, `while (queue.pop() is Some(item))`)
 * 3. First-class `escaping` parameter modifier (`function register(escaping release:Void->Void)`)
 * 4. Shorthand field punning in object initializers (`LayoutStyle { width, height, padding = 8 }`)
 */
class ModernSyntaxSuiteMain {
	static function main():Void {
		testConstructorParameterProperties();
		testConstructorParameterPropertyErrors();
		testPatternMatchingIs();
		testEscapingParameterModifier();
		testObjectInitializerFieldPunning();
		testFormatting();
		Sys.println("PASS: modern syntax suite (parameter properties, pattern-matching is, escaping modifier, field punning, formatting)");
	}

	static function compileAndRun(files:Array<{path:String, source:String}>, entry:String):Dynamic {
		var c = new Compiler("stdlib");
		c.configure("modern-syntax-" + entry, "modern-syntax", BackendTargets.defines("hl"));
		for (f in files)
			c.update(f.path, f.source);
		var program = c.compile(entry).ir;
		return new IrInterpreter(program).run(entry + ".main");
	}

	static function assertEqual(label:String, actual:Dynamic, expected:Dynamic):Void {
		if (actual != expected)
			throw new Exception('$label: expected $expected, got $actual');
	}

	static function assertCompileError(label:String, source:String, expectedSubstring:String):Void {
		try {
			Frontend.compile(source);
		} catch (e:CompileError) {
			if (expectedSubstring.length > 0 && e.message.indexOf(expectedSubstring) < 0)
				throw new Exception('$label: expected error containing "$expectedSubstring", got "${e.message}"');
			return;
		}
		throw new Exception('$label: expected compile error containing "$expectedSubstring", but compiled cleanly');
	}

	static function testConstructorParameterProperties():Void {
		var source = [
			'class Base {',
			'\tpublic final id:Int;',
			'\tpublic var log:Int = 0;',
			'\tpublic function new(id:Int) {',
			'\t\tthis.id = id;',
			'\t\tthis.log = id * 10;',
			'\t}',
			'}',
			'class Point extends Base {',
			'\tpublic final sum:Int;',
			'\tpublic function new(id:Int, public final x:Int, public private(set) var y:Int = 3, private var secret:Int = 2, final ?opt:Int) {',
			'\t\tsuper(id);',
			'\t\tthis.sum = this.id + this.x + this.y + this.secret + (this.opt ?? 0);',
			'\t}',
			'\tpublic function moveY(next:Int):Void {',
			'\t\ty = next;',
			'\t}',
			'}',
			'struct Vec2 {',
			'\tpublic function new(public final x:Int, public final y:Int) {}',
			'\tpublic function dot(other:Vec2):Int return x * other.x + y * other.y;',
			'}',
			'class InternalHolder {',
			'\tpublic function new(internal final tag:Int, var count:Int = 1) {}',
			'\tpublic function total():Int return tag + count;',
			'}',
			'function main():Int {',
			'\tfinal p1 = new Point(1, 4);',
			'\tp1.moveY(7);',
			'\tfinal p2 = new Point(2, 5, 6, 8, 9);',
			'\tfinal v1 = new Vec2(3, 4);',
			'\tfinal v2 = new Vec2(2, 5);',
			'\tfinal h = new InternalHolder(10);',
			'\t// p1.sum = 1+4+3+2+0 = 10, p1.y = 7, p1.log = 10',
			'\t// p2.sum = 2+5+6+8+9 = 30',
			'\t// v1.dot(v2) = 6 + 20 = 26',
			'\t// h.total() = 11',
			'\treturn p1.sum + p1.y + p1.log + p2.sum + v1.dot(v2) + h.total();',
			'}'
		].join("\n");
		// 10 + 7 + 10 + 30 + 26 + 11 = 94
		assertEqual("constructor parameter properties", compileAndRun([{path: "Main.hx", source: source}], "Main"), 94);
	}

	static function testConstructorParameterPropertyErrors():Void {
		assertCompileError("parameter property on non-new method", [
			'class Foo {',
			'\tpublic function new() {}',
			'\tpublic function bar(public final x:Int):Int return x;',
			'}',
			'function main():Int return 0;'
		].join("\n"), "new");

		assertCompileError("parameter property on module function", [
			'function bar(final x:Int):Int return x;',
			'function main():Int return bar(1);'
		].join("\n"), "new");

		assertCompileError("private(set) on final parameter property", [
			'class Foo {',
			'\tpublic function new(public private(set) final x:Int) {}',
			'}',
			'function main():Int return 0;'
		].join("\n"), "private(set)");

		assertCompileError("missing final/var on parameter property", [
			'class Foo {',
			'\tpublic function new(public x:Int) {}',
			'}',
			'function main():Int return 0;'
		].join("\n"), "final");

		assertCompileError("external write to private(set) parameter property", [
			'class Counter {',
			'\tpublic function new(public private(set) var count:Int = 0) {}',
			'}',
			'function main():Int {',
			'\tvar c = new Counter();',
			'\tc.count = 5;',
			'\treturn c.count;',
			'}'
		].join("\n"), "");

		assertCompileError("write to final parameter property", [
			'class Point {',
			'\tpublic function new(public final x:Int) {}',
			'\tpublic function setX(v:Int):Void x = v;',
			'}',
			'function main():Int return 0;'
		].join("\n"), "");
	}

	static function testPatternMatchingIs():Void {
		var source = [
			'enum Opt<T> {',
			'\tSome(value:T);',
			'\tNone;',
			'}',
			'enum Res<T, E> {',
			'\tOk(value:T);',
			'\tErr(error:E);',
			'}',
			'enum Pair {',
			'\tTwo(a:Int, b:Int);',
			'\tEmpty;',
			'}',
			'class Queue {',
			'\tfinal items:Array<Int>;',
			'\tvar index:Int = 0;',
			'\tpublic function new(items:Array<Int>) {',
			'\t\tthis.items = items;',
			'\t}',
			'\tpublic function pop():Opt<Int> {',
			'\t\tif (index >= items.length)',
			'\t\t\treturn None;',
			'\t\tfinal v = items[index];',
			'\t\tindex++;',
			'\t\treturn Some(v);',
			'\t}',
			'}',
			'function classify(r:Res<Int, Int>):Int {',
			'\tvar out = 0;',
			'\tif (r is Ok(v))',
			'\t\tout = v * 2;',
			'\telse if (r is Err(e))',
			'\t\tout = -e;',
			'\treturn out;',
			'}',
			'function extractExpr(r:Res<Int, Int>):Int {',
			'\treturn if (r is Ok(v)) v + 10 else if (r is Err(e)) e else 0;',
			'}',
			'function main():Int {',
			'\tvar total = 0;',
			'\t// statement if with else & else if',
			'\ttotal += classify(Ok(5)); // 10',
			'\ttotal += classify(Err(3)); // -3 -> 7',
			'\t// statement if without else',
			'\tfinal single:Opt<Int> = Some(4);',
			'\tif (single is Some(n))',
			'\t\ttotal += n; // 11',
			'\t// if expression',
			'\tfinal e1 = extractExpr(Ok(7)); // 17',
			'\tfinal e2 = extractExpr(Err(2)); // 2',
			'\ttotal += e1 + e2; // 30',
			'\t// while (queue.pop() is Some(item))',
			'\tfinal q = new Queue([1, 2, 3, 4]);',
			'\twhile (q.pop() is Some(item)) {',
			'\t\ttotal += item; // +10 -> 40',
			'\t}',
			'\t// nested pattern Ok(Some(v))',
			'\tfinal nested:Res<Opt<Int>, Int> = Ok(Some(6));',
			'\tif (nested is Ok(Some(v)))',
			'\t\ttotal += v; // 46',
			'\t// wildcard & multiple payloads',
			'\tfinal pair = Pair.Two(8, 9);',
			'\tif (pair is Two(a, _))',
			'\t\ttotal += a; // 54',
			'\tif (pair is Pair.Two(x, y))',
			'\t\ttotal += x + y; // 71',
			'\t// plain type test `is` still works',
			'\tfinal dyn:Dynamic = "hello";',
			'\tif (dyn is String)',
			'\t\ttotal += 1; // 72',
			'\treturn total;',
			'}'
		].join("\n");
		assertEqual("pattern-matching is", compileAndRun([{path: "Main.hx", source: source}], "Main"), 72);
	}

	static function testEscapingParameterModifier():Void {
		var source = [
			'interface Registry {',
			'\tfunction add(escaping fn:Void->Int):Void;',
			'}',
			'class Bus implements Registry {',
			'\tvar callbacks:Array<Void->Int> = [];',
			'\tvar lastHandler:Null<Int->Int> = null;',
			'\tpublic function new() {}',
			'\tpublic function add(escaping fn:Void->Int):Void {',
			'\t\tcallbacks.push(fn);',
			'\t}',
			'\tpublic function onEvent(escaping ?handler:Int->Int):Void {',
			'\t\tlastHandler = handler;',
			'\t}',
			'\tpublic function addLegacy(@:escaping fn:Void->Int):Void {',
			'\t\tcallbacks.push(fn);',
			'\t}',
			'\tpublic function runAll(v:Int):Int {',
			'\t\tvar sum = 0;',
			'\t\tfor (cb in callbacks)',
			'\t\t\tsum += cb();',
			'\t\tif (lastHandler != null)',
			'\t\t\tsum += lastHandler(v);',
			'\t\treturn sum;',
			'\t}',
			'}',
			'function toggle(escaping:Bool):Int {',
			'\treturn escaping ? 5 : 1;',
			'}',
			'function main():Int {',
			'\tfinal bus = new Bus();',
			'\tfinal base = 10;',
			'\tbus.add(() -> base + 1);',
			'\tbus.addLegacy(() -> base + 2);',
			'\tbus.onEvent(x -> x * 2);',
			'\t// 11 + 12 + 6 + 5 + 1 = 35',
			'\treturn bus.runAll(3) + toggle(true) + toggle(false);',
			'}'
		].join("\n");
		assertEqual("escaping parameter modifier", compileAndRun([{path: "Main.hx", source: source}], "Main"), 35);

		// Verify that omitting `escaping` fails under borrowed closure semantics.
		assertCompileError("missing escaping modifier fails when storing callback", [
			'class Store {',
			'\tvar saved:Null<Void->Void> = null;',
			'\tpublic function new() {}',
			'\tpublic function keep(cb:Void->Void):Void {',
			'\t\tsaved = cb;',
			'\t}',
			'}',
			'function main():Int return 0;'
		].join("\n"), "escaping");
	}

	static function testObjectInitializerFieldPunning():Void {
		var source = [
			'struct LayoutStyle {',
			'\tpublic var width:Int = 0;',
			'\tpublic var height:Int = 0;',
			'\tpublic var padding:Int = 0;',
			'}',
			'class Box {',
			'\tpublic final tag:Int;',
			'\tpublic var extra:Int = 0;',
			'\tpublic function new(tag:Int) {',
			'\t\tthis.tag = tag;',
			'\t}',
			'}',
			'class PropCheck {',
			'\tvar _v:Int = 7;',
			'\tpublic function new() {}',
			'\tpublic var v:Int {',
			'\t\tget return _v;',
			'\t\tset(n) _v = n;',
			'\t}',
			'}',
			'function main():Int {',
			'\tfinal width = 10, height = 20;',
			'\tfinal box = LayoutStyle {width, height, padding = 8};',
			'\tfinal single = LayoutStyle {width};',
			'\tfinal trailing = new LayoutStyle {width, height,};',
			'\tfinal extra = 5;',
			'\tfinal b = Box(3) {extra};',
			'\tfinal p = new PropCheck();',
			'\tp.v = 9;',
			'\t// (10+20+8) + 10 + (10+20) + (3+5) + 9 = 38 + 10 + 30 + 8 + 9 = 95',
			'\treturn box.width + box.height + box.padding + single.width + trailing.width + trailing.height + b.tag + b.extra + p.v;',
			'}'
		].join("\n");
		assertEqual("object initializer field punning", compileAndRun([{path: "Main.hx", source: source}], "Main"), 95);
	}

	static function testFormatting():Void {
		var config = FormatConfigTools.make(4, false);
		var input = [
			'class Demo {',
			'\tpublic function new(public final x:Float, public private(set) var y:Float = 0) {}',
			'',
			'\tpublic function register(escaping release:Void->Void):Void {}',
			'',
			'\tpublic function onEvent(escaping ?handler:Int->Void):Void {}',
			'',
			'\tpublic function toggle(escaping:Bool):Int {',
			'\t\treturn escaping ? 1 : 2;',
			'\t}',
			'',
			'\tpublic function run(result:Dynamic, queue:Dynamic):Int {',
			'\t\tif (result is Ok(value)) {',
			'\t\t\treturn value;',
			'\t\t} else if (result is Err(e)) {',
			'\t\t\treturn e;',
			'\t\t}',
			'\t\twhile (queue.pop() is Some(item)) {',
			'\t\t\tfinal width = item;',
			'\t\t\tfinal height = item;',
			'\t\t\tfinal box = LayoutStyle {width, height, padding = 8};',
			'\t\t\treturn box.width;',
			'\t\t}',
			'\t\treturn 0;',
			'\t}',
			'}',
			''
		].join("\n");
		var first = Formatter.format(input, config);
		if (first == null)
			throw new Exception("Formatter.format returned null on modern syntax");
		var second = Formatter.format(first, config);
		if (first != second)
			throw new Exception('Formatter is not idempotent on modern syntax:\n--- first ---\n$first\n--- second ---\n$second');
		if (first.indexOf("escaping ?handler:Int->Void") < 0)
			throw new Exception('Formatter corrupted `escaping ?handler:Int->Void`:\n$first');
		if (first.indexOf("return escaping ? 1 : 2;") < 0)
			throw new Exception('Formatter corrupted ternary `escaping ? 1 : 2`:\n$first');
		if (first.indexOf("public private(set) var y:Float = 0") < 0)
			throw new Exception('Formatter corrupted constructor parameter property:\n$first');
		if (first.indexOf("LayoutStyle {width, height, padding = 8}") < 0)
			throw new Exception('Formatter corrupted object initializer field punning:\n$first');
		if (first.indexOf("if (result is Ok(value))") < 0 || first.indexOf("while (queue.pop() is Some(item))") < 0)
			throw new Exception('Formatter corrupted pattern-matching `is`:\n$first');
	}
}
