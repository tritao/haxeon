import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;
import compiler.formatter.FormatConfig.FormatConfigTools;
import compiler.formatter.Formatter;
import compiler.ir.inspect.IrInterpreter;
import haxe.Exception;

/**
 * Verifies modern property syntax (`var x:T { get ...; set(v) ... }`, interface `{ get; set; }`, and `private(set) var`)
 * through parsing, typing, IR lowering, error diagnostics, and formatting round-trip.
 */
class ModernPropertyMain {
	static function main():Void {
		testComputedGetters();
		testReadWriteProperties();
		testBackingFieldProperties();
		testPrivateSet();
		testInterfaceProperties();
		testErrors();
		testFormatting();
		Sys.println("PASS: modern property syntax (get/set blocks, backing fields, private(set), interfaces, errors, formatting)");
	}

	static function testComputedGetters():Void {
		// Expression body, block body, inline get, field-level inline, static property.
		Frontend.compile([
			'class Path {',
			'\tfinal steps:Array<Int>;',
			'\tpublic static var _defaultScale:Int = 2;',
			'\tpublic static var defaultScale:Int {',
			'\t\tget return _defaultScale;',
			'\t}',
			'\tpublic function new(steps:Array<Int>) {',
			'\t\tthis.steps = steps;',
			'\t}',
			'\tpublic var length:Int {',
			'\t\tget return steps.length;',
			'\t}',
			'\tpublic var doubled:Int {',
			'\t\tinline get return steps.length * defaultScale;',
			'\t}',
			'\tpublic inline var tripled:Int {',
			'\t\tget {',
			'\t\t\tvar n = steps.length;',
			'\t\t\treturn n * 3;',
			'\t\t}',
			'\t}',
			'}',
			'function main():Int {',
			'\tvar p = new Path([1, 2, 3]);',
			'\treturn p.length + p.doubled + p.tripled + Path.defaultScale;',
			'}'
		].join("\n"));
	}

	static function testReadWriteProperties():Void {
		// Generic class, inline get, block set with implicit return, explicit return, single-expression set,
		// default parameter name `value`, set-only property, static read/write property.
		Frontend.compile([
			'class Box<T> {',
			'\tvar current:T;',
			'\tpublic var changes:Int = 0;',
			'\tpublic function new(initial:T) {',
			'\t\tcurrent = initial;',
			'\t}',
			'\tpublic var value:T {',
			'\t\tinline get return current;',
			'\t\tset(v) {',
			'\t\t\tcurrent = v;',
			'\t\t\tchanges++;',
			'\t\t}',
			'\t}',
			'}',
			'class Meter {',
			'\tvar _level:Int = 0;',
			'\tvar _lastSink:Int = 0;',
			'\tstatic var _global:Int = 1;',
			'\tpublic function new() {}',
			'\tpublic var level:Int {',
			'\t\tget return _level;',
			'\t\tinline set(v) _level = v;',
			'\t}',
			'\tpublic var clamped:Int {',
			'\t\tget return _level;',
			'\t\tset {',
			'\t\t\t_level = value < 0 ? 0 : value;',
			'\t\t}',
			'\t}',
			'\tpublic var explicit:Int {',
			'\t\tget return _level;',
			'\t\tset(v) {',
			'\t\t\t_level = v + 1;',
			'\t\t\treturn _level;',
			'\t\t}',
			'\t}',
			'\tpublic var sink:Int {',
			'\t\tset(v) {',
			'\t\t\t_lastSink = v;',
			'\t\t}',
			'\t}',
			'\tpublic static var global:Int {',
			'\t\tget return _global;',
			'\t\tset(v) _global = v;',
			'\t}',
			'}',
			'function main():Int {',
			'\tvar box = new Box<Int>(10);',
			'\tbox.value = 20;',
			'\tvar m = new Meter();',
			'\tm.level = 5;',
			'\tm.clamped = -3;',
			'\tvar res = (m.explicit = 4);',
			'\tm.sink = 9;',
			'\tMeter.global = 7;',
			'\treturn box.value + box.changes + m.level + res + Meter.global;',
			'}'
		].join("\n"));
	}

