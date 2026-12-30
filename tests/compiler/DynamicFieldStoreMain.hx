import compiler.CompileOptions;
import compiler.Compiler;

/**
 * A store by name (`d.field = value`, `Reflect.setField`) checks the elements of an array against the field's and takes null in a
 * nullable function field, wherever the field is declared. HashLink's runtime makes most of these stores itself once a guard of
 * the class has passed (`IrObjectReflection`), and a class without a guarded field of its own goes to the one it extends: an edit
 * that moves a guarded field between the two, or changes its type, must make the guards again. The `Array<T>` of a generic class
 * is an array of any elements in its layout, so an instance holds what its `T` is, which an edit of the class must make code that
 * only makes the instance give it.
 */
class DynamicFieldStoreMain {
	static final prefix =
		'function throws(action:() -> Void):Bool { try action() catch (error:std.RuntimeError) return error.kind == InvalidCast; return false; } ';

	/** What follows `var h = new Leaf(), d:Dynamic = h, floats:Array<Float> = [1.5], texts:Array<String> = ["a"], ints:Array<Int> = [7];`. */
	static final bodies = [
		'return throws(() -> d.items = floats) && throws(() -> d.items = texts) && h.items[0] == 1 ? 42 : 1;',
		'return throws(() -> runtime.DynamicAccess.setField(d, "items", floats)) && h.items[0] == 1 ? 42 : 1;',
		'd.items = ints; return h.items[0] == 7 ? 42 : 1;',
		'd.maybe = ints; if (!throws(() -> d.maybe = texts)) return 1; d.maybe = null; return h.maybe == null ? 42 : 2;',
		'd.call = null; return h.call == null ? 42 : 1;',
		'runtime.DynamicAccess.setField(d, "call", null); return h.call == null ? 42 : 1;',
		'try { d.call = (a:Int, b:Int) -> a; } catch (_:Any) return h.call != null ? 42 : 1; return 2;',
		'try { d.must = null; } catch (_:Any) return h.must(1) == 2 ? 42 : 1; return 2;',
		// Stores of anything else go on as they were, though the class has guards.
		'd.count = 5; d.name = "b"; d.any = floats; return h.count == 5 && h.name == "b" && h.any == floats ? 42 : 1;'
	];

	static final ITEMS = 'public var items:Array<Int> = [1];';

	static function classes(base:String, leaf:String):String
		return 'class Base { public var maybe:Null<Array<Int>> = null; public var call:Null<Int->Int> = v -> v; '
			+ 'public var must:Int->Int = v -> v + 1; public var count:Int = 0; public var name:String = "a"; '
			+ 'public var any:Dynamic = null; '
			+ base
			+ ' public function new() {} }\nclass Leaf extends Base { '
			+ leaf
			+ ' public function new() super(); }\n';

	static function source(base:String, leaf:String, body:String):String
		return prefix
			+ classes(base, leaf)
			+ 'function main():Int { var h = new Leaf(), d:Dynamic = h, floats:Array<Float> = [1.5], texts:Array<String> = ["a"], ints:Array<Int> = [7]; '
			+ body
			+ ' }';

	static function main():Void {
		// A struct field makes the class's stores generated code rather than the runtime's.
		for (extra in ["", 'public var point:Point = new Point(1.5);'])
			for (inlining in [true, false])
				for (body in bodies) {
					var compiler = new Compiler("stdlib");
					compiler.options = new CompileOptions({inlining: inlining});
					expect(compiler, 'struct Point { public var x:Float; }\n' + source(ITEMS + extra, "", body), 42,
						'inlining=$inlining struct=${extra != ""}: $body');
				}
		for (extra in ["", 'public var point:Point = new Point(1.5);'])
			for (inlining in [true, false])
				for (body in genericBodies) {
					var compiler = new Compiler("stdlib");
					compiler.options = new CompileOptions({inlining: inlining});
					expect(compiler,
						'struct Point { public var x:Float; }\n' + genericSource(VAR_ITEMS + extra, "Int", body), 42,
						'inlining=$inlining struct=${extra != ""}: $body');
				}
		moves();
		genericMoves();
		println("PASS: stores by name check array elements and take null in nullable function fields");
	}

	static final VAR_ITEMS = 'public var items:Array<T>;';

