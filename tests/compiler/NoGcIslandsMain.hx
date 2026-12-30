import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.core.Diagnostic;
import compiler.core.DynamicJson;
import platform.HostFiles;
import platform.ProcessStatus;
import runtime.SystemRandom;
import std.fs.Files;

/**
 * docs/design/NO_GC_ISLANDS.md: a function declared `@:noGc`, itself or by its type, allocates nothing on the collector's heap and
 * calls only functions declared so. E1038 names each expression that could, each call of another function, and each override that
 * leaves the mark out. A function without the mark is untouched. What the accepted ones allocate is measured by
 * tests/programs/no-gc-island.hx.
 */
class NoGcIslandsMain {
	static final PRELUDE = [
		"import std.bytes.Bytes;",
		"import std.bytes.BytesView;",
		"import std.memory.Arena;",
		"import std.fs.MappedFile;",
		"import std.async.Future;",
		"interface Sized { function size():Int; }",
		"class Box implements Sized {",
		"  public var value:Int = 0;",
		"  @:noGc public function new() {}",
		"  public function size():Int return value;",
		"}",
		"struct Vec {",
		"  public var x:Float;",
		"  public var y:Float;",
		"  @:noGc public function add(other:Vec):Vec return Vec(x + other.x, y + other.y);",
		"  @:noGc public function length():Float return Math.sqrt(x * x + y * y);",
		"}",
		"enum Shape { Dot; Circle(radius:Float); }",
		"function plain(value:Int):Int return value + 1;",
		"@:noGc function twice(value:Int):Int return value * 2;",
		"@:noReturn @:noGc function broken(at:Int):Void throw Exception('broken at $at');",
	].join("\n");

	/** Islands that compile. */
	static final ACCEPTED = [
		"@:noGc function sums(items:Array<Vec>):Float { var total = 0.0; for (item in items) total += item.length(); return total; }",
		"@:noGc function moves(items:Array<Vec>, by:Vec):Void for (index in 0...items.length) {"
			+ " var item = items[index]; items[index] = item.add(by); items[index].x += 1.0; }",
		"@:noGc function calls(value:Int):Int return twice(twice(value));",
		"@:noGc function fails(value:Int):Int { if (value < 0) broken(value); return value; }",
		"@:noGc function shapes(shape:Shape):Float return switch shape { case Dot: 0.0; case Circle(radius): radius; };",
		"enum abstract Mode(Int) { var Off = 0; var On = 1; }\n@:noGc function mode(value:Mode):Mode return value == On ? Off : On;",
		"@:noGc function texts(left:String, right:String):Bool return left == right || left.byteLength() > 3 || right == 'x';",
		"@:noGc function sets(box:Box):Int { box.value += 2; return box.value; }",
		"@:noGc function wide(value:Int64):Int64 return (value << 3) + 1;",
		"@:noGc function bytes(data:Bytes):Float { data.setInt32(0, 7); data.fill(8, 8, 0); return data.getDouble(8) + data.get(0); }",
		"@:noGc function viewed(view:BytesView):Int { var total = 0; for (at in 0...view.length) total += view.get(at);"
			+ " return total + view.slice(1, 2).getInt16(0) + (view.isEmpty() ? 1 : 0); }",
		"@:noGc function part(data:Bytes):Float return BytesView.of(data, 0, 8).getFloat64(0);",
		"@:noGc function scratch(arena:Arena, count:Int):Float { var mark = arena.save(); var items = arena.alloc<Vec>(count);"
			+ " items.set(0, Vec(1.0, 2.0)); var first = items.get(0); arena.restore(mark); return first.x; }",
		"@:noGc function ends(arena:Arena):Int { var bytes = arena.allocBytes(8), total = bytes.asView().getInt32(4);"
			+ " arena.reset(); total += arena.alloc<Int>(4).length; arena.trim(); arena.dispose(); return total; }",
		"@:noGc function lists(arena:Arena):Int { var list = arena.list<Int>(0); for (index in 0...20) list.push(index);"
			+ " list.set(0, list.pop()); var last = list.get(0) + list.asSlice().length + list.capacity; list.clear();"
			+ " return last + (list.isEmpty() ? 1 : 0); }",
		"@:noGc function reads(data:BytesView):Float { var text = std.text.StringView.ofUtf8(data).trim();"
			+ " if (text.startsWithLiteral('n=') && !text.endsWithLiteral('x') && !text.equalsLiteral('n=')) text = text.slice(2, 1);"
			+ " return text.parseFloat() + text.parseInt(-1) + text.indexOfByte(44) + text.byteLength(); }",
		"@:noGc function defers(box:Box):Int { defer box.value = 0; return box.value; }",
		"class Lock implements Disposable { public function new() {} @:noGc public function dispose():Void {} }\n"
			+ "@:noGc function locked(lock:Lock):Int { scoped var held = lock; return 1; }",
		"@:noGc function same<T>(value:T):T return value;\n@:noGc function uses():Int return same(4);",
		"@:noGc class Voice { var phase = 0.0; public function new() {} public function next():Float { phase += 0.1; return part(); }"
			+ " function part():Float return Math.sin(phase); }",
		"@:noGc interface Node { function pull():Float; }\nclass Tone implements Node { public function new() {}"
			+ " @:noGc public function pull():Float return 1.0; }\n@:noGc function pulls(node:Node):Float return node.pull();",
		"@:noGc struct Range2 { public var from:Int; public var to:Int; public function size():Int return to - from; }\n"
			+ "@:noGc function sized():Int return Range2(1, 4).size();",
		// A library's island, specialized for a struct whose constructor is no island: reading one from memory does not call it.
		"struct Odd { public var x:Int; public function new(x:Int) { this.x = plain(x); } }\n"
			+ "function odd(arena:Arena):Int { var all = arena.alloc<Odd>(2); all.set(0, new Odd(1)); return all.get(0).x; }",
		// `Null<T>` is a flag and a value in locals, arguments, results and fields, and a default reaches its method unboxed.
		"@:noGc function counts(value:Null<Int>):Null<Int> { var last = value; for (at in 0...3) last = last == null ? at : null;"
			+ " return last ?? value; }",
		"@:noGc function ratio(value:Null<Float>, flag:Null<Bool>, wide:Null<Int64>):Float"
			+ " return (value ?? 1.0) + (flag == true ? 1 : 0) + (wide == null ? 1 : 0);",
		"@:noGc function placed(value:Null<Vec>):Null<Vec> { var at = value; for (round in 0...3) at = at == null ? Vec(1.0, 2.0) : null;"
			+ " return at; }\n@:noGc function long(value:Null<Vec>):Float return value == null ? 0.0 : value.length();",
		"@:noGc function nullable<T>(value:T, given:Bool):Null<T> return given ? value : null;\n"
			+ "@:noGc function nullables():Float return (nullable(4, true) ?? 1) + (nullable(Vec(1.0, 1.0), false)?.x ?? 2.0);",
		"class Marks { public var last:Null<Int> = null; public var at:Null<Vec> = null; public function new() {} }\n"
			+ "@:noGc function marks(to:Marks):Int { to.at = Vec(1.0, 2.0); to.last = 5; return to.last ?? 0; }",
		"@:noGc class Steps { public function new() {} public function by(count:Int = 2, ?scale:Float):Float return count * (scale ?? 1.0); }\n"
			+ "@:noGc function steps(all:Steps):Float return all.by() + all.by(3) + all.by(3, 0.5);",
		"@:noGc function viewing(data:Bytes, file:MappedFile):Int return data.view().length + data.view(1).length + data.view(1, 2).length"
			+ " + file.view().length + file.view(1).length + file.view(1, 2).length;",
		"@:noGc function aligned(arena:Arena):Int return arena.allocBytes(3).length + arena.allocBytes(3, 64).length;",
		// Enum values and structs the optimizer keeps out of the heap, which the audit of the optimized code finds no box of.
		"@:noGc @:keep function shape(at:Int):Shape return at == 0 ? Dot : Circle(at);",
		"@:noGc @:keep function result(at:Int):Result<Int, Float> return at == 0 ? Err(0.5) : Ok(at);\n"
			+ "@:noGc @:keep function chained(at:Int):Result<Int, Float> { var got = try result(at); return Ok(got + 1); }",
		"@:noGc @:keep function summed(by:Vec):Float { var sum = Vec(0.0, 0.0); for (index in 0...4) sum = sum.add(by); return sum.x; }",
		"@:noGc @:keep function element(all:Array<Vec>, by:Vec):Float return all[0].add(by).x;",
		"struct Placed { public var at:Null<Vec>; }\n"
			+ "@:noGc @:keep function placed(by:Null<Vec>):Float { var made = Placed(by); made.at = Vec(1.0, 2.0); return made.at?.x ?? 1.0; }",
		// What a function returns to a caller that takes structs whole is boxed for that caller.
		"@:noGc function origin(at:Float):Vec return Vec(at, at);\nfunction taken():Float { var call = origin; return call(1.0).x; }",
		"@:noGc function dot(at:Float):Shape return at > 0.0 ? Circle(at) : Dot;\n"
			+ "function drawn():Float { var call = dot; return switch call(1.0) { case Circle(radius): radius; case _: 0.0; }; }",
		// Unchecked past the point where the island has failed.
		"@:noGc @:keep function guarded(at:Int):Int { if (at < 0) broken(at); return at; }",
		"function outside():Array<Int> { var made = [plain(1)]; made.push(2); return made; }"
	];

