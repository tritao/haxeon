import compiler.Compiler;
import compiler.core.Diagnostic;

/**
 * docs/design/BORROWED_VIEWS.md, phases 1 and 2: a value of a `@:borrowedView` type reads memory another value owns, so it lives in
 * locals, arguments and results. E1037 names each use that could keep it longer: a field, a global, an array, a map, a
 * structure, an enum case, a type argument, `Dynamic`, an interface, a throw, a closure that is not only borrowed, and a return
 * or an assignment past the `scoped` binding it was made from, and a read after its owner ended or after an `await`. A type without the mark is untouched.
 */
class BorrowedViewsMain {
	static final PRELUDE = [
		"import std.bytes.Bytes;",
		"import std.bytes.BytesBuffer;",
		"import std.async.Future;",
		"import std.collections.Span;",
		"import std.collections.ReadonlySpan;",
		"class Memory implements Disposable {",
		"  public final bytes:Bytes = Bytes.alloc(16);",
		"  public function new() for (index in 0...16) bytes.set(index, index);",
		"  public function view():View return new View(bytes, 0, 16);",
		"  public function dispose():Void {}",
		"}",
		"interface Sized { function size():Int; }",
		"@:borrowedView",
		"struct View {",
		"  final bytes:Bytes;",
		"  final start:Int;",
		"  public final length:Int;",
		"  public function new(bytes:Bytes, start:Int, length:Int) {",
		"    this.bytes = bytes; this.start = start; this.length = length;",
		"  }",
		"  public function get(index:Int):Int return bytes.get(start + index);",
		"  public function slice(from:Int, count:Int):View return new View(bytes, start + from, count);",
		"}",
		"function sum(view:View):Int {",
		"  var total = 0;",
		"  for (index in 0...view.length) total += view.get(index);",
		"  return total;",
		"}",
		"function keep(@:escaping action:() -> Int):() -> Int return action;",
		"function apply(action:() -> Int):Int return action();",
		"function same<T>(value:T):T return value;",
		"class Arena implements Disposable {",
		"  final bytes:Bytes = Bytes.alloc(16);",
		"  public function new() for (index in 0...16) bytes.set(index, index);",
		"  public function view():View return new View(bytes, 0, 16);",
		"  public function reset():Void {}",
		"  public function trim():Void {}",
		"  public function dispose():Void {}",
		"}",
	].join("\n");

	/** Uses that keep nothing, each a function whose result `main` adds up. */
	static final BORROWS = [
		"function middle(view:View):View return view.slice(4, 4);",
		"function locals():Int {",
		"  scoped var memory = new Memory();",
		"  var all = memory.view();",
		"  var part = all.slice(1, 3);",
		"  part = middle(all);",
		"  return sum(part) + all.get(15);",
		"}",
		"function chooses(view:View, first:Bool):View {",
		"  var picked = first ? view.slice(0, 2) : view;",
		"  return picked;",
		"}",
		"function nullable(view:Null<View>):Int return view == null ? 0 : view.length;",
		"function rebinds(view:View):Int {",
		"  var rest = view, total = 0;",
		"  while (rest.length > 0) { total += rest.get(0); rest = rest.slice(1, rest.length - 1); }",
		"  return total;",
		"}",
		"function lends(view:View):Int return apply(() -> view.get(3)) + [1, 2].filter(value -> view.get(value) > 1).length;",
		"function inner(memory:Memory):View {",
		"  var kept = memory.view();",
		"  { scoped var other = new Memory(); var short = other.view(); kept = kept.slice(short.get(1), 2); }",
		"  return kept;",
		"}",
		"function buffered(buffer:BytesBuffer, other:BytesBuffer):Int { buffer.reset(); buffer.writeByte(1);",
		"  buffer.writeView(buffer.asView());",
		"  var view = buffer.asView(); other.writeView(view); other.writeByte(view.get(0)); buffer.getBytes();",
		"  view.length + buffer.rawBytes().length;",
		"  buffer.writeByte(2); view = buffer.asView();",
		"  return view.length + view.get(2) + other.length; }",
		"function callback(read:(View) -> Int):Int { scoped var memory = new Memory(); return read(memory.view()); }",
		"@:borrowedView struct Pair { public final first:View; public final second:View;",
		"  public function new(first:View, second:View) { this.first = first; this.second = second; } }",
		"function pairs(view:View):Int { var pair = new Pair(view, view.slice(1, 1)); return pair.first.length + pair.second.get(0); }",
	].join("\n");

