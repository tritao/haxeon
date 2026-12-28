using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.Compiler.CompileResult;
import compiler.Frontend;
import compiler.ir.IrSymbol;
import compiler.ir.passes.scalars.IrScalarArguments;

/**
 * The scalar argument ABI is a choice of candidates over the program and a rewrite of each function that reads, for each function
 * it names, whether that one is a candidate and as what (`IrScalarArguments`). So a warm build after an edit that changes no
 * candidate rewrites again only the edited function, and one after an edit that makes a function no candidate rewrites again its
 * callers but not those of another candidate. A rewrite reads the layout of each object it names, not every value object's
 * (`IrInlineValueLayout.layoutText`), so one after an edit of a value object no candidate names rewrites no caller again. Each warm
 * module is a fresh build's, as it is and checking its reuse.
 */
class ScalarArgumentsWarmEditMain {
	static final posSource =
		"struct Pos { public final x:Int; public final y:Int; public function new(x:Int, y:Int) { this.x = x; this.y = y; } }";
	static final sumSource = "class Sum { public static function of(p:Pos):Int return p.x + p.y; }";
	static final twiceSource = "class Twice { public static function of(p:Pos):Int return p.x * 2; }";
	static final useSumSource = "class UseSum { public static function run(n:Int):Int return Sum.of(new Pos(n, 1)); }";
	static final useTwiceSource =
		"class UseTwice { public static function run(n:Int):Int return Twice.of(new Pos(n, 2)); }";
	static final plainSource = "class Plain { public static function next(n:Int):Int return n + 1; }";
	static final otherSource = "struct Other { public final a:Int; public function new(a:Int) { this.a = a; } }";
	static final useOtherSource = "class UseOther { public static function run(n:Int):Int return new Other(n).a; }";
	static final mainSource =
		"class Main { static function main():Int return UseSum.run(1) + UseTwice.run(2) + Plain.next(3) + "
		+ "UseOther.run(4); }";

	static function initialSources():Map<String, String>
		return [
			"Pos.hx" => posSource,
			"Sum.hx" => sumSource,
			"Twice.hx" => twiceSource,
			"UseSum.hx" => useSumSource,
			"UseTwice.hx" => useTwiceSource,
			"Plain.hx" => plainSource,
			"Other.hx" => otherSource,
			"UseOther.hx" => useOtherSource,
			"Main.hx" => mainSource
		];

	/** Clone order follows the input even when it differs from lexical or call order. */
	static function checkCloneOrder():Void {
		var program = Frontend.compile(posSource
			+ " function twice(p:Pos):Int return p.x * 2; function sum(p:Pos):Int return p.x + p.y;"
			+ " function main():Int return sum(new Pos(1, 2)) + twice(new Pos(3, 4));");
		program.functions.sort((a, b) -> Reflect.compare(b.name, a.name));
		IrScalarArguments.rewrite(program);
		var twice = IrScalarArguments.PREFIX + Frontend.functionName("twice"),
			sum = IrScalarArguments.PREFIX + Frontend.functionName("sum");
		var names = [for (fn in program.functions) fn.name];
		if (names.indexOf(twice) < 0 || names.indexOf(twice) >= names.indexOf(sum))
			throw "Scalar clones lost the input functions' order";
	}

	/** A scalar clone is appended after the functions visited by the pass. Editing its source
	 * must refresh that appended position in the next pass as well as the original position. */
	static function checkCloneEdits():Void {
		var files = initialSources(), session = newCompiler(files, false);
		session.compile("Main");
		var stage = session.sessionScope.stageMemos.stage("scalar-closures");
		function cloneVersion():Int {
			var run = stage.lastRunState(null), input = run == null ? null : run.lastInput;

			if (input != null)
				for (index in 0...input.length) {
					var fn = input.at(index);
					if (StringTools.startsWith(fn.name, IrScalarArguments.PREFIX)
						&& StringTools.endsWith(fn.name, "Twice.of"))
						return fn.version;
				}
			throw "The scalar closure pass did not receive the Twice.of clone";
		}
		var previous = cloneVersion();
		for (factor in [3, 4, 2]) {
			var text = StringTools.replace(twiceSource, "p.x * 2", "p.x * " + factor);
			files.set("Twice.hx", text);
			session.update("Twice.hx", text);
			session.addSourceRoot("stdlib");
			var warm = session.compile("Main"), fresh = newCompiler(files, true).compile("Main");
			var current = cloneVersion();
			if (current == previous)
				throw 'Stale Twice.of clone after changing its factor to $factor';
			previous = current;
			if (warm.artifact.hashLink().hashLinkBytes().flatten()
				.compare(fresh.artifact.hashLink().hashLinkBytes().flatten()) != 0)
				throw 'Warm and fresh modules differ for factor $factor';
		}
	}