	static function main():Void {
		var compiler = new Compiler("stdlib");
		for (declarations in ACCEPTED)
			accept(compiler, declarations);

		reject(compiler, "@:noGc function f():Int { var box = new Box(); return box.value; }",
			"creates a Box, an object");
		reject(compiler, "@:noGc function f():Int { var all = [1, 2]; return all.length; }", "creates an array");
		reject(compiler, "@:noGc function f(all:Array<Int>):Void all.push(1);", "may grow");
		reject(compiler, "@:noGc function f():Int { var all:Map<Int, Int> = [1 => 2]; return 1; }", "creates a map");
		reject(compiler, "@:noGc function f(all:Map<Int, Int>):Void all[1] = 2;", "writes a map");
		reject(compiler, "@:noGc function f():Int { var made = {x: 1}; return made.x; }", "creates a structure");
		reject(compiler, "@:noGc function f(name:String):String return 'hello $name';", "concatenates strings");
		reject(compiler, "@:noGc function f(name:String):String return name + 'a';", "concatenates strings");
		reject(compiler, "@:noGc function f(value:Int):Dynamic return value;",
			"converts Int to Dynamic, which boxes it");
		reject(compiler, "@:noGc function f(value:Box):Sized return value;", "converts Box to Sized, which boxes it");
		// Where a `Null<T>` is held in its box: a static field, an array's element, an enum's payload and a native function.
		reject(compiler,
			"class Kept { public static var at:Null<Int> = null; }\n@:noGc function f(to:Int):Void Kept.at = to;",
			'holds Null<Int> in static field "Kept.at"');
		reject(compiler,
			"class Kept { public static var at:Null<Vec> = null; }\n@:noGc function f():Bool return Kept.at == null;",
			'holds Null<Vec> in static field "Kept.at"');
		reject(compiler, "@:noGc function f(all:Array<Null<Int>>):Int return all[0] ?? 1;",
			"holds Null<Int> in an array's element");
		reject(compiler, "@:noGc function f(all:Array<Null<Int>>, value:Int):Void all[0] = value;",
			"holds Null<Int> in an array's element");
		reject(compiler,
			"enum Held { Some(value:Null<Int>); }\n@:noGc function f(held:Held):Int return switch held { case Some(value): value ?? 1; };",
			"holds Null<Int> in an enum value's payload");
		reject(compiler, "@:hlNative(\"lib\", \"take\") @:noGc extern function take(value:Null<Int>):Int;\n"
			+ "@:noGc function f(value:Int):Int return take(value);",
			'passes or takes Null<Int> from "Main.take", a native function');
		reject(compiler, "@:hlNative(\"lib\", \"give\") @:noGc extern function give():Null<Float>;\n"
			+ "@:noGc function f():Float return give() ?? 1.0;",
			'passes or takes Null<Float> from "Main.give", a native function');
		reject(compiler, "@:noGc function f(value:Null<Int>):Dynamic return value;", "converts Null<Int> to Dynamic");
		reject(compiler, "class Cell<T> { public var value:Null<T> = null; public function new() {}"
			+ " @:noGc public function put(to:Null<T>):Void value = to; }\n@:noGc function f(cell:Cell<Int>):Void cell.put(1);",
			"to Null<Dynamic>");
		// Shapes of nullable structs the optimizer keeps in a box.
		reject(compiler, "struct Drift { public var x:Float; @:noGc public function go():Void x += 1.0; }\n"
			+ "@:noGc function f(value:Null<Drift>):Void if (value != null) value.go();",
			'calls "Drift.go", which may change its receiver, on a nullable struct');
		reject(compiler, "struct Drift { public var x:Float; @:noGc public function go():Void x += 1.0; }\n"
			+ "@:noGc function next(at:Int):Null<Drift> return at == 0 ? null : Drift(at);\n"
			+ "@:noGc function f(at:Int):Float { var value = next(at); if (value == null) return 0.0; value.go(); return value.x; }",
			'calls "Drift.go", which may change its receiver, on a nullable struct');
		reject(compiler,
			"struct Near { public var x:Float; @:noGc public function to(?other:Near):Float return other?.x ?? x; }\n"
			+ "@:noGc function f(all:Array<Near>, by:Null<Near>):Float return all[0].to(by);",
			"on an array's element");
		reject(compiler, "enum Held { Some(value:Null<Int>); }\n@:noGc function f():Held return Some(1);",
			"holds Null<Int> in an enum value's payload");
		reject(compiler, "@:noGc function f():Dynamic return Dot;", "converts Shape to Dynamic, which boxes it");
		reject(compiler, "@:noGc function f():Int { throw Exception('no'); }", "throws, which allocates the exception");
		reject(compiler, "@:noGc function f():Int { try { return twice(1); } catch (error:Exception) { return 0; } }",
			"has a `try`");
		reject(compiler, "@:noGc async function f():Future<Int> { return 1; }", "is `async`");
		reject(compiler, "@:noGc function f(value:Int):() -> Int return () -> value;", "makes a closure");
		reject(compiler, "@:noGc function f(value:Int):Int { var add = (by:Int) -> by + value; return add(1); }",
			"makes a closure");
		reject(compiler, "@:noGc function f():Int { var call = twice; return 1; }", "uses a function as a value");
		reject(compiler, "@:noGc function f(call:() -> Int):Int return call();", "calls a function value");
		reject(compiler, "@:noGc function f():Int return plain(1);", 'calls "Main.plain", which is not @:noGc');
		reject(compiler, "@:noGc function f(box:Box):Int return box.size();", 'calls "Box.size", which is not @:noGc');
		reject(compiler, "@:noGc function f(sized:Sized):Int return sized.size();",
			'calls "Sized.size", which is not @:noGc');
		reject(compiler, "@:noGc function f():Int return Arena(64).usedBytes();",
			"creates a std.memory.Arena, an object");
		reject(compiler, "@:noGc function f(data:Bytes):Bytes return data.sub(0, 1);", "which is not @:noGc");
		reject(compiler,
			"@:noGc function f(data:BytesView):String return std.text.StringView.ofUtf8(data).toString();",
			"which is not @:noGc");
		reject(compiler, "@:noGc function f(value:Dynamic):Int return value.size;", "converts Dynamic to Int");
		// Declared by the type, and in a constructor's field initializers.
		reject(compiler, "@:noGc class Voice { public function new() {} public function f():Array<Int> return [1]; }",
			'"Voice.f" is @:noGc but creates an array');
		reject(compiler, "@:noGc class Voice { var all:Array<Int> = [1]; public function new() {} }",
			'"Voice.all" is @:noGc but creates an array');
		reject(compiler,
			"struct Holder { public var box:Box = new Box(); }\n@:noGc function f():Int { var made = Holder(); return 1; }",
			"is @:noGc but");
		// In a generic function, whether or not anything calls it, and in what a specialization makes of it.
		reject(compiler, "@:noGc function f<T>(value:T):Array<T> return [value];", "creates an array");
		reject(compiler,
			"class Kept { public static var at:Vec = Vec(0.0, 0.0); }\n@:noGc function f(to:Vec):Void Kept.at = to;",
			'assigns a whole Vec to static field "Kept.at"');
		// An override of an island is one.
		reject(compiler, "class Base { public function new() {} @:noGc public function run():Int return 1; }\n"
			+ "class Derived extends Base { override public function run():Int return 2; }",
			"Method run overrides or implements @:noGc Base.run");
		reject(compiler, "interface Node { @:noGc function pull():Int; }\n"
			+ "class Tone implements Node { public function new() {} public function pull():Int return 2; }",
			"Method pull overrides or implements @:noGc Node.pull");
		reject(compiler, "@:noGc interface Node { function pull():Int; }\n"
			+ "class Tone implements Node { public function new() {} public function pull():Int return 2; }",
			"Method pull overrides or implements @:noGc Node.pull");

		audited(compiler);
		auditedAgain();
		auditedInChecks();
		for (name in PROGRAMS)
			checksAlike(name, HostFiles.readText('tests/programs/$name.hx'), null);
		auditedInOneSession();
		judgedAlone();
		editorWithClosures();
		marksChange();
		uniform();
		counted();
		liveBoxes();
		if (wrong.length > 0)
			throw wrong.join("\n");
		println("PASS: E1038 names each use in a @:noGc function that could allocate on the collector's heap");
	}