	static final PAIR = "@:borrowedView struct Pair { public final first:View; public final second:View;"
		+ " public function new(first:View, second:View) { this.first = first; this.second = second; } }";

	static final ASYNC = "function tick():Future<Int> return Future.resolved(1); ";

	/** Uses that are over before the memory ends or an `await` begins, and views made again after. */
	static final ENDS = [
		ASYNC,
		"function again():Int {",
		"  var arena = new Arena(), view = arena.view(), total = view.get(1);",
		"  arena.reset();",
		"  view = arena.view();",
		"  total += view.get(2);",
		"  arena.dispose();",
		"  return total;",
		"}",
		"function frames():Int {",
		"  var arena = new Arena(), total = 0;",
		"  defer arena.dispose();",
		"  for (round in 0...3) { var view = arena.view(); total += view.get(round); arena.reset(); }",
		"  var first:Null<View> = null;",
		"  while (total < 9) { arena.reset(); first = arena.view(); total += first.get(3); }",
		"  return total;",
		"}",
		"function apart(kept:Arena):View {",
		"  var other = new Arena(), view = kept.view(), short = other.view();",
		"  defer other.dispose();",
		"  view = view.slice(short.get(4), 2);",
		"  other.reset();",
		"  return view;",
		"}",
		"function covers(arena:Arena, first:Bool):Int {",
		"  var view = arena.view();",
		"  arena.reset();",
		"  switch first { case true: view = arena.view(); case false: view = arena.view().slice(1, 1); }",
		"  return view.get(0);",
		"}",
		"async function empties(arena:Arena):Future<Int> {",
		"  var view:Null<View> = arena.view(), total = view == null ? 0 : view.get(1);",
		"  view = null;",
		"  total += await tick();",
		"  return view == null ? total : 0;",
		"}",
		"function leaves(arena:Arena, ends:Bool):Int {",
		"  var view = arena.view();",
		"  if (ends) { arena.reset(); return 0; }",
		"  return view.get(5);",
		"}",
		"async function before(arena:Arena, given:View):Future<Int> {",
		"  var view = arena.view(), total = view.get(1) + given.get(1);",
		"  total += await tick();",
		"  var fresh = arena.view();",
		"  total += fresh.get(2) + apply(() -> fresh.get(3));",
		"  view = fresh.slice(4, 2);",
		"  return total + view.get(0);",
		"}",
		"async function rounds(arena:Arena):Future<Int> {",
		"  var total = 0;",
		"  for (n in 0...3) {",
		"    var view = arena.view();",
		"    if (view.get(n) > 0) total += view.get(n);",
		"    total += await tick();",
		"    arena.reset();",
		"  }",
		"  return total;",
		"}",
		"async function cleans(arena:Arena):Future<Int> {",
		"  scoped var own = new Arena();",
		"  defer arena.reset();",
		"  var total = await tick();",
		"  { scoped var other = new Arena(); total += other.view().get(2); }",
		"  try { total += await tick() + own.view().get(1); } catch (_:Int) {}",
		"  var view = arena.view(), mine = own.view();",
		"  return total + view.get(3) + mine.get(4);",
		"}",
		"function value(future:Future<Int>):Int return switch future.outcome { case Success(value): value; default: -1000; }",
	].join("\n");