	/**
	 * A clone that stores its value argument whole into a field writes the argument's slots there, which it may only while the
	 * field holds that value inline: an edit of the field's type, or of the class that declares it, makes the clone again.
	 */
	static function checkFieldStoreEdits():Void {
		var keep = "class Keep { public var p:Pos; public function new() p = new Pos(0, 0);"
			+ " public function put(v:Pos):Void p = v; }",
			files = [
				"Pos.hx" => posSource,
				"Keep.hx" => keep,
				"Main.hx" => "class Main { static function main():Int { var k = new Keep(); k.put(new Pos(1, 2));"
					+ " return k == null ? 1 : 0; } }"
			];
		for (check in [false, true]) {
			var session = newCompiler(files, check);
			session.compile("Main");
			for (edited in [
				StringTools.replace(keep, "public var p:Pos;", "public var p:Null<Pos>;"),
				"class KeepBase { public var p:Pos; public function new() p = new Pos(0, 0); }"
					+ " class Keep extends KeepBase { public function new() super(); public function put(v:Pos):Void p = v; }",
				keep
			]) {
				files.set("Keep.hx", edited);
				session.update("Keep.hx", edited);
				session.addSourceRoot("stdlib");
				var warm = session.compile("Main"), fresh = newCompiler(files, false).compile("Main");
				if (warm.artifact.hashLink().hashLinkBytes().flatten()
					.compare(fresh.artifact.hashLink().hashLinkBytes().flatten()) != 0)
					throw 'Warm and fresh modules differ after editing Keep to: $edited${check ? ", checked" : ""}';
			}
			files.set("Keep.hx", keep);
		}
	}

	/**
	 * The declarations the scalar closures map are the last build's after an edit that changes none, so what later stages keep over
	 * them holds; an edit of a class whose field holds such a closure maps them again.
	 */
	static function checkClosureTables():Void {
		var hold =
			"class Hold { public var each:Pos->Int; public function new(@:escaping each:Pos->Int) this.each = each; }";
		for (check in [false, true]) {
			var files = [
				"Pos.hx" => posSource,
				"Sum.hx" => sumSource,
				"Plain.hx" => plainSource,
				"Hold.hx" => hold,
				"Main.hx" => "class Main { static function main():Int { var h = new Hold(Sum.of);"
					+ " return h.each(new Pos(1, 2)) + Plain.next(3); } }"
			];
			var session = newCompiler(files, check);
			session.compile("Main");
			var kept = session.sessionScope.stageMemos.scalarClosureTables, tables = kept.get();
			if (tables == null)
				throw "The scalar closures mapped no declaration of a program with a closure of a value";
			for (edited in [
				{file: "Plain.hx", text: StringTools.replace(plainSource, "n + 1", "n + 2"), keeps: true},
				{
					file: "Hold.hx",
					text: StringTools.replace(hold, "class Hold {",
						"class Hold { public var more:Null<Pos->Int> = null;"),
					keeps: false
				}
			]) {
				files.set(edited.file, edited.text);
				session.update(edited.file, edited.text);
				session.addSourceRoot("stdlib");
				var warm = session.compile("Main"), fresh = newCompiler(files, false).compile("Main");
				if (warm.artifact.hashLink().hashLinkBytes().flatten()
					.compare(fresh.artifact.hashLink().hashLinkBytes().flatten()) != 0)
					throw 'Warm and fresh modules differ after the edit of ${edited.file}${check ? ", checked" : ""}';
				var now = kept.get();
				// Checking reuse maps them each time, to compare.
				if (!check && (now == tables) != edited.keeps)
					throw 'The edit of ${edited.file} ${edited.keeps ? "mapped the declarations again" : "kept the declarations of before"}';
				tables = now;
			}
		}
	}