	/** Programs with islands that build and count what they allocate. */
	static final PROGRAMS = [
		"no-gc-island",
		"std-arena-list",
		"std-bytes-buffer",
		"std-bytes-view",
		"std-memory-arena-structs",
		"std-string-view",
		"struct-generic-nested-zero-alloc",
		"unboxed-null-defaults",
		"unboxed-result-structs"
	];

	static final TARGETS = ["hl", "wasm32", "wasm-gc"];

	/** What the islands of `uniform` and `counted` share. */
	static final SHARED = [
		"enum List { End; Cons(value:Int, next:List); }",
		"class Hook { public var last:Null<Box> = null; public function new() {} }",
		"@:keep function hooks():Hook return new Hook();\n@:keep function boxes():Box return new Box();",
		// An interface that returns a struct leaves the enum values that its classes keep to themselves unboxed.
		"enum Pace { Rest; Walk(by:Float); }",
		"@:noGc interface Placer { function place(at:Int):Vec; function near(at:Int):Null<Vec>; function step(at:Int):Null<Float>;"
			+ " function total(at:Int):Float; }",
		"@:noGc final class Slow implements Placer { var pace:Pace = Rest; public function new() {}",
		"  public function place(at:Int):Vec return Vec(at, 1.0);",
		"  public function near(at:Int):Null<Vec> return at % 2 == 0 ? null : Vec(at, 2.0);",
		"  public function step(at:Int):Null<Float> return at % 2 == 0 ? null : at * 0.5;",
		"  function measured(at:Int):Result<Vec, Int> { var sum = at; for (round in 0...2) sum += round;"
			+ " return sum < 3 ? Err(sum) : Ok(Vec(sum, 1.0)); }",
		"  function paced(at:Int):Pace { for (round in 0...2) pace = at % 3 == round ? Rest : Walk(at); return pace; }",
		"  public function total(at:Int):Float return switch measured(at) { case Ok(place): place.x + place.y; case Err(code): -code; }"
			+ " + switch paced(at) { case Rest: 0.5; case Walk(by): by; }; }",
		"@:noGc class Fast implements Placer { public function new() {} public function place(at:Int):Vec return Vec(1.0, at);",
		"  public function near(at:Int):Null<Vec> return Vec(3.0, at); public function step(at:Int):Null<Float> return 1.0;",
		"  public function total(at:Int):Float return at; }",
		// A struct with a nullable one, whose method is called on what its last call returned.
		"@:noGc struct Hop { public var at:Null<Vec>; public var count:Int;",
		"  public function next():Hop { var sum = count; for (round in 0...2) sum += round;"
			+ " return Hop(sum % 2 == 0 ? null : Vec(sum, 1.0), sum); } }"
	].join("\n");

