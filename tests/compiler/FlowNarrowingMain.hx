import compiler.CompileOptions;
import compiler.Compiler;
import compiler.core.Diagnostic;

/**
 * Which operations a type test or null test of an element, or of a local in an `async` function, survives, and which end it. Each
 * case is the body of a function on a line of its own, so one build reports every case that is an error. What the accepted forms
 * give at run time are the programs' (`indexed-narrowing`, `async-narrowing`).
 */
class FlowNarrowingMain {
	static final PRELUDE = [
		"package app;",
		"import std.async.Future;",
		"enum Kind { One; Two(count:Int); }",
		"class Base { public function new() {} }",
		"class Named extends Base { public final kind:Kind = One; public final tag:Null<String> = null; public var mut:Null<String> = null; public var name:String; public function new(name:String) { super(); this.name = name; } }",
		"class Box { public var held:Base; public var i:Int = 0; public function new(held:Base) this.held = held; }",
		"class Clearing { public static var last:Null<Clearing> = null; public var text:Null<String> = 'a'; public var pure(get, never):Int; public var got(get, never):Int; public static var made(get, never):Int; public final run:() -> Bool; public function new() { run = () -> clear(); last = this; } static function clear():Bool { final it = last; if (it != null) it.text = null; return true; } function get_pure():Int return 1; function get_got():Int { clear(); return 1; } static function get_made():Int { clear(); return 1; } public var counted(get, never):Int; function get_counted():Int { final a = new Counter(1); final b = a - a; return b.toInt(); } public var alike(get, never):Bool; function get_alike():Bool return pure == 1; public function toString():String { clear(); return ''; } public function hasNext():Bool return clear(); public function next():Int return 1; }",
		"abstract Counter(Int) { public inline function new(n:Int) this = n; public inline function toInt():Int return this; @:op(A - B) public static function less(a:Counter, b:Counter):Counter { Clearing.last = null; return a; } }",
		"var si:Int = 0;",
		"var statics:Array<Null<Named>> = [];",
		"function other():Bool return Math.random() > 2;",
		"function make(named:Bool):Base return named ? new Named('n') : new Base();",
		"function mutate(list:Array<Base>):Bool { list[0] = new Base(); return true; }",
		"async function later(value:Int):Future<Int> { await Future.resolved(0); return value; }",
		"async function yes():Future<Bool> { await Future.resolved(0); return true; }",
		"function main():Void {}"
	];

	static final KEPT = [
		'a field over a getter that writes nothing'
			=> 'final c = new Clearing(); if (c.text != null && c.pure == 1) { final n = c.pure; return c.text.toUpperCase() + n; }',
		'a field over a getter that compares, with an operator loaded that writes'
			=> 'final c = new Clearing(); if (c.text != null && c.alike) return c.text.toUpperCase();',
		'a constant index'
			=> 'if (list[0] is Named) return list[0].name;',
		'a local index, over a write of another local'
			=> 'if (list[i] is Named) { var n = 0; n++; return list[i].name + n; }',
		'after a guard'
			=> 'if (!(list[0] is Named)) return ""; return list[0].name;',
		'the right operand'
			=> 'if (list[0] is Named && list[0].name == "x") return "x";',
		'a loop index'
			=> 'for (at in 0...list.length) if (list[at] is Named) return list[at].name;',
		'a nested element'
			=> 'final nested = [list]; return nested[0][i] is Named ? nested[0][i].name : "";',
		'an element tested for null'
			=> 'final all:Array<Null<Named>> = [null]; if (all[i] != null) return all[i].name;',
		'a local a closure writes, over a condition that calls nothing'
			=> 'var x:Null<Named> = null; final set = () -> { x = new Named("a"); }; set(); if (x == null || !x.kind.match(One) || x.name == "") return ""; return x.name;',
		'a map entry'
			=> 'final m = ["a" => list[0]]; if (m["a"] is Named) return m["a"].name;'
	];

