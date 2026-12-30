using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;

/**
 * A program with an override bridge (`IrOverrideBridges`) must keep what `override-bridges` made of the functions an edit leaves
 * alone: each rewrite reads the slot signatures it called through, not a fact that changes every build. A warm build gives the
 * bytes of a fresh one, also after edits of a function that calls through an adapter and of the override the bridge is for.
 */
class OverrideBridgeReuseMain {
	/** A covariant return and a specialized generic base each give a slot another signature than the override's own. */
	static final SHAPES = [
		"Animal.hx" => "class Animal { public function new() {} public function self():Animal return this; "
			+ "public function legs():Int return 0; }",
		"Dog.hx" => "class Dog extends Animal { public function new() super(); "
			+ "override public function self():Dog return this; override public function legs():Int return 4; }",
		"Puppy.hx"
			=> "class Puppy extends Dog { public function new() super(); override public function self():Dog return this; }",
		"Base.hx" => "class Base<T> { public function new() {} public function pass(value:T):T return value; }",
		"Typed.hx" => typed(1),
		"Deeper.hx" => "class Deeper extends Typed { public function new() super(); "
			+ "override public function pass(value:Int):Int return value + 2; }"
	];

	static function typed(added:Int):String
		return "class Typed extends Base<Int> { public function new() super(); "
			+ 'override public function pass(value:Int):Int return value + $added; }';

	/** Virtual calls through the override's own types, which go through call adapters, and through the slot's. */
	static function caller(extra:Int):String
		return "class Caller { public static function own(dog:Dog, typed:Typed):Int "
			+ 'return dog.self().legs() + typed.pass($extra); '
			+ "public static function slot(animal:Animal, base:Base<Int>):Int "
			+ "return animal.self().legs() + base.pass(2); }";

	static function other(value:Int):String
		return 'class Other { public static function value():Int return $value; }';

	/** Enough callers with a virtual call of their own that rewriting every function shows. */
	static final FILLERS = 200;

	static function fillers():String {
		var text = "class Fillers { ";
		for (index in 0...FILLERS)
			text += 'public static function f$index(animal:Animal):Int return animal.legs() + $index; ';
		text += "public static function all(animal:Animal):Int { var total = 0; ";
		for (index in 0...FILLERS)
			text += 'total += f$index(animal); ';
		return text + "return total; } }";
	}

	static final MAIN = "class Main { static function main():Int return Caller.own(new Puppy(), new Deeper()) "
		+ "+ Caller.slot(new Dog(), new Typed()) + Fillers.all(new Dog()) + Other.value(); }";

	static function main():Void {
		for (check in [false, true]) {
			var files = [
				"Main.hx" => MAIN,
				"Caller.hx" => caller(1),
				"Other.hx" => other(1),
				"Fillers.hx" => fillers()
			];
			for (path => text in SHAPES)
				files.set(path, text);
			var session = compilerOf(files, check);
			session.compile("Main");
			// An unrelated body, a function that calls through the adapters, and the override a bridge calls.
			edit(session, files, check, "Other.hx", other(2), "an unrelated body");
			edit(session, files, check, "Other.hx", other(3), "an unrelated body again");
			edit(session, files, check, "Caller.hx", caller(5), "a caller through an adapter");
			edit(session, files, check, "Typed.hx", typed(3), "the bridged override");
			edit(session, files, check, "Other.hx", other(4), "an unrelated body after those");
		}
		println("override bridge reuse OK");
	}

	/** Replaces `path` in the session, whose warm module must be a fresh compiler's. */
	static function edit(session:Compiler, files:Map<String, String>, check:Bool, path:String, text:String,
			label:String):Void {
		files.set(path, text);
		session.update(path, text);
		var result = session.compile("Main"),
			warm = result.artifact.hashLink().hashLinkBytes().toBytes(),
			expected = compilerOf(files, false).withClassIdsOf(session)
				.compile("Main")
				.artifact.hashLink()
				.hashLinkBytes()
				.toBytes();
		if (warm.compare(expected) != 0)
			throw '$label (check=$check): the warm module differs from a fresh one (${warm.length} and ${expected.length} bytes)';
		// A checked build runs every stage again to compare it, so only an unchecked one counts what was reused.
		if (check)
			return;
		var visits = result.metrics.stageVisits;
		if (visits == null)
			throw '$label: the build counted no visits';
		var found = false;
		for (place in 0...visits.names.length)
			if (visits.names[place] == "override-bridges") {
				found = true;
				if (visits.given[place] < FILLERS
					|| 2 * (visits.compared[place] + visits.copied[place]) > visits.given[place])
					throw '$label: override-bridges looked at ${visits.compared[place]} and copied ${visits.copied[place]} of ${visits.given[place]} functions';
			}
		if (!found)
			throw '$label: override-bridges did not run';
		if (result.metrics.stageRewrites >= FILLERS)
			throw '$label: ${result.metrics.stageRewrites} functions were rewritten, as if every one had been again';
	}

	static function compilerOf(files:Map<String, String>, check:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({checkReuse: check, keepSession: true});
		compiler.livePatching = false;
		compiler.addSourceRoot("stdlib");
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}
}