	/** Islands every build accepts, and what `counted` calls each as: a function of an index. */
	static final UNIFORM = [
		"@:noGc @:keep function paces(at:Int):Float return PLACERS[at & 1].total(at);",
		"@:noGc @:keep function places(at:Int):Float { var from = PLACERS[at & 1]; return from.place(at).x + (from.near(at)?.y ?? 0.5)"
			+ " + (from.step(at) ?? 0.25); }",
		// Structs joined from two ways and round a loop, of what calls return.
		"@:noGc @:keep function joined(at:Int):Float { var now = VECS[0]; if (at > 2) now = PLACERS[at & 1].place(at);"
			+ " for (round in 0...at) { if (round == 3) continue; now = round % 2 == 0 ? now.add(VECS[1]) : PLACERS[round & 1].place(at); }"
			+ " return now.length(); }",
		"@:noGc @:keep function hops(at:Int):Float { var hop = Hop(null, at), total = 0.0; for (_ in 0...10) { hop = hop.next();"
			+ " total += hop.at?.x ?? 0.25; } return total; }",
		// What a build for release removes before it looks, a development build does too.
		"@:noGc function unused(at:Int):Int { var list = List.End; return at; }\n@:noGc @:keep function dead(at:Int):Float return unused(at);",
		"@:noGc function tail(list:List, at:Int):Int { var total = 0; for (round in 0...at) total += switch list { case Cons(value, _): value * round;"
			+ " case End: round; }; return total; }\n@:noGc @:keep function lists(at:Int):Float return tail(Cons(at, End), at) + tail(Cons(at + 1, End), at);"
	];

	/**
	 * Whether a function is an island does not depend on the build: each of these is accepted, or rejected with the same words, in
	 * development and for release, on HashLink and on both Wasm targets.
	 */
	static function uniform():Void {
		for (target in TARGETS)
			for (development in [false, true]) {
				var compiler = build(target, development);
				for (declarations in UNIFORM)
					accept(compiler, shared(declarations));
				// `main` compiles these for release on HashLink; once more per target is enough, in one mode or the other.
				if (development != (target == "wasm32"))
					for (declarations in ACCEPTED)
						accept(compiler, declarations);
				reject(compiler, shared("@:noGc @:keep function f(at:Int):List return Cons(at, End);"),
					'"Main.f" is @:noGc but');
				reject(compiler,
					shared("@:noGc @:keep function f(at:Int):List { var all = List.End; for (round in 0...at)"
					+ " all = Cons(round, all); return all; }"),
					"uses a case of List whose first use makes an object");
				reject(compiler, DEFERRED,
					'"Main.f" is @:noGc but keeps a Vec in a box the optimizer could not remove');
				// Boxed by the method on HashLink and by its call on Wasm, which names the method and not its copy for the field.
				reject(compiler,
					shared("@:noGc struct Reading { public var x:Float; public function part(by:Float = 1.0):Null<Float> {"
					+ " var sum = x; for (_ in 0...2) sum += by; return sum; } }\nclass Gauge { public var at = Reading(1.0); public function new() {} }\n"
					+ "@:noGc @:keep function f(gauge:Gauge):Float return gauge.at.part() ?? 0.5;\n@:keep function gauges() return f(Gauge());"),
					'"Reading.part"');
				// Inlined into a caller without the mark, and never called.
				reject(compiler, shared("@:noGc function f(at:Int):List return at > 1 ? Cons(at, End) : End;\n"
					+ "@:keep function g(at:Int):Bool return f(at).match(End);"),
					'"Main.f" is @:noGc but');
				// A hook nobody sets in this program is still one that somebody may.
				reject(compiler,
					shared("@:noGc @:keep function f(hook:Hook, at:Int):Int { var total = 0; if (hook.last != null) { var all = List.End;"
					+ " for (round in 0...at) all = Cons(round, all); total += all.match(End) ? 1 : 0; } return total; }"),
					"uses a case of List whose first use makes an object");
			}
	}

	/** That what the audit accepts allocates nothing on Wasm either, where the programs of tests/programs count nothing. */
	static function counted():Void {
		var names = [for (declarations in UNIFORM) {
			var kept = Needed.present(declarations.splitOnceLast("@:keep function "), "a kept function").after;
			Needed.present(kept.splitOnce("("), "its arguments").before;
		}],
			// What the counter must see: a value that is made in the heap.
			made =
			"\n@:expose function boxed(at:Int):Int { LISTS[0] = Cons(at, End); return at; }\nfinal LISTS:Array<List> = [End];",
			program = shared(UNIFORM.join("\n").split("@:noGc @:keep").join("@:noGc @:expose")
			+ made);
		for (target in TARGETS)
			if (target != "hl")
				for (development in [false, true]) {
					var compiler = build(target, development);
					compiler.backendOptions = {
						target: target == "wasm32" ? Wasm32 : WasmGc,
						debugNames: development,
						developmentMetadata: development,
						wasmMemoryStats: target == "wasm32",
						wasmGcAllocationCount: target == "wasm-gc"
					};
					compiler.update("Main.hx", source(program));
					var bytes = BackendArtifacts.wasm(compiler.compile("Main").artifact).bytes,
						directory = Files.workingDirectory().toString() + "/out/test-tools";
					if (!HostFiles.exists(directory))
						HostFiles.createDirectory(directory);
					var path = '$directory/no-gc-islands-$target-$development-${SystemRandom.next(0x7fffffff)}.wasm';
					HostFiles.writeBytes(path, bytes);
					// The first round makes what a program makes once, as the runtime's own state.
					var script =
						'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;'
						+ 'e.main();const c=e.__allocation_count||e["haxeon.memory.allocation_count"];let bad=0;'
						+ 'for(const name of ${DynamicJson.stringify(names)}){const f=e[name]||e["Main."+name];f(0);const before=c();'
						+ 'for(let at=0;at<50;at++)if(!Number.isFinite(f(at)))throw Error(name);const made=c()-before;'
						+ 'if(made!==0){bad++;console.error(name+" made "+made+" objects");}}const box=e.boxed||e["Main.boxed"];box(0);const before=c();'
						+ 'box(1);if(c()===before)throw Error("nothing is counted");process.exit(bad?1:0);';
					var status = ProcessStatus.run("node", ["-e", script, path]);
					HostFiles.deleteFile(path);
					if (status != 0)
						wrong.push('allocates on $target, development $development');
				}
	}