	static final MAIN = [
		"function main():Int {",
		"  var memory = new Memory(), view = memory.view();",
		"  return locals() + chooses(view, true).length + nullable(view) + nullable(null) + rebinds(view)",
		"    + lends(view) + inner(memory).get(0) + callback(sum) + callback(other -> other.length) + pairs(view)",
		"    + buffered(new BytesBuffer(), new BytesBuffer());",
		"}",
	].join("\n");

	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", [PRELUDE, BORROWS, MAIN].join("\n"));
		// locals 4+5+6+7 + 15; chooses 2; nullable 16; rebinds 120; lends 3 + 1; inner 1; callback 120 + 16; pairs 16 + 1;
		// buffered 3 + 2 + 3.
		var exit = GeneratedProgramRunner.exitCode(compiler.compile("Main"));
		// An exit code has eight bits.
		if (exit != (37 + 2 + 16 + 120 + 4 + 1 + 120 + 16 + 17 + 8) % 256)
			throw 'the borrowing program computed $exit';

		var ending = new Compiler("stdlib");
		ending.update("Main.hx", [
			PRELUDE,
			ENDS,
			"function main():Int { var arena = new Arena(); return again() + frames() + apart(arena).get(0)",
			"  + leaves(arena, false) + leaves(arena, true) + value(before(arena, arena.view())) + value(rounds(arena))",
			"  + value(cleans(arena)) + covers(arena, false) + value(empties(arena)); }"
		].join("\n"));
		// again 1 + 2; frames 3 + 3 + 3; apart 4; leaves 5; before 2 + 1 + 5 + 4; rounds 3 + 3; cleans 1 + 2 + 2 + 3 + 4; covers 1;
		// empties 1 + 1.
		exit = GeneratedProgramRunner.exitCode(ending.compile("Main"));
		if (exit != 3 + 9 + 4 + 5 + 12 + 6 + 12 + 1 + 2)
			throw 'the program whose owners end computed $exit';

		// Declarations.
		reject("class Holder { var kept:View; public function new(view:View) kept = view; }", "stored in field");
		reject("class Holder { var kept:Null<View> = null; public function new() {} }", "stored in field");
		reject("class Holder { static var shared:Null<View> = null; }", "stored in field");
		reject("class Holder { var all:Array<View> = []; public function new() {} }", "stored in field");
		reject("struct Plain { final view:View; public function new(view:View) this.view = view; }", "stored in field");
		reject("@:borrowedView struct Many { final views:Array<View>; public function new() views = []; }",
			"stored in field");
		reject("var shared:Null<View> = null;", "stored in field");
		reject("enum Held { Some(view:View); None; }", "stored in enum case");
		reject("function takes(all:Array<View>):Int return all.length;", "held by an argument");
		reject("function gives():Map<Int, View> return [];", "held by the result");

		// Bodies.
		reject("function array(view:View):Int { var all = [view]; return all.length; }", "stored in a container");
		reject("function grows(view:View):Int { var all:Array<View> = []; all.push(view); return all.length; }",
			"stored in a container");
		reject("function map(view:View):Int { var all = [1 => view]; return 0; }", "stored in a container");
		reject("function structure(view:View):Int { var held = {view: view}; return 0; }", "stored in a container");
		reject("function dynamic(view:View):Dynamic return view;", "converted to Dynamic");
		reject("function converts(view:View):Int { var value:Dynamic = view; return 0; }", "converted to Dynamic");
		reject("function throws(view:View):Int { throw view; }", "is thrown");
		reject("function generic(view:View):Int return same(view).length;", "is a type argument");
		reject("enum Maybe<T> { One(value:T); None; } function some(view:View):Int { var held = Maybe.One(view); return 0; }",
			"stored in a container");

		// Closures.
		reject("function escapes(view:View):() -> Int return () -> view.length;", "captured by a closure");
		reject("function kept(view:View):Int return keep(() -> view.length)();", "captured by a closure");
		reject("function nested(view:View):Int return apply(() -> keep(() -> view.length)());",
			"captured by a closure");
		reject("function inside():Int return apply(() -> { var all = [new Memory().view()]; return all.length; });",
			"stored in a container");

