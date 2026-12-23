import compiler.CompileOptions;
import compiler.Compiler;

/**
 * A store by name (`d.field = value`, `Reflect.setField`) checks the elements of an array against the field's and takes null in a
 * nullable function field, wherever the field is declared. HashLink's runtime makes most of these stores itself once a guard of
 * the class has passed (`IrObjectReflection`), and a class without a guarded field of its own goes to the one it extends: an edit
 * that moves a guarded field between the two, or changes its type, must make the guards again.
 */
class DynamicFieldStoreMain {
	static final prefix =
		'function throws(action:() -> Void):Bool { try action() catch (error:std.RuntimeError) return error.kind == InvalidCast; return false; } ';

	/** What follows `var h = new Leaf(), d:Dynamic = h, floats:Array<Float> = [1.5], texts:Array<String> = ["a"], ints:Array<Int> = [7];`. */
	static final bodies = [
		'return throws(() -> d.items = floats) && throws(() -> d.items = texts) && h.items[0] == 1 ? 42 : 1;',
		'return throws(() -> Reflect.setField(d, "items", floats)) && h.items[0] == 1 ? 42 : 1;',
		'd.items = ints; return h.items[0] == 7 ? 42 : 1;',
		'd.maybe = ints; if (!throws(() -> d.maybe = texts)) return 1; d.maybe = null; return h.maybe == null ? 42 : 2;',
		'd.call = null; return h.call == null ? 42 : 1;',
		'Reflect.setField(d, "call", null); return h.call == null ? 42 : 1;',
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
					compiler.options = new CompileOptions({inlining: inlining, compatHaxe: true});
					expect(compiler, 'struct Point { public var x:Float; }\n' + source(ITEMS + extra, "", body), 42,
						'inlining=$inlining struct=${extra != ""}: $body');
				}
		moves();
		Sys.println("PASS: stores by name check array elements and take null in nullable function fields");
	}

	/** One session: the guarded field in the base, moved to the leaf, back, of another element type, and unguarded. */
	static function moves():Void {
		for (check in [false, true]) {
			var compiler = new Compiler("stdlib");
			compiler.options = new CompileOptions({checkReuse: check, compatHaxe: true});
			var body = bodies[0],
				texts = 'public var items:Array<String> = ["z"];',
				open = 'public var items:Array<Dynamic> = [1];';
			expect(compiler, source(ITEMS, "", body), 42, "guard in the base");
			expect(compiler, source("", ITEMS, body), 42, "guard moved to the leaf");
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