	static function build(target:String, development:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.configure('no-gc-islands-$target-$development', "no-gc-islands", BackendTargets.defines(target));
		compiler.developmentMetadata = development;
		return compiler;
	}

	static function shared(declarations:String):String
		return SHARED
			+ "\nfinal PLACERS:Array<Placer> = [Slow(), Fast()];\nfinal VECS = [Vec(1.0, 2.0), Vec(0.5, 0.25)];\n"
			+ declarations;

	/** What only the audit of the optimized code can tell (`IrNoGcAudit`): an error at the source of what stayed in the heap. */
	static function audited(compiler:Compiler):Void {
		reject(compiler,
			"enum List { End; Cons(value:Int, next:List); }\n@:noGc @:keep function f(tail:List):List return Cons(1, tail);",
			"keeps a List in an object the optimizer could not remove");
		reject(compiler, "enum List { End; Cons(value:Int, next:List); }\n@:noGc @:keep function f():List return End;",
			"uses a case of List whose first use makes an object");
		reject(compiler, DEFERRED, '"Main.f" is @:noGc but keeps a Vec in a box the optimizer could not remove');
		// A copy of the function, in another ABI or for a type, is the function.
		reject(compiler,
			"enum List { End; Cons(value:Vec, next:List); }\n@:noGc function f<T>(at:T, by:Vec, tail:List):List return Cons(by.add(by), tail);\n"
			+ "@:keep function g(tail:List):List return f(1, Vec(1.0, 2.0), tail);",
			'"Main.f" is @:noGc but keeps a Vec in a box');
		// Without the mark the same code is anyone's.
		accept(compiler, DEFERRED.split("@:noGc @:keep").join("@:keep"));
	}

	static final DEFERRED = "@:noGc @:keep function f(all:Array<Vec>, by:Vec):Float { var sum = by; defer all[0] = sum;"
		+ " for (index in 0...4) sum = sum.add(by); return sum.x; }";

	/** A session audits an island again when its code or what it calls changes, fails while it fails, and compiles once it does not. */
	static function auditedAgain():Void {
		var compiler = new Compiler("stdlib"),
			good = "@:noGc @:keep function f(at:Int):Shape return Circle(at);",
			bad = "enum List { End; Cons(value:Int, next:List); }\n@:noGc @:keep function f(at:Int):List return End;";
		accept(compiler, good);
		compiler.options = new CompileOptions({checkReuse: true});
		for (_ in 0...2) {
			reject(compiler, bad, "a case of List");
			// The function that failed has no memo: an edit elsewhere finds it again.
			reject(compiler, bad + "\nfunction other():Int return 1;", "a case of List");
			accept(compiler, good + "\nfunction other():Int return 2;");
			accept(compiler, good);
		}
		// Only the mark changes.
		accept(compiler, DEFERRED.split("@:noGc @:keep").join("@:keep"));
		reject(compiler, DEFERRED, "keeps a Vec in a box");
		accept(compiler, DEFERRED.split("@:noGc @:keep").join("@:keep"));
	}

	/**
	 * An analysis asked to audit (`AnalysisRequest.auditsNoGc`), as `haxeon check` and the editor ask, finds what only the build's
	 * optimized code shows, at the same place, and compiles nothing for a program with no island of its own.
	 */
	static function auditedInChecks():Void {
		var bad =
			"enum List { End; Cons(value:Int, next:List); }\n@:noGc function f(tail:List):List return Cons(1, tail);\n",
			calls = "function main():Int return switch f(End) { case Cons(at, _): at; case End: 0; };",
			good = "@:noGc function f(at:Int):Int return at + 1;\nfunction main():Int return f(1);";
		for (target in ["hl", "wasm32", "wasm-gc"]) {
			function made():Compiler {
				var compiler = new Compiler("stdlib");
				if (target != "hl")
					compiler.configure('checked:$target', 'checked:$target', BackendTargets.defines(target));
				return compiler;
			}
			var build = made(), check = made();
			build.update("Main.hx", bad + calls);
			var expected = failure(build);
			if (expected == null || expected.code != "E1038") {
				wrong.push('$target: the build accepts what it should reject');
				continue;
			}
			var expectedText = expected.format();
			function expect(what:String, text:String, error:Bool, audits:Int):Void {
				check.update("Main.hx", text);
				var found = checked(check, "Main", []);
				if ((found == null ? null : found.format()) != (error ? expectedText : null))
					wrong.push('$target: $what: ${found == null ? "no error" : found.format()}');
				if (check.noGcCheck.audits != audits)
					wrong.push('$target: $what: ${check.noGcCheck.audits} audits, not $audits');
			}
			// The standard library's islands are not the program's.
			expect("no island", 'function main():Int return Math.floor(Math.sqrt(4.0));', false, 0);
			expect("an island", good, false, 1);
			expect("the same program", good, false, 1);
			expect("an object kept", bad + calls, true, 2);
			expect("the same failing program", bad + calls, true, 2);
			expect("the island mended", good, false, 3);
			expect("the mark taken away", (bad + calls).split("@:noGc ").join(""), false, 3);
		}
		// A build that has no audit has none in its check.
		var plain = new Compiler("stdlib");
		plain.options = new CompileOptions({inlining: false});
		plain.update("Main.hx", bad + calls);
		if (checked(plain, "Main", []) != null || plain.noGcCheck.audits != 0)
			wrong.push("a check without inlining audits, as its build does not");
		// A library has no entry, and an editor's file no `main`: each island is judged as it is written.
		var library = new Compiler("stdlib"), editor = new Compiler("stdlib");
		editor.analysisOnly = true;
		library.update("Lists.hx", bad);
		editor.update("Lists.hx", bad);
		for (found in [
			checked(library, compiler.modules.ModuleReachability.NO_ENTRY, ["Lists"]),
			checked(editor, "Lists", [])
		])
			if (found == null || found.code != "E1038" || found.span.file.path != "Lists.hx")
				wrong.push('a program with no entry: ${found == null ? "no error" : found.format()}');
		var lists = editor.modules.get("Lists");
		if (lists == null
			|| [for (diagnostic in lists.diagnostics) if (diagnostic.code == "E1038") diagnostic].length != 1)
			wrong.push("an audit's error stays on its module, once");
	}