		// Scoped owners.
		reject("function past():View { scoped var memory = new Memory(); return memory.view(); }",
			'returned past the scoped binding "memory"');
		reject("function sliced():View { scoped var memory = new Memory(); return memory.view().slice(1, 2); }",
			"returned past");
		reject("function local():View { scoped var memory = new Memory(); var view = memory.view();"
			+ " var part = view.slice(1, 2); return part; }", "returned past");
		reject("function relayed():View { scoped var memory = new Memory(); return middle(memory.view()); }"
			+ " function middle(view:View):View return view.slice(1, 1);", "returned past");
		reject("function outlives():Int { var view = new Memory().view();"
			+ " { scoped var memory = new Memory(); view = memory.view(); } return view.length; }",
			"assigned to a variable that outlives");
		reject("function argument(view:View):Int { { scoped var memory = new Memory(); view = memory.view(); }"
			+ " return view.length; }", "assigned to a variable that outlives");

		// Owners that end.
		for (method in ["dispose", "reset", "trim"]) {
			var end = 'is used after "arena.$method()"';
			reject('function ends():Int { var arena = new Arena(), view = arena.view(); arena.$method(); return view.length; }',
				end);
			reject('function lent(arena:Arena):Int { var view = arena.view(); arena.$method(); return sum(view); }',
				end);
		}
		// Whatever changes a buffer may move its storage, and leave a view with the old one.
		for (call in [
			"reset()", "trim()", "ensure(8)", "reserve(4)", "patchByte(0, 1)", "patchInt32(0, 1)", "add(bytes)",
			"addByte(1)", "addBytes(bytes, 0, 1)", "addString(\"a\")", "addUInt16(1)", "addInt32(1)", "addInt64(1)",
			"addFloat(1)", "addDouble(1)", "writeByte(1)", "writeUInt16(1)", "writeInt32(1)", "writeUInt32(1)",
			"writeInt64(1)", "writeFloat(1)", "writeDouble(1)", "writeVarUInt(1)", "writeVarInt(1)", "writeUtf8(\"a\")",
			"writeView(bytes.view())"
		]) {
			var end = 'is used after "buffer.${Needed.present(call.splitOnce("("), call).before}()"';
			reject('function buffered(buffer:BytesBuffer, bytes:Bytes):Int { var view = buffer.asView(); buffer.$call;'
				+ ' return view.length; }', end);
		}
		reject("function part(buffer:BytesBuffer):Int { var part = buffer.asView().slice(0, 1); buffer.writeByte(1);"
			+ " return part.get(0); }", 'is used after "buffer.writeByte()"');
		reject("function itself(buffer:BytesBuffer):Int { var view = buffer.asView(); buffer.writeView(view); return view.length; }",
			'is used after "buffer.writeView()"');
		reject("function rounds(buffer:BytesBuffer):Void { var view = buffer.asView();"
			+ " for (_ in 0...2) buffer.writeByte(view.get(0)); }", 'is used after "buffer.writeByte()"');
		reject("class Encoder { final buffer = new BytesBuffer(); public function new() {}"
			+ " public function run():Int { var view = buffer.asView(); buffer.reserve(4); return view.length; } }",
			'is used after "this.buffer.reserve()"');
		reject("function written(buffer:BytesBuffer):View2 { defer buffer.writeByte(1); return buffer.asView(); }"
			+ " typedef View2 = std.bytes.BytesView;", 'is returned past the `defer` that calls "buffer.writeByte()"');
		reject("typedef Old = BytesBuffer; function old(buffer:Old):Int { var view = buffer.asView();"
			+ " buffer.addByte(1); return view.length; }", 'is used after "buffer.addByte()"');
		reject("function part(arena:Arena):Int { var part = arena.view().slice(1, 2); arena.reset(); return part.get(0); }",
			'is used after "arena.reset()"');
		reject("function copied(arena:Arena):Int { var view = arena.view(), other = view; arena.reset(); return other.get(0); }",
			"is used after");
		reject("function held(arena:Arena):Int { var pair = new Pair(arena.view(), arena.view()); arena.reset();"
			+ " return pair.first.length; } " + PAIR, "is used after");
		reject("function maybe(arena:Arena, ends:Bool):Int { var view = arena.view(); if (ends) arena.reset();"
			+ " return view.length; }", "is used after");
		reject("function either(arena:Arena, kind:Int):Int { var view = arena.view(); switch kind { case 1: arena.reset();"
			+ " default: } return view.length; }", "is used after");
		reject("function rounds(arena:Arena):Int { var view = arena.view(), total = 0;"
			+ " for (_ in 0...3) { total += view.get(0); arena.reset(); } return total; }", "is used after");
		reject("function whiles(arena:Arena):Int { var view = arena.view(), total = 0;"
			+ " while (total < 9) { total += view.length; arena.reset(); } return total; }", "is used after");
		reject("function goesOn(arena:Arena):Int { var view = arena.view(), total = 0;"
			+ " for (n in 0...3) { total += view.get(0); if (n == 1) { arena.reset(); continue; } } return total; }",
			"is used after");
		reject("function leaves(arena:Arena):Int { var view = arena.view();"
			+ " while (true) { if (view.length > 3) { arena.reset(); break; } } return view.length; }",
			"is used after");
		reject("function caught(arena:Arena):Int { var view = arena.view();"
			+ " try { arena.reset(); throw 1; } catch (_:Int) { return view.length; } }", "is used after");
		reject("function alias(arena:Arena):Int { var view = arena.view(), same = arena; same.reset(); return view.length; }",
			"is used after");
		reject("function lambda(arena:Arena):Int { var view = arena.view(); arena.reset(); return apply(() -> view.length); }",
			"is used after");
		reject("function within(arena:Arena):Int return apply(() -> { var view = arena.view(); arena.reset(); return view.length; });",
			'"arena.reset()"');
		reject("class Frame { final arena = new Arena(); public function new() {}"
			+ " public function run():Int { var view = arena.view(); arena.reset(); return view.length; } }",
			'is used after "this.arena.reset()"');