	static function main():Void {
		checkCloneOrder();
		checkClosureTables();
		checkCloneEdits();
		checkFieldStoreEdits();
		var failures:Array<String> = [];
		edit(failures, "a body edit that changes no candidate", files -> files.set("Plain.hx",
			StringTools.replace(plainSource, "n + 1", "n + 2")), ["Twice.of"], ["Plain.next"], [
				"UseSum.run",
				"UseTwice.run"
			]);
		// A candidate body edit that preserves eligibility must reuse CHOICE incrementally and rewrite no caller.
		edit(failures, "an edit of one candidate's body that keeps it one", files -> files.set("Twice.hx",
			StringTools.replace(twiceSource, "p.x * 2", "p.x * 3")), ["Twice.of"], [], [
				"UseSum.run",
				"UseTwice.run",
				"Plain.next"
			]);
		// What a call of a candidate reads of it includes its parameters' names: the first one's says whether it takes a receiver.
		edit(failures, "an edit of one candidate's signature", files -> files.set("Twice.hx",
			"class Twice { public static function of(q:Pos):Int return q.x * 2; }"), ["Twice.of"], ["UseTwice.run"], [
				"UseSum.run",
				"Plain.next"
			]);
		edit(failures, "an edit that makes one function no candidate", files -> files.set("Twice.hx",
			"class Twice { public static function of(p:Pos):Int { if (p.x < 0) throw p; return p.x * 2; } }"), [],
			["UseTwice.run"], ["UseSum.run", "Plain.next"]);
		edit(failures, "an edit of a value object no candidate names", files -> files.set("Other.hx",
			"struct Other { public final a:Int; public final b:Int; public function new(a:Int) { this.a = a; this.b = a; } }"),
			["Twice.of"], [], ["UseSum.run", "UseTwice.run", "Plain.next"]);
		if (failures.length > 0)
			throw failures.join("\n");
		Sys.println("PASS: a warm build rewrites again only the functions that name a scalar argument candidate or a value layout "
			+ "that changed");
	}

	/**
	 * Builds the sources, applies `change` and builds again in the same session: `Sum.of` stays a candidate, and so does each of
	 * `candidates`; the scalar argument rewrite of each function of `rewritten` is made again, and that of each of `kept` is last
	 * build's. Then the same checking its reuse, comparing only the bytes.
	 */
	static function edit(failures:Array<String>, label:String, change:Map<String, String>->Void,
			candidates:Array<String>,
			rewritten:Array<String>, kept:Array<String>):Void {
		for (check in [false, true])
			try {
				var files = initialSources(), session = newCompiler(files, check), first = session.compile("Main");
				for (name in ["Sum.of", "Twice.of"])
					if (!hasClone(first, name))
						throw '$name is no scalar argument candidate';
				change(files);
				for (path => text in files)
					session.update(path, text);
				session.addSourceRoot("stdlib");
				var before = session.state.queries.revision,
					warm = session.compile("Main"),
					fresh = newCompiler(files, false).compile("Main");
				var warmBytes = warm.artifact.hashLink().hashLinkBytes().flatten(),
					freshBytes = fresh.artifact.hashLink().hashLinkBytes().flatten();
				if (warmBytes.compare(freshBytes) != 0)
					throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
				for (name in ["Sum.of", "Twice.of"])
					if (hasClone(warm, name) != (name == "Sum.of" || candidates.indexOf(name) >= 0))
						throw '$name is ${hasClone(warm, name) ? "still" : "no longer"} a scalar argument candidate';
				if (!check) {
					for (name in rewritten)
						if (!rewrittenSince(session, warm, name, before))
							throw '$name was not rewritten again';
					for (name in kept)
						if (rewrittenSince(session, warm, name, before))
							throw '$name was rewritten again, though nothing it names changed';
				}
			} catch (error:Dynamic) {
				failures.push(label + (check ? ", checked" : "") + ": " + Std.string(error));
			}
	}

	/** Whether `result`'s program has the scalar clone of the function named `name`. */
	static function hasClone(result:CompileResult, name:String):Bool
		return Lambda.exists(result.ir.functions,
			fn -> StringTools.startsWith(fn.name, IrScalarArguments.PREFIX) && StringTools.endsWith(fn.name, name));

	/** Whether the scalar argument rewrite of the function of `warm`'s program named `name` was made after revision `before`. */
	static function rewrittenSince(session:Compiler, warm:CompileResult, name:String, before:Int):Bool {
		var fn = Lambda.find(warm.ir.functions, fn -> fn.name == name || StringTools.endsWith(fn.name, "." + name));
		if (fn == null)
			throw 'the program has no function $name';
		var memos = session.sessionScope.stageMemos.stage("scalar-arguments").functions,
			slot = memos.slotOf(IrSymbol.of(fn.name).functionKey());
		if (slot < 0)
			throw 'the scalar argument rewrite keeps no memo of $name';
		return memos.computedIn(slot) > before;
	}

	/** Inlining is off, so each call stays a call and its function reads the candidacy of what it calls itself. */
	static function newCompiler(files:Map<String, String>, check:Bool):Compiler {
		var session = new Compiler("stdlib");
		session.livePatching = false;
		session.options = new CompileOptions({inlining: false, checkReuse: check});
		session.addSourceRoot("stdlib");
		for (path => text in files)
			session.update(path, text);
		return session;
	}
}