	/**
	 * The audit is of the session that analyses: over edits it types only what changed, makes no compiler beside it, leaves none of
	 * the code it lowered there, and the errors come and go with the edits. Only what the islands do not tell alone lowers the
	 * program, and not again while the code around them is the same.
	 */
	static function auditedInOneSession():Void {
		var check = new Compiler("stdlib"),
			list = "enum List { End; Cons(value:Int, next:List); }\nenum Step { Stay; Go(by:Int); }\n",
			calls = "import Other;\nfunction main():Int { var kept = [for (word in ['a', 'b']) word => Other.plain(1)];"
				+ " var add = (by:Int) -> by + (kept['a'] ?? 0); return add(Other.asked(2)); }",
			around =
				"function plain(value:Int):Int return value + 1;\nfunction asked(at:Int):Int return made(at, End) == null ? 1 : 2;\n",
			good =
				"@:noGc function made(at:Int, tail:List):Null<List> { var next = at + 1; return next > 0 ? tail : null; }",
			also =
				"@:noGc function made(at:Int, tail:List):Null<List> { var next = at + 2; return next > 0 ? tail : null; }",
			bad = "@:noGc function made(at:Int, tail:List):Null<List> { var next = at + 1; return Cons(next, tail); }",
			worse =
				"@:noGc function made(at:Int, tail:List):Null<List> { var next = at + 3; return Cons(next, tail); }",
			steps = (by:Int) -> "@:noGc function made(at:Int, tail:List):Null<List> { var step = at > " + by
				+ " ? Go(at) : Stay; return switch step { case Go(more): more > 1 ? tail : null; case Stay: tail; }; }";
		function step(what:String, island:String, error:Bool, audits:Int, whole:Int, ?others:String,
				typedAlso:Int = 0):Void {
			check.update("Other.hx", list + (others ?? around) + island);
			var text:Null<String> = null, typed:Null<Array<String>> = null;
			try
				typed = check.analyze("Main", null, {
					requireEntry: true,
					indexSemantics: false,
					fastCheck: true,
					auditsNoGc: true
				}).retyped
			catch (failed:CompileError)
				text = failed.diagnostic.format();
			var build = new Compiler("stdlib");
			build.update("Main.hx", calls);
			build.update("Other.hx", list + (others ?? around) + island);
			var built = failure(build);
			if (text != (built == null ? null : built.format()) || (text != null) != error)
				wrong.push('$what: the check says ${text ?? "nothing"}, the build ${built == null ? "nothing" : built.format()}');
			if (typed != null && audits > 1 && typed.length > 1 + typedAlso)
				wrong.push('$what: the check typed ${typed.join(", ")} again');
			var audit = check.noGcCheck;
			if (audit.audits != audits || audit.wholePrograms != whole)
				wrong.push('$what: ${audit.audits} audits, ${audit.wholePrograms} of a whole program, not $audits and $whole');
			for (name => module in check.modules)
				for (unit in module.units.all)
					if (unit.ir != null)
						wrong.push('$what: the audit left code in module $name');
		}
		check.update("Main.hx", calls);
		step("an island", good, false, 1, 0);
		step("its body edited", also, false, 2, 0);
		step("an object kept", bad, true, 3, 1);
		step("another", worse, true, 4, 1);
		step("mended", good, false, 5, 1);
		step("broken again", bad, true, 6, 1);
		step("code around it edited", good, false, 7, 1, around.split("value + 1").join("value + 2"), 1);
		step("that code as it was", good, false, 8, 1, around, 1);
		step("an enum the program unboxes", steps(1), false, 9, 1);
		step("its body edited too", steps(2), false, 10, 1);
		step("no enum", good, false, 11, 1);
		// The session builds what it analysed.
		try
			check.compile("Main", null, false)
		catch (error:CompileError)
			wrong.push('the build after its audits: ${error.diagnostic.format()}');
	}

	/** What the programs of `judgedAlone` declare beside their islands. */
	static final SURROUNDINGS = [
		"struct Spot { public var x:Float; public var y:Float; }",
		"enum Fault { Missing; Code(at:Int); }",
		"enum Turn { Halt; Left(by:Float); }",
		"@:noGc interface Shape { function at(index:Int):Spot; }",
		"@:noGc class Round implements Shape { public function new() {} public function at(index:Int):Spot return Spot(index, 1.0);",
		"  public function sides(index:Int):Int { var sum = 0; for (round in 0...index) sum += round; return sum; } }",
		"@:noGc class Oval extends Round { public function new() super(); override public function sides(index:Int):Int return index * 2; }",
		"@:noGc class Square implements Shape { public function new() {} public function at(index:Int):Spot return Spot(1.0, index); }",
		"final ROUNDS:Array<Round> = [Round(), Oval()];\nfinal SHAPES:Array<Shape> = [Round(), Square()];"
	].join("\n");

	static final FOUND =
		"@:noGc function found(at:Int):Result<Spot, Fault> { var sum = at; for (round in 0...3) sum += round;"
		+ " return sum < 5 ? Err(Code(sum)) : Ok(Spot(sum, 1.0)); }\n"
		+ "@:noGc function island(at:Int):Float return switch found(at) { case Ok(spot): spot.x; case Err(Code(code)): code; case Err(_): 0.0; };";
	static final CHAIN = "enum Chain { End; Cons(value:Int, next:Chain); }\n";
	static final TURNED = "@:noGc function turned(at:Int):Turn { var sum = at; for (round in 0...3) sum += round;"
		+ " return sum < 5 ? Halt : Left(sum); }\n"
		+ "@:noGc function island(at:Int):Float return switch turned(at) { case Halt: 0.0; case Left(by): by; };";

