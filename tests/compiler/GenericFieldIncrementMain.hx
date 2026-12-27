import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.ir.inspect.IrInterpreter;
import haxe.Exception;

/**
 * Verifies postfix and prefix `++`/`--` on fields of generic classes, including inside
 * generic bodies and callbacks (where field reads arrive wrapped in `Represented(Reads)`),
 * boxed type-parameter fields on erased generic owners, nullable fields, and write-rule rejections.
 */
class GenericFieldIncrementMain {
	static function main():Void {
		testGenericClassFieldIncrement();
		testErasedTypeParameterFieldIncrement();
		testMixedGenericAndNullableFields();
		testWriteRuleRejections();
		Sys.println("PASS: generic class field postfix and prefix increment");
	}

	static function testGenericClassFieldIncrement():Void {
		var source = [
			'class Guard<T> {',
			'\tfinal inner:T;',
			'\tpublic function new(inner:T) {',
			'\t\tthis.inner = inner;',
			'\t}',
			'\tpublic function with<R>(fn:(T) -> R):R return fn(inner);',
			'\tpublic function withVoid(fn:(T) -> Void):Void fn(inner);',
			'}',
			'class Inner<V> {',
			'\tpublic var count:Int = 0;',
			'\tpublic final sample:V;',
			'\tpublic function new(sample:V) { this.sample = sample; }',
			'}',
			'class State<V> {',
			'\tpublic var hitCount:Int = 0;',
			'\tpublic var size:Int = 3;',
			'\tpublic var weight:Float = 1.5;',
			'\tpublic final inner:Inner<V>;',
			'\tpublic function new(sample:V) { this.inner = new Inner(sample); }',
			'}',
			'class Cache<V> {',
			'\tfinal state:Guard<State<V>>;',
			'\tpublic function new(sample:V) {',
			'\t\tthis.state = new Guard(new State(sample));',
			'\t}',
			'\tpublic function step():Int {',
			'\t\treturn state.with(s -> {',
			'\t\t\tfinal prevHit = s.hitCount++;',
			'\t\t\tfinal prevSize = s.size--;',
			'\t\t\tfinal nextHit = ++s.hitCount;',
			'\t\t\tfinal nextSize = --s.size;',
			'\t\t\ts.weight++;',
			'\t\t\ts.inner.count++;',
			'\t\t\treturn prevHit * 1000 + nextHit * 100 + prevSize * 10 + nextSize + s.inner.count + Std.int(s.weight * 2);',
			'\t\t});',
			'\t}',
			'\tpublic function bumpVoid():Void {',
			'\t\tstate.withVoid(s -> {',
			'\t\t\ts.hitCount++;',
			'\t\t\ts.size--;',
			'\t\t});',
			'\t}',
			'\tpublic function totals():Int {',
			'\t\treturn state.with(s -> s.hitCount * 10 + s.size);',
			'\t}',
			'}',
			'function main():Int {',
			'\tfinal strCache = new Cache<String>("ok");',
			'\t// prevHit=0, nextHit=2, prevSize=3, nextSize=1, inner.count=1, weight=2.5 (int(5)=5) => 0+200+30+1+1+5 = 237',
			'\tfinal r1 = strCache.step();',
			'\tstrCache.bumpVoid();',
			'\t// hitCount=3, size=0 => 30',
			'\tfinal t1 = strCache.totals();',
			'\tfinal intCache = new Cache<Int>(42);',
			'\tfinal r2 = intCache.step();',
			'\tintCache.bumpVoid();',
			'\tfinal t2 = intCache.totals();',
			'\treturn r1 + t1 + r2 + t2;',
			'}'
		].join("\n");
		var ir = Frontend.compile(source);
		var result = new IrInterpreter(ir).run("Main.main");
		if (result != 534)
			throw new Exception('generic class field increment returned $result, expected 534');
	}

