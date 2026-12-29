import compiler.CompileOptions;
import compiler.Compiler;
import compiler.core.Diagnostic;

/**
 * What `std.collections.ReadonlyArray`, `ReadonlyMap` and `ReadonlySpan` do not allow: writing an element or entry, changing the
 * length and converting back to what does. `tests/programs/readonly-array.hx`, `readonly-map.hx` and `array-spans.hx` run what they do allow. Also that an
 * abstract's receiver decides the types its method's arguments convert to, and that a type parameter is inferred through an
 * implicit conversion, on which passing arrays and spans as views depends.
 */
class ReadonlyViewsMain {
	static function main():Void {
		accepts("a:Array<Int>", "var view:ReadonlyArray<Int> = a; return view[0] + view.length;");
		// The element store, plain and compound.
		for (view in ["ReadonlyArray", "ReadonlySpan"])
			for (write in ["v[0] = 1", "v[0] += 1", "v[0]++"])
				rejects('v:$view<Int>', '$write; return 0;', "E1");
		rejects("v:ReadonlyArray<Int>", "v[0] = 1; return 0;", "is indexed for reads only");
		// The methods of an array that write it.
		for (call in [
			"push(1)", "pop()", "shift()", "unshift(1)", "insert(0, 1)", "remove(1)", "splice(0, 1)", "resize(9, 0)",
			"truncate(0)", "reverse()", "sort((a, b) -> a - b)", "set(0, 1)", "reserve(9)", "fill(1)"
		])
			rejects("v:ReadonlyArray<Int>", 'v.$call; return 0;',
				'has no field ${Needed.present(call.splitOnce("("), call).before}');
		for (call in ["set(0, 1)", "fill(1)", "copyFrom(v)"])
			rejects("v:ReadonlySpan<Int>", 'v.$call; return 0;',
				'has no field ${Needed.present(call.splitOnce("("), call).before}');
		rejects("v:ReadonlyArray<Int>", "v.length = 0; return 0;", "E1");
		rejects("v:ReadonlySpan<Int>", "v.length = 0; return 0;", "E1");
		rejects("v:Span<Int>", "v.length = 0; return 0;", "E1");
		// No conversion back.
		rejects("v:ReadonlyArray<Int>", "var a:Array<Int> = v; return a.length;", "E1002");
		rejects("v:ReadonlyArray<Int>", "return Span.of(v).length;", "E1003");
		rejects("v:ReadonlySpan<Int>", "var s:Span<Int> = v; return s.length;", "E1002");
		rejects("v:Span<Int>", "var a:Array<Int> = v; return a.length;", "E1002");
		// Nor another way to the storage. (`ReadonlySpan.view` is `internal` to the standard library's package, which these
		// sources, compiled without packages, share.)
		rejects("v:ReadonlyArray<Int>", "return v.storage().length;", "E1030");

		// A map's entries, by index and by method, and its own type.
		accepts("m:Map<String, Int>",
			"var view:ReadonlyMap<String, Int> = m; return view.exists('a') ? view['a'] + view.size() : 0;");
		for (write in ["m['a'] = 1", "m['a'] += 1", "m['a']++"])
			rejects("m:ReadonlyMap<String, Int>", '$write; return 0;', "is indexed for reads only");
		for (call in ["set('a', 1)", "remove('a')", "clear()"])
			rejects("m:ReadonlyMap<String, Int>", 'm.$call; return 0;',
				'has no field ${Needed.present(call.splitOnce("("), call).before}');
		rejects("m:ReadonlyMap<String, Int>", "var w:Map<String, Int> = m; return w.size();", "E1002");
		rejects("m:ReadonlyMap<String, Int>", "return m['a'];", "E1005 Null safety");
		rejects("m:ReadonlyMap<String, Int>", "return m.exists(1) ? 1 : 0;", "E1009");
		rejects("m:Map<String, Int>", "var w:ReadonlyMap<Int, Int> = m; return w.size();", "E1002");

		// The receiver's type arguments stand: a wider value is refused, a narrower one converts.
		accepts("v:Span<Float>", "v[0] = 1; v.set(0, 2); v.fill(3); return 0;");
		rejects("v:Span<Int>", "v[0] = 1.5; return 0;", "E1009");
		rejects("v:Span<Int>", "v.fill(1.5); return 0;", "E1009");
		rejects("v:Span<Int>, w:ReadonlySpan<String>", "v.copyFrom(w); return 0;", "E1009");

		// Inference through `from` and `@:to`.
		accepts("a:Array<String>, s:Span<Float>", "return count(a) + size(s) + size(ReadonlySpan.empty<Int>());");
		accepts("m:Map<String, Array<Int>>", "return entries(m) + entries([1 => 'a']);");
		rejects("s:String", "return count(s);", "E1003");
		Sys.println("PASS: read-only arrays, maps and spans reject writes and conversions back");
	}

	static function rejects(parameters:String, body:String, expected:String):Void {
		var found = analyse(parameters, body);
		if (found.length != 1)
			throw '$parameters: $body: expected one error, got ${[for (each in found) each.format()]}';
		var message = found[0].code + " " + found[0].message;
		if (!message.contains(expected))
			throw '$parameters: $body: expected "$expected", got "$message"';
	}

	static function accepts(parameters:String, body:String):Void {
		var found = analyse(parameters, body);
		if (found.length > 0)
			throw '$parameters: $body: expected no error, got ${[for (each in found) each.format()]}';
	}

	static function analyse(parameters:String, body:String):Array<Diagnostic> {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({});
		compiler.update("app/Main.hx",
			'package app;\n'
			+ [for (name in ["ReadonlyArray", "ReadonlyMap", "ReadonlySpan", "Span"]) 'import std.collections.$name;\n']
			.join("")
			+ 'function count<T>(values:ReadonlyArray<T>):Int return values.length;\n'
			+ 'function size<T>(values:ReadonlySpan<T>):Int return values.length;\n'
			+ 'function entries<K, V>(values:ReadonlyMap<K, V>):Int return values.size();\n'
			+ 'function check($parameters):Int { $body }\nfunction main():Void {}\n');
		try {
			compiler.analyze("app.Main");
			return [];
		} catch (error:CompileError)
			return error.diagnostics;
	}
}