	/**
	 * Islands whose answer other code has a say in, and how many programs were lowered whole after their first check and after the
	 * check of an edited island. What the typed program tells is not lowered; what it cannot tell is, and again while the build of
	 * an enum it keeps in objects fails, as only a program that builds tells which enums are.
	 */
	static final JUDGED:Array<{what:String, islands:String, whole:Array<Int>}> = [
		{what: "a Result of a struct and an enum", islands: FOUND, whole: [0, 0]},
		{what: "an enum of the program's own", islands: TURNED, whole: [0, 0]},
		{
			what: "an overridden method",
			islands: "@:noGc function island(at:Int):Float return ROUNDS[at & 1].sides(at);",
			whole: [0, 0]
		},
		{
			what: "an interface's method that returns a struct",
			islands: "@:noGc function island(at:Int):Float return SHAPES[at & 1].at(at).x;",
			whole: [0, 0]
		},
		{
			what: "a function also used as a value",
			islands: "@:noGc function moved(spot:Spot, by:Null<Float>):Spot { var sum = 0.0; for (round in 0...3) sum += round;"
				+ " return Spot(spot.x + sum, by ?? 1.0); }\nfinal MOVES:Array<(Spot, Null<Float>) -> Spot> = [moved];\n"
				+ "@:noGc function island(at:Int):Float return moved(Spot(at, 2.0), at > 2 ? null : 0.5).x;",
			whole: [0, 0]
		},
		{
			what: "an enum in a generic class, which the build unboxes",
			islands: TURNED
				+ "\nclass Kept<T> { public var value:T; public function new(value:T) this.value = value; }\n"
				+ "@:keep function kept(at:Int):Kept<Turn> return Kept(turned(at));",
			whole: [1, 1]
		},
		{
			what: "an enum other code makes a value of any type",
			islands: TURNED + "\n@:keep function escaped(at:Int):Dynamic return turned(at);",
			whole: [1, 2]
		},
		{
			what: "an enum other code throws",
			islands: TURNED + "\n@:keep function thrown(at:Int):Void { final turn = turned(at); throw turn; }",
			whole: [1, 2]
		},
		{
			what: "an enum in a structure other code prints",
			islands: TURNED
				+ "\n@:keep function printed(at:Int):String return runtime.ValueText.of({turn: turned(at)});",
			whole: [1, 2]
		},
		{
			what: "an enum where other code reads enums by reflection",
			islands: TURNED
				+ "\n@:keep function named(value:Dynamic):Bool return runtime.EnumOf.enumOf(value) == null;",
			whole: [1, 2]
		},
		{
			what: "islands that fail and are called by none but each other",
			islands: CHAIN
				+ "@:noGc function island(at:Int):Float return at;\n@:noGc function made(at:Int):Chain return Cons(at, End);\n"
				+ "@:noGc function unreached(at:Int):Chain return at > 1 ? made(at) : unreached(at + 1);",
			whole: [0, 0]
		},
		{
			what: "an island that fails and that a function nothing calls does",
			islands: CHAIN
				+ "@:noGc function island(at:Int):Float return at;\n@:noGc function made(at:Int):Chain return Cons(at, End);\n"
				+ "function unreached(at:Int):Bool return made(at).match(End);",
			whole: [1, 2]
		},
		{
			what: "an island that fails and is called",
			islands: CHAIN + "@:noGc function made(at:Int):Chain return Cons(at, End);\n"
				+ "@:noGc function island(at:Int):Float return (made(at).match(End) ? 1.0 : 0.0);",
			whole: [1, 1]
		},
		{
			what: "an island that fails and is kept",
			islands: CHAIN + "@:noGc @:keep function made(at:Int):Chain return Cons(at, End);\n"
				+ "@:noGc function island(at:Int):Float return at;",
			whole: [0, 0]
		}
	];

	/**
	 * The islands of `JUDGED` are judged as their build does, on the way they are said to be, the first time and after an edit of an
	 * island; and a session that takes both ways (`--check-reuse`) finds no difference.
	 */
	static function judgedAlone():Void {
		for (judged in JUDGED) {
			var check = new Compiler("stdlib"), both = new Compiler("stdlib"), build = new Compiler("stdlib");
			for (compiler in [check, both, build]) {
				compiler.options = new CompileOptions({checkReuse: compiler == both});
			}
			for (edit in 0...2) {
				var text = SURROUNDINGS + "\n"
					+ judged.islands.split("at:Int):Float return").join('at:Int):Float return $edit + ')
					+ "\nfunction main():Int return Math.trunc(island(3));";
				for (compiler in [check, both, build])
					compiler.update("Main.hx", text);
				var built = failure(build),
					expected = built == null ? null : built.format(),
					found = checked(check, "Main", []),
					whole = check.noGcCheck.wholePrograms;
				if ((found == null ? null : found.format()) != expected)
					wrong.push('${judged.what}: the check says ${found == null ? "nothing" : found.format()}, the build ${expected ?? "nothing"}');
				if (built != null && built.code != "E1038")
					wrong.push('${judged.what}: the program is wrong: $expected');
				if (whole != judged.whole[edit])
					wrong.push('${judged.what}, edit $edit: $whole programs were lowered whole, not ${judged.whole[edit]} (${check.noGcCheck.wholeFor ?? "none for the last"})');
				try {
					var again = checked(both, "Main", []);
					if ((again == null ? null : again.format()) != expected)
						wrong.push('${judged.what}: both ways say ${again == null ? "nothing" : again.format()}, the build ${expected ?? "nothing"}');
				} catch (error:Exception)
					wrong.push('${judged.what}: ${error.message}');
			}
		}
	}

	/** An editor's session makes no objects of closures, which a program that has to be lowered whole has nonetheless. */
	static function editorWithClosures():Void {
		var editor = new Compiler("stdlib"), build = new Compiler("stdlib");
		editor.analysisOnly = true;
		for (island in [
			"case Go(more): more; case Stay: 0; }",
			"case Go(more): more + 1; case Stay: made(at, End) == null ? 1 : 0; }"
		]) {
			var text = "enum List { End; Cons(value:Int, next:List); }\nenum Step { Stay; Go(by:Int); }\n"
				+ "@:noGc function made(at:Int, tail:List):List return Cons(at, tail);\n"
				+ "@:noGc function walked(at:Int, step:Step):Int return switch step { "
				+ island
				+ "\nclass Held { public var call:Int -> Int = by -> by + 1; public function new() {} }\n"
				+ "final CALLS:Array<Int -> Int> = [by -> by * 2];\n"
				+ "function main():Int { var total = 0; var add = (by:Int) -> { total += by; [for (at in 0...by) () -> at + total].length; };"
				+ " return add(walked(2, Go(3))) + Held().call(1) + CALLS[0](2); }";
			editor.update("Main.hx", text);
			build.update("Main.hx", text);
			var found = checked(editor, "Main", []), built = failure(build);
			if ((found == null ? null : found.format()) != (built == null ? null : built.format()))
				wrong.push('an editor of closures: ${found == null ? "no error" : found.format()}, built: ${built == null ? "no error" : built.format()}');
		}
		if (editor.noGcCheck.wholePrograms == 0)
			wrong.push("an editor of closures: its program was not lowered whole");
	}

	/** The error a check of `compiler`'s program reports, or null. */
	static function checked(compiler:Compiler, entry:String, roots:Array<String>):Null<Diagnostic> {
		try
			compiler.analyze(entry, null, {
				requireEntry: entry == "Main",
				roots: roots,
				indexSemantics: false,
				fastCheck: true,
				auditsNoGc: true
			})
		catch (error:CompileError)
			return error.diagnostic;
		return null;
	}