		reject("final shared = new Arena(); function module():Int { var view = shared.view(); shared.reset(); return view.length; }",
			'is used after "shared.reset()"');
		reject("class Holder implements Disposable { public final arena = new Arena(); public function new() {}"
			+ " public function dispose():Void arena.dispose(); }"
			+ " function through(holder:Holder):Int { var view = holder.arena.view(); holder.dispose(); return view.length; }",
			'is used after "holder.dispose()"');

		// `defer`.
		reject("function past():View { var arena = new Arena(); defer arena.dispose(); return arena.view(); }",
			'is returned past the `defer` that calls "arena.dispose()"');
		reject("function local():View { var arena = new Arena(), view = arena.view(); defer { arena.dispose(); }"
			+ " var part = view.slice(1, 2); return part; }", "is returned past the `defer`");
		reject("function inner(arena:Arena):Int { var view = arena.view(); { defer arena.reset(); view = arena.view(); }"
			+ " return view.length; }", "is used after");
		reject("function order(arena:Arena):Int { var view = arena.view(); defer sum(view); arena.reset(); return 1; }",
			"is used after");

		// `await`.
		reject(ASYNC
			+ "async function over(arena:Arena):Future<Int> { var view = arena.view(); await tick(); return view.length; }",
			"is used after an `await`");
		reject(ASYNC + "async function given(view:View):Future<Int> { await tick(); return view.length; }",
			"is used after an `await`");
		reject(ASYNC + "async function argument(arena:Arena):Future<Int> return both(arena.view(), await tick());"
			+ " function both(view:View, value:Int):Int return view.length + value;", "is used after an `await`");
		reject(ASYNC + "async function receiver(arena:Arena):Future<Int> return arena.view().get(await tick());",
			"is used after an `await`");
		reject(ASYNC + "async function rounds(arena:Arena):Future<Int> { var view = arena.view(), total = 0;"
			+ " for (n in 0...3) { total += view.get(n); await tick(); } return total; }", "is used after an `await`");
		reject(ASYNC + "async function branch(arena:Arena, waits:Bool):Future<Int> { var view = arena.view();"
			+ " if (waits) await tick(); return view.length; }", "is used after an `await`");
		reject(ASYNC + "async function handler(arena:Arena):Future<Int> { var view = arena.view();"
			+ " try { await tick(); throw 1; } catch (_:Int) { return view.length; } }", "is used after an `await`");
		reject(ASYNC + "async function lambda(arena:Arena):Future<Int> { var view = arena.view(); await tick();"
			+ " return apply(() -> view.length); }", "is used after an `await`");
		reject(ASYNC + "function made(arena:Arena):() -> Future<Int> return async () -> { var view = arena.view();"
			+ " await tick(); return view.length; };", "is used after an `await`");
		reject(ASYNC
			+ "async function kept(arena:Arena):Future<Int> { var view = arena.view(), read = () -> view.length;"
			+ " await tick(); return read(); }", "captured by a closure");
		reject(ASYNC + "async function deferred(arena:Arena):Future<Int> { var view = arena.view(); defer sum(view);"
			+ " return await tick(); }", "is read by a `defer`");
		reject(ASYNC
			+ "async function array(arena:Arena):Future<Int> { var all = [arena.view()]; await tick(); return 0; }",
			"stored in a container");
		// What ends an owner does so in an `async` body too.
		reject(ASYNC + "async function ends():Future<Int> { await tick(); var arena = new Arena(), view = arena.view();"
			+ " arena.reset(); return view.length; }", 'is used after "arena.reset()"');
		reject(ASYNC + "async function block(arena:Arena):Future<Int> { await tick(); var view = arena.view();"
			+ " { scoped var other = new Arena(); view = other.view(); } return view.length; }",
			'is used after "other.dispose()"');
		reject(ASYNC + "async function late(arena:Arena):Future<Int> { await tick(); var view = arena.view();"
			+ " if (view.length > 1) { defer arena.reset(); view = arena.view(); } return view.length; }",
			'is used after "arena.reset()"');