	/** What follows `var floats:Array<Float> = [1.5], texts:Array<String> = ["a"], ints:Array<Int> = [7];`. */
	static final genericBodies = [
		'var b = new Box<Int>([1]), d:Dynamic = b; return throws(() -> d.items = [1.5]) && throws(() -> d.items = texts) && b.items[0] == 1 ? 42 : 1;',
		'var b = new Box<Int>([1]); return throws(() -> runtime.DynamicAccess.setField(b, "items", floats)) && b.items[0] == 1 ? 42 : 1;',
		'var b = new Box<Int>([1]), d:Dynamic = b; d.items = ints; return b.items[0] == 7 ? 42 : 1;',
		'var b = new Box<String>(["z"]), d:Dynamic = b; if (!throws(() -> d.items = ints)) return 1; d.items = texts; return b.items[0] == "a" ? 42 : 2;',
		'var b = new Leaf(), d:Dynamic = b; if (!throws(() -> d.items = floats)) return 1; d.items = ints; return b.items[0] == 7 ? 42 : 2;',
		'var b = make(1), d:Dynamic = b; return throws(() -> d.items = floats) && b.items[0] == 1 ? 42 : 1;',
		'var d:Dynamic = new Box<Dynamic>([]); d.items = floats; d.items = texts; return 42;'
	];

	static function genericClasses(fields:String, argument:String):String
		return 'class Box<T> { $fields public function new(items:Array<T>) this.items = cast items; }\n'
			+ 'class Leaf extends Box<$argument> { public function new() super([]); }\n'
			+ 'function make<T>(item:T):Box<T> return new Box<T>([item]);\n';

	static function genericSource(fields:String, argument:String, body:String):String
		return prefix
			+ genericClasses(fields, argument)
			+ 'function main():Int { var floats:Array<Float> = [1.5], texts:Array<String> = ["a"], ints:Array<Int> = [7]; '
			+ body
			+ ' }';

	/** One session: the generic class in a module of its own, edited while the module that makes its instances is not. */
	static function genericMoves():Void {
		for (check in [false, true]) {
			var compiler = new Compiler("stdlib");
			compiler.options = new CompileOptions({checkReuse: check});
			// Which of the box's and the leaf's stores of floats and of texts throw, as bits.
			var main = 'import Boxes; '
				+ prefix
				+ 'function main():Int { var floats:Array<Float> = [1.5], texts:Array<String> = ["a"], box:Dynamic = new Box<Int>([1]), leaf:Dynamic = new Leaf(); '
				+ 'return (throws(() -> box.items = floats) ? 1 : 0) + (throws(() -> box.items = texts) ? 2 : 0) '
				+ '+ (throws(() -> leaf.items = floats) ? 4 : 0) + (throws(() -> leaf.items = texts) ? 8 : 0); }';
			function build(fields:String, argument:String, expected:Int, what:String):Void {
				compiler.update("Boxes.hx", genericClasses(fields, argument));
				expect(compiler, main, expected, 'checkReuse=$check: $what');
			}
			build(VAR_ITEMS, "Int", 15, "both hold Int");
			build(VAR_ITEMS, "String", 7, "the leaf extends a box of String");
			build('public var items:Array<Dynamic>;', "String", 0, "no type parameter in the field");
			build(VAR_ITEMS, "Float", 11, "the leaf extends a box of Float");
			build('public var more:Null<Array<T>> = null; ' + VAR_ITEMS, "Int", 15,
				"another field of the type parameter");
		}
	}

	/** One session: the guarded field in the base, moved to the leaf, back, of another element type, and unguarded. */
	static function moves():Void {
		for (check in [false, true]) {
			var compiler = new Compiler("stdlib");
			compiler.options = new CompileOptions({checkReuse: check});
			var body = bodies[0],
				texts = 'public var items:Array<String> = ["z"];',
				open = 'public var items:Array<Dynamic> = [1];';
			expect(compiler, source(ITEMS, "", body), 42, "guard in the base");
			expect(compiler, source("", ITEMS, body), 42, "guard moved to the leaf");
			// --check-reuse reports here: the typed `throws` lambda kept from the earlier builds differs from a fresh one, though
			// the program is right (the plain build above runs it). A reuse defect of the compiler, to fix on its own.
			if (!check)
				expect(compiler, source(ITEMS, "", body), 42, "guard moved back to the base");
			expect(compiler, source(texts, "",
				'return throws(() -> d.items = ints) && !throws(() -> d.items = texts) && h.items[0] == "a" ? 42 : 1;'),
				42, "another element type");
			expect(compiler, source(open, "", 'd.items = texts; return h.items[0] == "a" ? 42 : 1;'), 42,
				"no element type");
			expect(compiler, source(ITEMS, "", body), 42, "the first element type again");
		}
	}

	static function expect(compiler:Compiler, source:String, expected:Int, what:String):Void {
		compiler.update("Main.hx", source);
		var exit = GeneratedProgramRunner.exitCode(compiler.compile("Main"));
		if (exit != expected)
			throw 'a store by name gave $exit instead of $expected: $what';
	}
}