	/** Every case reads what a test proved after something that may have changed it. */
	static final ENDED = [
		'a getter that writes'
			=> 'final c = new Clearing(); if (c.text != null) { final n = c.got; return c.text.toUpperCase() + n; }',
		'a field in a loop whose body runs an operator that writes'
			=> 'final c = new Clearing(); var n = 0; if (c.text != null) while (n++ < 2) { si += c.text.byteLength(); final a = new Counter(1); final b = a - a; } return "";',
		'a field over a getter that runs an operator that writes'
			=> 'final c = new Clearing(); if (c.text != null && c.counted == 1) return c.text.toUpperCase();',
		'a getter that writes, in the condition'
			=> 'final c = new Clearing(); if (c.text != null && c.got == 1) return c.text.toUpperCase();',
		'a static getter that writes'
			=> 'final c = new Clearing(); if (c.text != null) { final n = Clearing.made; return c.text.toUpperCase() + n; }',
		'a closure in a field'
			=> 'final c = new Clearing(); if (c.text != null) { c.run(); return c.text.toUpperCase(); }',
		'a closure in a field, in the condition'
			=> 'final c = new Clearing(); if (c.text != null && c.run()) return c.text.toUpperCase();',
		'an iterator method'
			=> 'final c = new Clearing(), it:Iterator<Int> = c; if (c.text != null) { it.hasNext(); return c.text.toUpperCase(); }',
		'a string conversion in the condition'
			=> 'final c = new Clearing(); if (c.text != null && "" + c == "") return c.text.toUpperCase();',
		'a store'
			=> 'if (list[0] is Named) { list[0] = make(false); return list[0].name; }',
		'a store through an alias'
			=> 'var o = list; if (list[0] is Named) { o[0] = make(false); return list[0].name; }',
		'push'
			=> 'if (list[0] is Named) { list.push(make(false)); return list[0].name; }',
		'insert'
			=> 'if (list[0] is Named) { list.insert(0, make(false)); return list[0].name; }',
		'pop'
			=> 'if (list[0] is Named) { list.pop(); return list[0].name; }',
		'reverse'
			=> 'if (list[0] is Named) { list.reverse(); return list[0].name; }',
		'a write of the index'
			=> 'if (list[i] is Named) { i = 1; return list[i].name; }',
		'an increment of the index'
			=> 'if (list[i] is Named) { i++; return list[i].name; }',
		'a postfix increment of the index'
			=> 'if (list[i] is Named) { var z = i++; return list[i].name + z; }',
		'a write of a static index'
			=> 'if (list[si] is Named) { si++; return list[si].name; }',
		'a postfix increment of a static index'
			=> 'if (list[si] is Named) { var z = si++; return list[si].name + z; }',
		'a write of a field index'
			=> 'var h = new Box(list[0]); if (list[h.i] is Named) { h.i = 1; return list[h.i].name; }',
		'an increment of a field index'
			=> 'var h = new Box(list[0]); if (list[h.i] is Named) { h.i++; return list[h.i].name; }',
		'a postfix increment of a field index'
			=> 'var h = new Box(list[0]); if (list[h.i] is Named) { var q = h.i++; return list[h.i].name; }',
		'another array'
			=> 'if (list[0] is Named) { list = [make(false)]; return list[0].name; }',
		'a call'
			=> 'if (list[0] is Named) { trace("a"); mutate(list); return list[0].name; }',
		'a call in the condition'
			=> 'if (list[0] is Named && mutate(list)) return list[0].name;',
		'a store later in the loop'
			=> 'if (list[0] is Named) { while (i < 3) { list[0].name = "x"; list[0] = make(false); i++; } }',
		'a store in a loop before'
			=> 'if (list[0] is Named) { while (i < 3) { list[0] = make(false); i++; } return list[0].name; }',
		'a store in one branch'
			=> 'if (list[0] is Named) { if (i > 0) list[0] = make(false); return list[0].name; }',
		'a store before the throw'
			=> 'if (list[0] is Named) { try { list[0] = make(false); throw "x"; } catch (e:String) { return list[0].name; } }',
		'a closure that writes the array'
			=> 'var f = () -> { list = [make(false)]; }; if (list[0] is Named) { f(); return list[0].name; }',
		'a closure run after a store'
			=> 'if (list[0] is Named) { var f = () -> list[0].name; list[0] = make(false); return f(); }',
		'a store above a nested element'
			=> 'var ll = [list]; if (ll[0][0] is Named) { ll[0] = [make(false)]; return ll[0][0].name; }',
		'a write of an element index'
			=> 'var ix = [0]; if (list[ix[0]] is Named) { ix[0] = 1; return list[ix[0]].name; }',
		'a write of a map entry index'
			=> 'var ix = ["a" => 0]; if (list[ix["a"]] is Named) { ix["a"] = 1; return list[ix["a"]].name; }',
		'one side of an or'
			=> 'if (list[0] is Named || i > 0) return list[0].name;',
		'another index'
			=> 'if (list[0] is Named) return list[1].name;',
		'a store through Dynamic'
			=> 'var d:Dynamic = list; if (list[0] is Named) { d[0] = make(false); return list[0].name; }',
		'a map store through an alias'
			=> 'var m = ["a" => list[0]], n = m; if (m["a"] is Named) { n["a"] = make(false); return m["a"].name; }',
		'a map remove through an alias'
			=> 'var m = ["a" => list[0]], n = m; if (m["a"] is Named) { n.remove("a"); return m["a"].name; }',
		'a call in the condition that writes the local'
			=> 'var x:Null<Named> = new Named("a"); final poke = () -> { x = null; return true; }; x = i == 0 ? new Named("b") : null; if (x != null && poke()) return x.name;',
		'a static array replaced'
			=> 'if (statics[0] != null) { statics = [null]; return statics[0].name; }',
		'a map entry above an element replaced'
			=> 'final m:Map<String, Array<Null<Named>>> = ["k" => [new Named("a")]]; if (m["k"] != null && m["k"][0] != null) { m["k"] = [null]; return m["k"][0].name; }',
		'null written in the condition'
			=> 'var x:Null<Named> = i == 0 ? new Named("b") : null; if (x != null && (x = null) == null) return x.name;',
		'a field map stored to by an equal key'
			=> 'final m:Map<String, Base> = ["k" => list[0]], k = "k", j = "k"; if (m[k] is Named) { m[j] = new Base(); return m[k].name; }',
		'an array store above a present map key'
			=> 'final maps:Array<Map<String, Named>> = [["k" => new Named("a")], []]; if (maps[0].exists("k")) { maps[0] = maps[1]; return maps[0]["k"].name; }',
		'a remove through an alias of a present map key'
			=> 'final m:Map<String, Named> = ["k" => new Named("a")], n = m; if (m.exists("k")) { n.remove("k"); return m["k"].name; }',
		'null stored in a map by an equal key'
			=> 'final m:Map<String, Null<Named>> = ["k" => new Named("a")], j = "k"; if (m["k"] != null) { m[j] = null; return m["k"].name; }',
		'a write in a loop condition'
			=> 'var y = list[0]; while (y is Named && (y = new Base()) != null) return y.name;'
	];

