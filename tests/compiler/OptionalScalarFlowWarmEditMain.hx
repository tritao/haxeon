using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.Compiler.CompileResult;
import compiler.ir.model.IrSymbol;
import compiler.ir.passes.nullability.IrOptionalScalarFlow;

/**
 * The optional scalar flow chooses its candidates over the program (`IrOptionalScalarFlow.CHOICE`), and the rewrite of each
 * function reads whether there is any candidate (`ANY`) and then, for each function it calls, whether that one is a candidate
 * and the signature its scalar form has (`CANDIDATE`). So a warm build after an edit that changes no candidate rewrites again
 * only the edited function, and one after an edit that makes a function no candidate rewrites again its callers but not those
 * of another candidate. Each warm module is a fresh build's, as it is and checking its reuse.
 */
class OptionalScalarFlowWarmEditMain {
	static final valueSource = "@:value class V { public var x:Int; public function new(x:Int) this.x = x; }";
	static final spareSource = "@:value class Spare { public var a:Int; public function new(a:Int) this.a = a; }";
	static final readSource = "class Read { public static function of(v:Null<V>):Int return v == null ? 0 : v.x; }";
	static final otherSource =
		"class Other { public static function of(v:Null<V>):Int return v == null ? 1 : v.x * 2; }";
	static final useReadSource =
		"class UseRead { public static function run(n:Int):Int { var v:Null<V> = n > 0 ? new V(n) : null; return Read.of(v); } }";
	static final useOtherSource =
		"class UseOther { public static function run(n:Int):Int { var v:Null<V> = n > 1 ? new V(n) : null; return Other.of(v); } }";
	static final plainSource =
		"class Plain { public static function next(n:Int):Int { var s:Null<Spare> = n > 2 ? new Spare(n) : null; "
		+ "return s == null ? n : s.a + 1; } }";
	static final mainSource =
		"class Main { static function main():Int return UseRead.run(1) + UseOther.run(2) + Plain.next(3); }";

	static function initialSources():Map<String, String>
		return [
			"V.hx" => valueSource,
			"Spare.hx" => spareSource,
			"Read.hx" => readSource,
			"Other.hx" => otherSource,
			"UseRead.hx" => useReadSource,
			"UseOther.hx" => useOtherSource,
			"Plain.hx" => plainSource,
			"Main.hx" => mainSource
		];

	static function main():Void {
		var failures:Array<String> = [];
		edit(failures, "a body edit that changes no candidate", files -> files.set("Plain.hx",
			StringTools.replace(plainSource, "s.a + 1", "s.a + 2")), ["Other.of"], ["Plain.next"], [
				"UseRead.run",
				"UseOther.run"
			]);
		edit(failures, "an edit of a value object no candidate names", files -> files.set("Spare.hx",
			"@:value class Spare { public var a:Int; public var b:Int; public function new(a:Int) { this.a = a; b = 0; } }"),
			["Other.of"], ["Plain.next"], ["UseRead.run", "UseOther.run"]);
		edit(failures, "an edit of one candidate's body that keeps it one", files -> files.set("Other.hx",
			StringTools.replace(otherSource, "v.x * 2", "v.x * 3")), ["Other.of"], [], [
				"UseRead.run",
				"UseOther.run",
				"Plain.next"
			]);
		// A present value thrown leaves as a reference, which its slots cannot stand for, so the function is no candidate.
		edit(failures, "an edit that makes one function no candidate", files -> files.set("Other.hx",
			"class Other { public static function of(v:Null<V>):Int { if (v != null && v.x < 0) throw v; "
			+ "return v == null ? 1 : v.x * 2; } }"), [], ["UseOther.run"], [
				"UseRead.run",
				"Plain.next"
			]);
		if (failures.length > 0)
			throw failures.join("\n");
		Sys.println("PASS: a warm build rewrites again only the callers of an optional scalar candidate that changed");
	}

	/**
	 * Builds the sources, applies `change` and builds again in the same session: `Read.of` stays a candidate, and so does each of
	 * `candidates`; the optional scalar rewrite of each function of `rewritten` is made again, and that of each of `kept` is last
	 * build's. Then the same checking its reuse, comparing only the bytes.
	 */
	static function edit(failures:Array<String>, label:String, change:Map<String, String>->Void,
			candidates:Array<String>, rewritten:Array<String>, kept:Array<String>):Void {
		for (check in [false, true])
			try {
				var files = initialSources(), session = newCompiler(files, check), first = session.compile("Main");
				for (name in ["Read.of", "Other.of"])
					if (!hasScalarForm(first, name))
						throw '$name is no optional scalar candidate';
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
				for (name in ["Read.of", "Other.of"])
					if (hasScalarForm(warm, name) != (name == "Read.of" || candidates.indexOf(name) >= 0))
						throw '$name is ${hasScalarForm(warm, name) ? "still" : "no longer"} an optional scalar candidate';
				if (!check) {
					for (name in rewritten)
						if (!rewrittenSince(session, warm, name, before))
							throw '$name was not rewritten again';
					for (name in kept)
						if (rewrittenSince(session, warm, name, before))
							throw '$name was rewritten again, though no candidate it calls changed';
				}
			} catch (error:Dynamic) {
				failures.push(label + (check ? ", checked" : "") + ": " + Std.string(error));
			}
	}

	/** Whether `result`'s program has the scalar form of the function named `name`. */
	static function hasScalarForm(result:CompileResult, name:String):Bool
		return Lambda.exists(result.ir.functions,
			fn -> StringTools.startsWith(fn.name, IrOptionalScalarFlow.PREFIX) && StringTools.endsWith(fn.name, name));

	/** Whether the optional scalar rewrite of the function of `warm`'s program named `name` was made after revision `before`. */
	static function rewrittenSince(session:Compiler, warm:CompileResult, name:String, before:Int):Bool {
		var fn = Lambda.find(warm.ir.functions, fn -> fn.name == name || StringTools.endsWith(fn.name, "." + name));
		if (fn == null)
			throw 'the program has no function $name';
		var memos = session.sessionScope.stageMemos.stage("optional-scalar-flow").functions,
			slot = memos.slotOf(IrSymbol.of(fn.name).functionKey());
		if (slot < 0)
			throw 'the optional scalar rewrite keeps no memo of $name';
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