	/** Taking a mark away, in another module, fails the callers that need it; giving it back lets them compile. */
	static function marksChange():Void {
		for (declaration in [
			"@:noGc function helper():Int return 1;",
			"@:noGc class Helper { public static function helper():Int return 1; }"
		]) {
			var call = !declaration.contains("class") ? "Other.helper()" : "Helper.helper()",
				compiler = new Compiler("stdlib");
			compiler.update("Other.hx", declaration);
			compiler.update("Main.hx",
				'import Other;\n@:noGc function island():Int return $call;\nfunction main():Int return island();');
			compiler.compile("Main");
			for (round in 0...2) {
				compiler.update("Other.hx", declaration.split("@:noGc ").join(""));
				var found = failure(compiler);
				if (found == null || found.code != "E1038")
					wrong.push('without its mark, still accepted: $declaration');
				compiler.update("Other.hx", declaration);
				found = failure(compiler);
				if (found != null)
					wrong.push('with its mark back: ${found.format()}');
			}
		}
	}

	/**
	 * W1012: a live build, which has no audit, names each call of an island that boxes a nullable number there alone. The calls listed
	 * as boxing were measured to allocate in one, and the others not to.
	 */
	static function liveBoxes():Void {
		var declarations = [
			"@:noGc interface Node { function give(at:Int):Null<Float>; function take(at:Null<Int64>):Int; function flag(at:Null<Bool>):Null<Bool>;"
				+ " function place(at:Null<Vec>):Null<Vec>; function by(at:Int, ?scale:Float):Int; }",
			"@:noGc class Tone implements Node { public function new() {} public function give(at:Int):Null<Float> return at == 0 ? null : 1.5;"
				+ " public function take(at:Null<Int64>):Int return at == null ? 0 : 1; public function flag(at:Null<Bool>):Null<Bool> return at;"
				+ " public function place(at:Null<Vec>):Null<Vec> return at; public function by(at:Int, ?scale:Float):Int return at; }",
			"@:noGc class Loud extends Tone { public function new() super(); override public function give(at:Int):Null<Float> return null; }"
		].join("\n"),
			boxing = [
				"function gives(on:Node):Float return on.give(1) ?? 0.0;" => 'call of "Node.give" boxes a Null<Float>',
				"function takes(on:Node):Int return on.take(5);" => 'call of "Node.take" boxes a Null<Int64>',
				"function scales(on:Node):Int return on.by(1, 0.5);" => 'call of "Node.by" boxes a Null<Float>',
				"function overridden(on:Tone):Float return on.give(1) ?? 0.0;"
					=> 'call of "Tone.give" boxes a Null<Float>'
			],
			silent = [
				"function flags(on:Node):Bool return on.flag(true) ?? false;",
				"function places(on:Node):Float return on.place(Vec(1.0, 2.0))?.x ?? 0.0;",
				"function omits(on:Node):Int return on.by(1) + on.take(null);",
				"function inherited(on:Tone):Int return on.take(5);",
				"function exact(on:Loud):Float return on.give(1) ?? 0.0;",
				"@:noWarning(\"live-no-gc-box\") function quiet(on:Node):Float return on.give(1) ?? 0.0;"
			],
			islands = [for (code in boxing.keys()) "@:noGc @:keep " + code]
				.concat([for (code in silent) "@:noGc @:keep " + code]),
			text = declarations + "\n" + islands.join("\n")
				+ "\n@:keep function unmarked(on:Node):Float return on.give(1) ?? 0.0;",
			expected = [for (fragment in boxing) fragment],
			live = new Compiler("stdlib");
		live.livePatching = true;
		warns(live, text, expected);
		// Again in the session: unchanged, then without the calls, then with them.
		warns(live, text + "\nfunction other():Int return 1;", expected);
		warns(live, declarations, []);
		warns(live, text, expected);
		warns(new Compiler("stdlib"), text, []);
	}

	/** Expects `declarations` to compile with one W1012 for each of `fragments` and no other. */
	static function warns(compiler:Compiler, declarations:String, fragments:Array<String>):Void {
		compiler.update("Main.hx", source(declarations));
		var error = failure(compiler);
		if (error != null) {
			wrong.push('rejected: ${error.format()}');
			return;
		}
		var found = [for (warning in compiler.warnings(["Main"])) if (warning.code == "W1012") warning.message];
		for (fragment in fragments)
			if (found.filter(message -> message.contains(fragment)).length != 1)
				wrong.push('expected one W1012 "$fragment", got $found');
		if (found.length != fragments.length)
			wrong.push('expected ${fragments.length} W1012, got $found');
	}

	static function source(declarations:String):String
		return PRELUDE + "\n" + declarations + "\nfunction main():Int return 0;";

	static function failure(compiler:Compiler):Null<Diagnostic> {
		try
			compiler.compile("Main")
		catch (error:CompileError)
			return error.diagnostic;
		return null;
	}

	/** What `accept` and `reject` found wrong, all of it reported at once. */
	static final wrong:Array<String> = [];

	static function accept(compiler:Compiler, declarations:String):Void {
		compiler.update("Main.hx", source(declarations));
		var found = failure(compiler);
		if (found != null)
			wrong.push('rejected: $declarations: ${found.format()}');
		if (!compiler.isWasmTarget())
			checksAlike(declarations, source(declarations), found);
	}

	/** Expects `declarations` to be rejected with E1038 in `Main.hx`, with `fragment` in the message. */
	static function reject(compiler:Compiler, declarations:String, fragment:String):Void {
		compiler.update("Main.hx", source(declarations));
		var found = failure(compiler);
		if (found == null)
			wrong.push('accepted: $declarations');
		else if (found.code != "E1038" || !found.message.contains(fragment) || found.span.file.path != "Main.hx")
			wrong.push('expected E1038 "$fragment" for $declarations, got ${found.format()}');
		if (!compiler.isWasmTarget())
			checksAlike(declarations, source(declarations), found);
	}

	/**
	 * The check of every program `accept` and `reject` build for HashLink, one session's, each program an edit of the last; then the
	 * same with `--check-reuse`: the islands judged alone are judged in their whole program too, and the two are compared.
	 * Made on first use: this main shares a program with the others (`NamedMains`), which also runs from directories without `stdlib`.
	 */
	static var checks:Null<Array<Compiler>>;

	static function checkSessions():Array<Compiler> {
		var sessions = checks;
		if (sessions == null) {
			var proving = new Compiler("stdlib");
			proving.options = new CompileOptions({checkReuse: true});
			sessions = checks = [new Compiler("stdlib"), proving];
		}
		return sessions;
	}

	/** Expects checks of the program `text` to report `built`, what its build did. */
	static function checksAlike(what:String, text:String, built:Null<Diagnostic>):Void {
		for (check in checkSessions()) {
			check.update("Main.hx", text);
			var found = checked(check, "Main", []);
			if ((found == null ? null : found.format()) != (built == null ? null : built.format()))
				wrong.push('the check differs from the build of $what: ${found == null ? "no error" : found.format()}');
		}
	}
}