	static function testBackingFieldProperties():Void {
		// Backing-field `{ get; set(v) { ... } }` with and without initializer, call initializer,
		// inline set, static property, and runtime execution via IrInterpreter.
		var source = [
			'class Widget {',
			'\tpublic static var globalWrites:Int = 0;',
			'\tpublic static var global:Int = 5 {',
			'\t\tget;',
			'\t\tset(v) {',
			'\t\t\tglobal = v;',
			'\t\t\tglobalWrites++;',
			'\t\t}',
			'\t}',
			'\tpublic var dirty:Int = 0;',
			'\tpublic var width:Int = 10 {',
			'\t\tget;',
			'\t\tset(v) {',
			'\t\t\tthis.width = v;',
			'\t\t\tdirty++;',
			'\t\t}',
			'\t}',
			'\tpublic var scale:Int = defaultScale() {',
			'\t\tget;',
			'\t\tinline set(v) {',
			'\t\t\tthis.scale = v;',
			'\t\t\tdirty++;',
			'\t\t}',
			'\t}',
			'\tpublic var label:Null<String> {',
			'\t\tget;',
			'\t\tset(v) {',
			'\t\t\tthis.label = v;',
			'\t\t\tdirty++;',
			'\t\t}',
			'\t}',
			'\tstatic function defaultScale():Int return 2;',
			'\tpublic function new() {',
			'\t\tlabel = null;',
			'\t}',
			'}',
			'function main():Int {',
			'\tvar w = new Widget();',
			'\tvar initial = w.width + w.scale + Widget.global;',
			'\tvar assigned = (w.width = 25);',
			'\tw.scale = 4;',
			'\tw.label = "hi";',
			'\tWidget.global = 9;',
			'\tvar labelLen = w.label != null ? w.label.byteLength() : 0;',
			'\treturn initial + assigned + w.width + w.scale + w.dirty + labelLen + Widget.global + Widget.globalWrites;',
			'}'
		].join("\n");
		var ir = Frontend.compile(source);
		var result = new IrInterpreter(ir).run("Main.main");
		// initial = 10 + 2 + 0 (static init is not run by IrInterpreter.run("Main.main")) = 12
		// assigned = 25, w.width = 25, w.scale = 4, w.dirty = 4 (constructor label=null + width + scale + label)
		// labelLen = 2, Widget.global = 9, Widget.globalWrites = 1
		// total = 12 + 25 + 25 + 4 + 4 + 2 + 9 + 1 = 82
		if (result != 82)
			throw new Exception('backing-field property runtime test returned $result, expected 82');
	}

	static function testPrivateSet():Void {
		// Readable outside, writable inside, including static and subclass access.
		Frontend.compile([
			'class Counter {',
			'\tpublic private(set) var count:Int = 0;',
			'\tpublic static private(set) var total:Int = 0;',
			'\tpublic function new() {}',
			'\tpublic function inc():Void {',
			'\t\tcount++;',
			'\t\ttotal++;',
			'\t}',
			'}',
			'class SubCounter extends Counter {',
			'\tpublic function reset():Void {',
			'\t\tcount = 0;',
			'\t}',
			'}',
			'function main():Int {',
			'\tvar c = new SubCounter();',
			'\tc.inc();',
			'\tvar n = c.count + Counter.total;',
			'\tc.reset();',
			'\treturn n + c.count;',
			'}'
		].join("\n"));

		// Write from outside is rejected at compile time.
		expectError("write private(set) from outside",
			'class Counter { public private(set) var count:Int = 0; public function new() {} } '
			+ 'function main():Int { var c = new Counter(); c.count = 1; return c.count; }',
			"This expression cannot be accessed for writing");
	}

	static function testInterfaceProperties():Void {
		Frontend.compile([
			'interface Sized {',
			'\tvar length:Int { get; }',
			'\tvar label:String { get; set; }',
			'}',
			'class Bag implements Sized {',
			'\tvar items:Array<Int>;',
			'\tvar _label:String;',
			'\tpublic function new(label:String, items:Array<Int>) {',
			'\t\tthis._label = label;',
			'\t\tthis.items = items;',
			'\t}',
			'\tpublic var length:Int {',
			'\t\tget return items.length;',
			'\t}',
			'\tpublic var label:String {',
			'\t\tget return _label;',
			'\t\tset(v) {',
			'\t\t\t_label = v;',
			'\t\t}',
			'\t}',
			'}',
			'function measure(s:Sized):Int {',
			'\ts.label = "updated";',
			'\treturn s.length + s.label.byteLength();',
			'}',
			'function main():Int {',
			'\treturn measure(new Bag("a", [1, 2]));',
			'}'
		].join("\n"));
	}