		// The library's views.
		reject("function mapped(path:String):Null<std.bytes.BytesView> {"
			+ " scoped var file = std.fs.MappedFile.openRead(path).unwrap(); return file.view(); }", "returned past");

		for (made in [
			"allocBytes(4)",
			"alloc<Int>(4)",
			"allocBytes(4).asView()",
			"list<Int>(4)",
			"list<Int>(4).asSlice()"
		]) {
			var type = made == "list<Int>(4)" ? "std.memory.ArenaList<Int>"
				: made == "allocBytes(4)" ? "std.memory.Arena.ArenaSlice<UInt8>"
				: made.contains("asView") ? "std.bytes.BytesView" : "std.memory.Arena.ArenaSlice<Int>";
			reject('function ends():Int { var arena = new std.memory.Arena(), view = arena.$made; arena.reset();'
				+ ' return view.length; }', 'is used after "arena.reset()"');
			reject('function past():Int { var arena = new std.memory.Arena(); return [arena.$made].length; }',
				"stored in a container");
			reject('function boxed(arena:std.memory.Arena):Dynamic return arena.$made;', "converted to Dynamic");
			reject('class Holder { var kept:$type; public function new() {} }',
				"stored in field");
			reject('function past():$type { scoped var arena = new std.memory.Arena(); return arena.$made; }',
				"returned past");
			reject(ASYNC
				+ 'async function over(arena:std.memory.Arena):Future<Int> { var view = arena.$made; await tick();'
				+ ' return view.length; }', "is used after an `await`");
		}

		// A text over an arena's bytes, and what is cut from it, end with the arena; a list may not grow after.
		for (made in ["", ".trim()", ".slice(1, 2)"]) {
			var text = 'std.text.StringView.ofUtf8(arena.allocBytes(4).asView())$made';
			reject('function ends():Int { var arena = new std.memory.Arena(), view = $text; arena.reset();'
				+ ' return view.parseInt(0); }', 'is used after "arena.reset()"');
			reject('function past():std.text.StringView { scoped var arena = new std.memory.Arena(); return $text; }',
				"returned past");
			reject('function deferred():std.text.StringView { var arena = new std.memory.Arena(); defer arena.dispose();'
				+ ' return $text; }', "is returned past");
		}
		reject("function grows():Void { var arena = new std.memory.Arena(), list = arena.list<Int>(4); arena.reset(); list.push(1); }",
			'is used after "arena.reset()"');