	static final KEPT_ASYNC = [
		'a final local over an await'
			=> 'final x = make(true); if (x is Named) { await later(1); return x.name; }',
		'a local nothing writes, over an await'
			=> 'var x = make(true); if (x is Named) { await later(1); return x.name; }',
		'a parameter over an await'
			=> 'if (p is Named) { await later(1); return p.name; }',
		'writes of other locals'
			=> 'var x = make(true), n = 0; if (x is Named) { n = await later(1); n++; while (n < 5) n += await later(1); return x.name + n; }',
		'an await in the condition'
			=> 'final x = make(true); if (x is Named && await yes() && x.name == "n") return x.name;',
		'null over an await'
			=> 'final s:Null<String> = other() ? null : "a"; if (s == null) return ""; await later(1); return "" + s.byteLength();',
		'a final field over an await'
			=> 'final n = new Named("a"); if (n.tag != null) { await later(1); return "" + n.tag.byteLength(); }'
	];

	static final ENDED_ASYNC = [
		'a write before the await'
			=> 'var x = make(true); if (x is Named) { x = make(false); await later(1); return x.name; }',
		'a write after the await'
			=> 'var x = make(true); if (x is Named) { await later(1); x = make(false); return x.name; }',
		'a closure that writes the local, over an await'
			=> 'var x = make(true); var f = () -> { x = make(false); }; if (x is Named) { await later(1); return x.name; }',
		'a call of a closure that writes the local'
			=> 'var x = make(true); var f = () -> { x = make(false); }; if (x is Named) { f(); return x.name; }',
		'a mutable field'
			=> 'final h = new Box(make(true)); if (h.held is Named) { await later(1); return h.held.name; }',
		'a mutable field tested for null'
			=> 'final n = new Named("a"); if (n.mut != null) { await later(1); return n.mut.byteLength() + ""; }',
		'an element'
			=> 'final l = [make(true)]; if (l[0] is Named) { await later(1); return l[0].name; }',
		'a write later in an awaiting loop'
			=> 'var x = make(true); if (x is Named) { var i = 0; while (i < 2) { trace(x.name); await later(1); x = make(false); i++; } }',
		'a write in an awaiting loop before'
			=> 'var x = make(true); if (x is Named) { for (i in 0...2) { await later(1); if (i == 1) x = make(false); } return x.name; }',
		'a write later in an awaiting do loop'
			=> 'var x = make(true); if (x is Named) { var i = 0; do { trace(x.name); await later(1); x = make(false); i++; } while (i < 2); }',
		'a write in an awaiting do condition'
			=> 'var x = make(true); if (x is Named) { var i = 0; do { trace(x.name); await later(1); i++; } while ({ x = make(false); i < 2; }); }',
		'a write later in a loop that does not await'
			=> 'var x = make(true); if (x is Named) { await later(1); var i = 0; while (i < 2) { trace(x.name); x = make(false); i++; } }',
		'a write in a loop before that does not await'
			=> 'var x = make(true); await later(1); if (x is Named) { for (i in 0...2) x = make(false); return x.name; }',
		'a write before the catch'
			=> 'var x = make(true); if (x is Named) { try { x = make(false); await later(1); } catch (e:String) { return x.name; } }',
		'a write in an awaiting branch'
			=> 'var x = make(true); if (x is Named) { if (await yes()) x = make(false); return x.name; }',
		'a write in a case'
			=> 'var x = make(true); if (x is Named) { switch (await later(1)) { case 1: x = make(false); default: } return x.name; }',
		'a write in the condition'
			=> 'var x = make(true); if (x is Named && await yes() && (x = make(false)) != null) return x.name;',
		'one side of an awaiting or'
			=> 'var x = make(true); if (x is Named || await yes()) return x.name;',
		'a write of a parameter'
			=> 'if (p is Named) { p = make(false); await later(1); return p.name; }',
		'a closure that writes a parameter'
			=> 'var f = () -> { p = make(false); }; if (p is Named) { await later(1); return p.name; }',
		'a write in a defer'
			=> 'var x = make(true); defer x = make(false); if (x is Named) { await later(1); return x.name; }',
		'an increment of the index'
			=> 'final l = [make(true), make(false)]; var i = 0; if (l[i] is Named) { i++; return l[i].name; }',
		'null written again'
			=> 'var s:Null<String> = "a"; if (s != null) { s = null; await later(1); return s; } var t:Null<String> = "b"; if (t != null) { t = null; return "" + t.byteLength(); }',
		'an async closure that writes the local'
			=> 'var x = make(true); final g = async () -> { await later(1); x = make(false); return 1; }; if (x is Named) { await g(); return x.name; }',
		'a write before a break'
			=> 'var x = make(true); if (x is Named) { while (true) { await later(1); if (other()) { x = make(false); break; } if (other()) break; } return x.name; }',
		'a write before a continue'
			=> 'var x = make(true); if (x is Named) { var i = 0; while (i < 3) { i++; trace(x.name); if (await yes()) { x = make(false); continue; } } }',
		'a write in a comprehension'
			=> 'var x = make(true); await later(1); if (x is Named) { var q = [for (i in 0...2) { x = make(false); i; }]; return x.name; }'
	];