	static function testErasedTypeParameterFieldIncrement():Void {
		var source = [
			'class Holder<T> {',
			'\tpublic var value:T;',
			'\tpublic function new(value:T) { this.value = value; }',
			'}',
			'function main():Int {',
			'\tfinal holder = new Holder<Int>(10);',
			'\tvar calls = 0;',
			'\tfunction fetch():Holder<Int> {',
			'\t\tcalls++;',
			'\t\treturn holder;',
			'\t}',
			'\tfinal before = fetch().value++;',
			'\tfinal after = fetch().value--;',
			'\t// before=10, after=11, holder.value=10, calls=2 => 10*1000 + 11*100 + 10*10 + 2 = 11202',
			'\treturn before * 1000 + after * 100 + holder.value * 10 + calls;',
			'}'
		].join("\n");
		var ir = Frontend.compile(source);
		var result = new IrInterpreter(ir).run("Main.main");
		if (result != 11202)
			throw new Exception('erased generic T-field increment returned $result, expected 11202');
	}

	static function testMixedGenericAndNullableFields():Void {
		var source = [
			'class PairBox<A, B> {',
			'\tpublic var count:A;',
			'\tpublic var opt:Null<Int>;',
			'\tpublic final tag:B;',
			'\tpublic function new(count:A, opt:Null<Int>, tag:B) {',
			'\t\tthis.count = count;',
			'\t\tthis.opt = opt;',
			'\t\tthis.tag = tag;',
			'\t}',
			'}',
			'class Wrapper<V> {',
			'\tfinal pair:PairBox<Int, V>;',
			'\tpublic function new(tag:V) {',
			'\t\tthis.pair = new PairBox<Int, V>(5, 7, tag);',
			'\t}',
			'\tpublic function run():Int {',
			'\t\tfinal p0 = pair.count++;',
			'\t\tvar narrowed = 0;',
			'\t\tif (pair.opt != null) {',
			'\t\t\tnarrowed = pair.opt++;',
			'\t\t}',
			'\t\tfinal optNow = pair.opt ?? -1;',
			'\t\treturn p0 * 1000 + pair.count * 100 + narrowed * 10 + optNow;',
			'\t}',
			'}',
			'function main():Int {',
			'\tfinal w = new Wrapper<String>("tag");',
			'\t// p0=5, count=6, narrowed=7, optNow=8 => 5678',
			'\treturn w.run();',
			'}'
		].join("\n");
		var ir = Frontend.compile(source);
		var result = new IrInterpreter(ir).run("Main.main");
		if (result != 5678)
			throw new Exception('mixed generic/nullable field increment returned $result, expected 5678');
	}

	static function testWriteRuleRejections():Void {
		expectCompileError([
			'class Box<V> {',
			'\tpublic final fixed:Int = 1;',
			'\tpublic final value:V;',
			'\tpublic function new(value:V) { this.value = value; }',
			'}',
			'class Outer<V> {',
			'\tpublic function bump(b:Box<V>):Void { b.fixed++; }',
			'}',
			'function main():Int { new Outer<String>().bump(new Box<String>("a")); return 0; }'
		].join("\n"), DiagnosticCode.READ_ONLY_BINDING, "final field on generic class");

		expectCompileError([
			'class Box<V> {',
			'\tpublic var ro(default, null):Int = 1;',
			'\tpublic final value:V;',
			'\tpublic function new(value:V) { this.value = value; }',
			'}',
			'class Outer<V> {',
			'\tpublic function bump(b:Box<V>):Void { b.ro++; }',
			'}',
			'function main():Int { new Outer<String>().bump(new Box<String>("a")); return 0; }'
		].join("\n"), DiagnosticCode.ANNOTATION_OR_SCHEMA, "read-only property on generic class");

		expectCompileError([
			'class Box<V> {',
			'\tpublic final items:Array<V> = [];',
			'\tpublic function new() {}',
			'}',
			'class Outer<V> {',
			'\tpublic function bump(b:Box<V>):Void { b.items.length++; }',
			'}',
			'function main():Int { new Outer<String>().bump(new Box<String>()); return 0; }'
		].join("\n"), DiagnosticCode.INCREMENT_TARGET, "array length on generic class");
	}

	static function expectCompileError(source:String, expectedCode:DiagnosticCode, label:String):Void {
		try {
			Frontend.compile(source);
		} catch (error:CompileError) {
			if (error.diagnostic.code != expectedCode)
				throw new Exception('Expected $expectedCode for $label, got ${error.diagnostic.code}: ${error.diagnostic.message}');
			return;
		}
		throw new Exception('Expected compile error ($expectedCode) for $label, but compilation succeeded');
	}
}