		// A part of an array or of bytes, whose memory the collector keeps, is as confined.
		for (made in [
			"Span.of(all)",
			"ReadonlySpan.of(all)",
			"bytes.view()",
			"bytes.view(1, 2).slice(0, 1)",
			"std.text.StringView.ofUtf8(bytes.view())",
			"std.text.StringView.ofString(name)",
			"name.view()",
			"name.view().trim()"
		]) {
			var type = made.contains("StringView") || made.startsWith("name")
				? "std.text.StringView" : made.startsWith("S")
				? "Span<Int>" : made.startsWith("R")
				? "ReadonlySpan<Int>" : "std.bytes.BytesView",
				given = "all:Array<Int>, bytes:std.bytes.Bytes, name:String";
			reject('class Keeps { var kept:$type; public function new() {} }', "stored in field");
			reject('function past($given):Int return [$made].length;', "stored in a container");
			reject('function boxed($given):Dynamic return $made;', "converted to Dynamic");
			reject('function later($given):() -> Int { var view = $made; return () -> view.isEmpty() ? 0 : 1; }',
				"captured");
			reject(ASYNC
				+ 'async function over($given):Future<Int> { var view = $made; await tick(); return view.isEmpty() ? 0 : 1; }',
				"is used after an `await`");
		}

		// Without the mark the same type may be kept, and marking it fails who keeps it.
		var keeping = "class Holder { var kept:View; public function new(view:View) kept = view; }\n"
			+ "function all(view:View):Int return [view].length;";
		var incremental = new Compiler("stdlib");
		incremental.update("Main.hx", source(keeping).split("@:borrowedView\n").join(""));
		incremental.compile("Main");
		incremental.update("Main.hx", source(keeping));
		if (!failsWithEscape(incremental))
			throw "marking a type did not fail the class that keeps it";
		for (body in [
			"function all(view:View):Int return [view].length;",
			"function caught(view:View):() -> Int return () -> view.length;"
		]) {
			var split = new Compiler("stdlib"), views = PRELUDE;
			split.update("Views.hx", views.split("@:borrowedView\n").join(""));
			split.update("Main.hx", 'import Views;\n$body\nfunction main():Int return 0;');
			split.compile("Main");
			split.update("Views.hx", views);
			if (!failsWithEscape(split))
				throw 'marking a type did not fail another module: $body';
			split.update("Views.hx", views.split("@:borrowedView\n").join(""));
			split.compile("Main");
		}
		if (wrong.length > 0)
			throw wrong.join("\n");
		Sys.println("PASS: E1037 names each use that could keep a @:borrowedView value past the memory it reads");
	}

	static function source(declarations:String):String
		return PRELUDE + "\n" + declarations + "\nfunction main():Int return 0;";

	static function failsWithEscape(compiler:Compiler):Bool {
		try
			compiler.compile("Main")
		catch (error:CompileError)
			return error.diagnostic.code == "E1037";
		return false;
	}

	/** What `reject` found wrong, all of it reported at once. */
	static final wrong:Array<String> = [];

	/** Expects `declarations` to be rejected with E1037 in `Main.hx`, with `fragment` in the message. */
	static function reject(declarations:String, fragment:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", source(declarations));
		try
			compiler.compile("Main")
		catch (error:CompileError) {
			var found = error.diagnostic;
			if (found.code != "E1037" || !found.message.contains(fragment) || found.span.file.path != "Main.hx")
				wrong.push('expected E1037 "$fragment" for $declarations, got ${found.format()}');
			return;
		}
		wrong.push('accepted: $declarations');
	}
}
