import compiler.Compiler;
import compiler.backend.hl.HlStaticLink;
import compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.ir.inspect.IrInterpreter;
import compiler.query.QueryStore.StoredQueries;

/**
 * A lazy body-only restart from a persisted query store (ADR 0025, F5.3c) skips `registerProgramTypes` on kept
 * declarations, so kept `Equatable` structs must still retain their value-equality providers when an edited body
 * introduces a `Dynamic` equality (`IrValueDynamicDispatch`).
 */
class ValueEqualityRestartMain {
	static inline final IDENTITY = "value equality restart test";

	static final MODELS = [
		"package lib;",
		"interface Shape extends Equatable {",
		"\tfunction area():Int;",
		"}",
		"struct Inner implements Equatable {",
		"\tpublic final v:Int;",
		"\tpublic function new(v:Int) this.v = v;",
		"}",
		"struct Foo implements Shape {",
		"\tpublic final inner:Inner;",
		"\tpublic function new(v:Int) this.inner = new Inner(v);",
		"\tpublic function area():Int return inner.v;",
		"}",
		"struct Bar implements Equatable {",
		"\tpublic final y:Null<Inner>;",
		"\tpublic function new(y:Null<Inner>) this.y = y;",
		"}",
		"struct Box<T:Equatable> implements Equatable {",
		"\tpublic final value:T;",
		"\tpublic function new(value:T) this.value = value;",
		"}"
	].join("\n");

	static final LOCAL = [
		"struct LocalStruct implements Equatable {",
		"\tpublic final v:Int;",
		"\tpublic function new(v:Int) this.v = v;",
		"}"
	].join("\n");

	static final MAIN_BEFORE = [
		"import lib.Models.Foo;",
		"import lib.Models.Bar;",
		"import lib.Models.Box;",
		"import lib.Models.Inner;",
		"import Local;",
		"function main():Int {",
		"\tvar a = new LocalStruct(1);",
		"\tvar f = new Foo(2);",
		"\tvar b = new Box<Int>(3);",
		"\treturn a.v + f.area() + b.value;",
		"}"
	].join("\n");

	static final MAIN_AFTER_FIRST = [
		"import lib.Models.Foo;",
		"import lib.Models.Bar;",
		"import lib.Models.Box;",
		"import lib.Models.Inner;",
		"import Local;",
		"function main():Int {",
		"\tvar a1:Dynamic = new LocalStruct(1);",
		"\tvar a2:Dynamic = new LocalStruct(1);",
		"\tvar f1:Dynamic = new Foo(2);",
		"\tvar f2:Dynamic = new Foo(2);",
		"\tvar b1:Dynamic = new Box<Int>(3);",
		"\tvar b2:Dynamic = new Box<Int>(3);",
		"\treturn (a1 == a2 && f1 == f2 && b1 == b2 && f1 != b1) ? 42 : 1;",
		"}"
	].join("\n");

	static final MAIN_AFTER_SECOND = [
		"import lib.Models.Foo;",
		"import lib.Models.Bar;",
		"import lib.Models.Box;",
		"import lib.Models.Inner;",
		"import Local;",
		"function main():Int {",
		"\tvar r1:Dynamic = new Bar(new Inner(7));",
		"\tvar r2:Dynamic = new Bar(new Inner(7));",
		"\tvar r3:Dynamic = new Bar(null);",
		"\treturn (r1 == r2 && r1 != r3) ? 42 : 1;",
		"}"
	].join("\n");

	static function main():Void {
		var baseSources:Map<String, String> = [
			"lib/Models.hx" => MODELS,
			"Local.hx" => LOCAL,
			"Main.hx" => MAIN_BEFORE
		];
		var first = compile(baseSources, null);
		expect(run(first.result) == 6, "initial build evaluates to 6");
		var seg1 = save(first.session);

		// First lazy body-only restart: adds Dynamic equality on kept structs (direct, via sub-interface, and generic).
		var edited1:Map<String, String> = [
			"lib/Models.hx" => MODELS,
			"Local.hx" => LOCAL,
			"Main.hx" => MAIN_AFTER_FIRST
		];
		var second = compile(edited1, [seg1]);
		expect(run(second.result) == 42, "first lazy restart evaluates Dynamic struct equalities to 42");
		var fresh1 = compile(edited1, null);
		expect(sameBytes(fresh1.result, second.result),
			"first lazy restart matches fresh build bytes");
		var seg2 = save(second.session);

		// Second lazy body-only restart: introduces Dynamic equality on Bar (never constructed in build 1 or 2).
		var edited2:Map<String, String> = [
			"lib/Models.hx" => MODELS,
			"Local.hx" => LOCAL,
			"Main.hx" => MAIN_AFTER_SECOND
		];
		var third = compile(edited2, [seg2]);
		expect(run(third.result) == 42, "second lazy restart evaluates Bar with Null<Inner> to 42");
		var fresh2 = compile(edited2, null);
		expect(sameBytes(fresh2.result, third.result),
			"second lazy restart matches fresh build bytes");

		println("PASS: lazy body-only restarts keep value-equality providers for kept Equatable structs");
	}

	static function compile(sources:Map<String, String>,
			segments:Null<Array<std.bytes.Bytes>>):{
				session:Compiler,
				result:compiler.Compiler.CompileResult
			} {
		var session = segments == null
			? new Compiler("stdlib")
			: new Compiler("stdlib", null, null, new StoredQueries(IDENTITY, segments, true));
		session.livePatching = false;
		if (segments != null)
			expect(session.storeLoaded, "query store loaded");
		for (path => text in sources)
			session.update(path, text);
		return {session: session, result: session.compile("Main")};
	}

	static function save(target:Compiler):std.bytes.Bytes {
		target.state.storedModules.capture(target.state);
		return target.state.queries.save(IDENTITY, true).bytes();
	}

	static function sameBytes(left:compiler.Compiler.CompileResult, right:compiler.Compiler.CompileResult):Bool
		return BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(left.artifact))
			.sameBytes(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(right.artifact)));

	static function run(result:compiler.Compiler.CompileResult):Int
		return new IrInterpreter(result.ir).run("Main.main");

	static function expect(value:Bool, message:String):Void
		if (!value)
			throw message;
}
