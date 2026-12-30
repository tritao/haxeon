import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import compiler.query.QueryStore.StoredQueries;
import std.Exception;

/**
 * A field `@:nullSafety(Off)` exempts is stored as nullable however the build is made (`TypedField.nullSafetyOff`): by a compile
 * that keeps no session, which releases metadata arguments once typing ends, by a session's build, and by a compiler restarted
 * from the query store, which keeps metadata names alone. A compile server's build of the compiler, whose `DeclarationIndex`
 * holds such fields, wrote other code than a one-shot compile of the same sources until the field carried it (the edit replay).
 */
class NullSafetyOffFieldMain {
	static inline final IDENTITY = "null safety off field test";

	static final SOURCES = [
		"Box.hx" => "class Box { public function new() {} public function value():Int return 1; }",
		"Holder.hx" => "class Holder { @:nullSafety(Off) public final exempt:Box; public final checked:Box; "
			+ "public function new() { exempt = new Box(); checked = new Box(); } "
			+ "public function sum():Int return exempt.value() + checked.value(); }",
		"Main.hx" => "function main():Int return new Holder().sum();"
	];

	static function compiler(keepSession:Bool, ?store:StoredQueries):Compiler {
		var result = new Compiler("stdlib", null, null, store);
		// Live patching keeps declaration expressions past typing; a plain one-shot compile releases them.
		result.livePatching = false;
		// A compile that keeps no session keeps its IR program only when asked to, for the test to read.
		result.options = new CompileOptions({
			keepSession: keepSession,
			keepIr: true,
			nullSafety: [new NullSafetyRule("", Strict)]
		});
		for (path => text in SOURCES)
			result.update(path, text);
		return result;
	}

	/** Whether each of Holder's fields is stored as non-null in `result`, as `name=flag` in field order. */
	static function storage(result:compiler.Compiler.CompileResult):String {
		for (object in result.ir.objects)
			if (object.name == "Holder")
				return [for (field in object.fields) field.name + "=" + (field.nonNull == true)].join(",");
		throw new Exception("the program has no Holder object");
	}

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			throw new Exception(message);

	static function main():Void {
		var expected = "exempt=false,checked=true";
		var oneShot = storage(compiler(false).compile("Main", null, false));
		expect(oneShot == expected, 'a compile that keeps no session stores Holder as $oneShot, not $expected');

		var session = compiler(true);
		var built = storage(session.compile("Main"));
		expect(built == expected, 'a session build stores Holder as $built, not $expected');
		var whole = session.state.queries.save(IDENTITY, true).bytes();

		var restarted = compiler(true, new StoredQueries(IDENTITY, [whole]));
		expect(restarted.storeLoaded, "the store loads");
		var restored = storage(restarted.compile("Main"));
		expect(restored == expected,
			'a build restarted from the query store stores Holder as $restored, not $expected');
		// An edit after the restart types Holder again from its text and rebuilds its object.
		restarted.update("Holder.hx", SOURCES.get("Holder.hx") + "\n");
		var edited = storage(restarted.compile("Main"));
		expect(edited == expected, 'an edit after the restart stores Holder as $edited, not $expected');
		println("PASS: a field null safety is off for is stored as nullable by every kind of build");
	}
}