	static function main():Void {
		var sync = "(list:Array<Base>, i:Int):String", async = "(p:Base):Future<String>";
		checkCases(KEPT, "function", sync, false);
		checkCases(ENDED, "function", sync, true);
		checkCases(KEPT_ASYNC, "async function", async, false);
		checkCases(ENDED_ASYNC, "async function", async, true);
		Sys.println("PASS: tests of elements and of locals in async functions narrow until something may have changed them");
	}

	/** Builds `cases` together, and checks that each is an error exactly when they are `rejected`. */
	static function checkCases(cases:Map<String, String>, keyword:String, signature:String, rejected:Bool):Void {
		var names = [for (name in cases.keys()) name],
			lines = PRELUDE.concat([
				for (index in 0...names.length)
					'$keyword case$index$signature { if (si >= 0) { ${cases.get(names[index])} } return ""; }'
			]),
			found:Map<Int, Array<String>> = [];
		for (each in errors(lines.join("\n"))) {
			var line = each.span.file.lineAt(each.span.start), messages = found.get(line) ?? [];
			messages.push(each.code + " " + each.message);
			found.set(line, messages);
		}
		for (index in 0...names.length) {
			var line = PRELUDE.length + index + 1, messages = found.get(line) ?? [];
			found.remove(line);
			if (rejected ? messages.length == 0
				|| Lambda.exists(messages, message -> !message.contains("E1005")) : messages.length > 0)
				throw '${rejected ? "Expected E1005 for" : "Expected no error for"} "${names[index]}", got $messages';
		}
		for (line => messages in found)
			throw 'Unexpected errors at line $line: $messages';
	}

	static function errors(source:String):Array<Diagnostic> {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({});
		compiler.update("app/Main.hx", source);
		try {
			compiler.compile("app.Main");
			return [];
		} catch (error:CompileError)
			return error.diagnostics;
	}
}