	static function testErrors():Void {
		expectError("duplicate get",
			'class A { public var x:Int { get return 1; get return 2; } public function new() {} } function main():Int return 0;',
			'Duplicate "get" accessor');

		expectError("duplicate set",
			'class A { var _x:Int = 0; public var x:Int { set(v) _x = v; set(v) _x = v; } public function new() {} } function main():Int return 0;',
			'Duplicate "set" accessor');

		expectError("empty accessor block",
			'class A { public var x:Int {} public function new() {} } function main():Int return 0;',
			'accessor block cannot be empty');

		expectError("unknown accessor keyword",
			'class A { public var x:Int { foo return 1; } public function new() {} } function main():Int return 0;',
			'Expected "get" or "set"');

		expectError("combining (get, set) with accessor block",
			'class A { public var x(get, set):Int { get return 1; } public function new() {} } function main():Int return 0;',
			'Cannot combine property accessors');

		expectError("private(set) on final",
			'class A { public private(set) final x:Int = 0; public function new() {} } function main():Int return 0;',
			'cannot be used on final');

		expectError("private(set) on function",
			'class A { public private(set) function f():Int return 0; public function new() {} } function main():Int return 0;',
			'can only be used on var declarations');

		expectError("private(set) with accessor block",
			'class A { public private(set) var x:Int { get return 0; } public function new() {} } function main():Int return 0;',
			'cannot be combined with a property accessor block');

		expectError("write to get-only property",
			'class A { public var x:Int { get return 1; } public function new() {} } function main():Int { var a = new A(); a.x = 2; return 0; }',
			"This expression cannot be accessed for writing");

		expectError("read from set-only property",
			'class A { var _x:Int = 0; public var x:Int { set(v) _x = v; } public function new() {} } function main():Int { var a = new A(); return a.x; }',
			"This expression cannot be accessed for reading");

		expectError("default get without set in class",
			'class A { public var x:Int = 0 { get; } public function new() {} } function main():Int return 0;',
			'requires a "set" accessor');

		expectError("bodyless set in class",
			'class A { public var x:Int = 0 { get; set; } public function new() {} } function main():Int return 0;',
			'Property "set" accessor requires a body');

		expectError("inline default get in class",
			'class A { public var x:Int = 0 { inline get; set(v) this.x = v; } public function new() {} } function main():Int return 0;',
			'Default "get;" accessor cannot be inline');
	}

	static function testFormatting():Void {
		var config = FormatConfigTools.make(4, false);
		var input = [
			'interface Sized {',
			'\tvar length:Int {',
			'\t\tget;',
			'\t}',
			'\tvar label:String {',
			'\t\tget;',
			'\t\tset;',
			'\t}',
			'}',
			'',
			'class Counter {',
			'\tpublic private(set) var count:Int = 0;',
			'\tvar current:Int = 0;',
			'',
			'\tpublic var length:Int {',
			'\t\tget return count;',
			'\t}',
			'',
			'\tpublic var value:Int {',
			'\t\tinline get return current;',
			'\t\tset(v) {',
			'\t\t\tcurrent = v;',
			'\t\t\tcount++;',
			'\t\t}',
			'\t}',
			'',
			'\tpublic var width:Int = 10 {',
			'\t\tget;',
			'\t\tset(v) {',
			'\t\t\tthis.width = v;',
			'\t\t\tcount++;',
			'\t\t}',
			'\t}',
			'}',
			''
		].join("\n");
		var first = Formatter.format(input, config);
		if (first == null)
			throw new Exception("Formatter.format returned null for modern property syntax");
		if (first != input)
			throw new Exception('Formatter.format changed already-formatted modern property syntax:\n--- got ---\n$first\n--- want ---\n$input');
		var second = Formatter.format(first, config);
		if (second != first)
			throw new Exception('Formatter.format was not idempotent:\n$second');

		// Also verify unformatted input normalizes cleanly (e.g. `private ( set )` -> `private(set)`).
		var messy =
			'class C { public private ( set ) var count : Int = 0 ; public var x : Int { get return count ; set ( v ) { count = v ; } } }\n';
		var formatted = Formatter.format(messy, config);
		if (formatted == null)
			throw new Exception("Formatter.format returned null for messy modern property syntax");
		if (!formatted.contains("public private(set) var count:Int = 0;"))
			throw new Exception('Formatter did not normalize private(set):\n$formatted');
		if (!formatted.contains("get return count;") || !formatted.contains("set(v) {"))
			throw new Exception('Formatter did not normalize get/set block:\n$formatted');
		if (Formatter.format(formatted, config) != formatted)
			throw new Exception('Formatter was not idempotent on normalized messy input:\n$formatted');
	}

	static function expectError(label:String, source:String, substring:String):Void {
		try {
			Frontend.compile(source);
		} catch (error:CompileError) {
			if (!error.diagnostic.message.contains(substring))
				throw new Exception('$label: expected message containing "$substring", got ${error.diagnostic.format()}');
			return;
		}
		throw new Exception('$label: expected compile error containing "$substring", but compilation succeeded');
	}
}
