using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrSymbol;
import runtime.ValueText;

/**
 * The typer's state a compiler session keeps across builds (docs/design/TYPER_STATE.md): each module's declaration keys and
 * names, the names every module sees, and the generic owner specializations. A build that is not taken and a publication the host rejects leave each as the build
 * before them left it, or without a value, which the next build makes again; never the build's own. The build after either gives
 * a fresh build's module. Edits that change which specializations of a generic class there are, and what the class is, give a
 * fresh build's typed program and module, checked by the reuse checks.
 */
typedef Kept = {
	final keys:Map<String, Dynamic>;
	final names:Map<String, Dynamic>;
	final program:Dynamic;
	final specializations:Map<String, Dynamic>;
}

class TyperStateMain {
	static final boxSource =
		"@:generic class Box<T> { public var value:T; public function new(value:T) this.value = value; public function get():T return value; }";

	static final libSource = "class Lib { public static function add(a:Int, b:Int):Int return a + b; } " + boxSource;

	/**
	 * An edit that declares a type, which moves the names every module sees, and an inferred function, and edits a method of the
	 * generic class, whose specialization is typed again.
	 */
	static final widerLibSource =
		"class Lib { public static function add(a:Int, b:Int):Int return a + b; } class Extra { public static function seven() return 7; } "
		+ boxSource.replace("return value;", "return this.value;");

	static final mainSource =
		"import Lib.Box; class Main { static function main():Int return Lib.add(new Box<Int>(40).get(), 2); }";
	static final brokenMainSource =
		"import Lib.Box; class Main { static function main():Int return Lib.add(new Box<Int>(40).get(), \"two\"); }";

	static function main():Void {
		var failures:Array<String> = [];
		candidateRegistry();
		notTaken(failures);
		rejected(failures);
		editedGenericClass(failures);
		carriedRegistration(failures);
		resolvedOwners(failures);
		ownerPolicyOfKeptFields(failures);
		if (failures.length > 0)
			throw failures.join("\n");
		println("typer state: rollback ok");
	}

	/** A failed candidate must not teach the next build that a specialization was already made. */
	static function candidateRegistry():Void {
		var compiler = newCompiler(), state = @:privateAccess compiler.state;
		state.genericSpecializations.request("existing", []);
		var candidate = state.copyForCandidate();
		if (candidate.genericSpecializations.request("existing", []).isNew
			|| !candidate.genericSpecializations.request("candidate", []).isNew
			|| candidate.genericSpecializations.request("candidate", []).isNew)
			throw "Candidate lost inherited or newly allocated specialization names";
		state.undoUntaken();
		if (!state.copyForCandidate().genericSpecializations.request("candidate", []).isNew)
			throw "Candidate specialization escaped rollback";
	}

	/** A build that fails is not taken: the next build starts from the state the last taken one left. */
	static function notTaken(failures:Array<String>):Void {
		try {
			var compiler = newCompiler();
			compiler.compile("Main");
			var before = kept(compiler);
			compiler.update("Lib.hx", widerLibSource);
			compiler.update("Main.hx", brokenMainSource);
			var failed = try {
				compiler.compile("Main");
				false;
			} catch (_:CompileError) true;
			if (!failed)
				throw "the broken edit built";
			// What the next build does first (`SessionState.copyForCandidate`).
			var state = @:privateAccess compiler.state;
			state.queries.rollBack(state.committed);
			compareKept(before, kept(compiler));
			compiler.update("Lib.hx", libSource);
			compiler.update("Main.hx", mainSource);
			sameAsFresh(compiler.compile("Main"), [libSource, mainSource]);
		} catch (error:Dynamic) {
			failures.push('a build not taken: ${ValueText.of(error)}');
		}
	}

	/** A publication the host rejects returns the session to the state it published before. */
	static function rejected(failures:Array<String>):Void {
		try {
			var compiler = newCompiler();
			compiler.enablePublicationTracking();
			compiler.acknowledgePublication(compiler.compile("Main").revision);
			var before = kept(compiler);
			for (name => value in before.specializations)
				if (value == null)
					throw 'the session keeps no owner specialization $name';
			compiler.update("Lib.hx", widerLibSource);
			var published = compiler.compile("Main"), after = kept(compiler);
			if (after.program == before.program)
				throw "the edit that declares a type kept the names every module sees";
			// The edited class's own: the standard library's (a map's `HashMap`) are kept, as the edit does not reach them.
			for (name => value in after.specializations)
				if (name.contains("$owner:Box[") && value == before.specializations.get(name))
					throw 'the edit to the generic class kept its specialization $name';
			compiler.rejectPublication(published.revision);
			compareKept(before, kept(compiler));
			compiler.update("Lib.hx", libSource);
			sameAsFresh(compiler.compile("Main"), [libSource, mainSource]);
		} catch (error:Dynamic) {
			failures.push('a rejected publication: ${ValueText.of(error)}');
		}
	}

	/**
	 * A `@:generic` class whose field is another `@:generic` class, made through a constrained generic function: each specialization
	 * of `Holder` has a specialization of `Kind` and of `Registry.register`, and `Holder`'s own body reads its fields.
	 */
	static final kindSource = "class KindBase { public function new() {} } "
		+ "@:generic class Kind<V> extends KindBase { public var last:Null<V> = null; public function new() super(); } "
		+ "class Registry { public static function register<K:KindBase>(kind:K):K return kind; }";

	static final holderSource = "import Kind; @:generic class Holder<V> { public final kind:Kind<V>; "
		+ "public function new() kind = Registry.register(new Kind<V>()); public function get():Null<V> return kind.last; }";

	static final holderBaseSource = "class Counted { public var count:Int = 0; public function new() {} }";

	/** `first` has a dispatch entry (`DefaultArguments`), made with its body, which names `Holder<String>` as the body does. */
	static final usesSource = "import Kind; class Uses { public static function all():Int "
		+ "return (new Holder<Int>().get() == null ? 1 : 0) + first(new Holder<String>()); "
		+ "public static function first(holder:Holder<String>, n:Int = 1):Int return holder.get() == null ? n : 0; }";

	static final firstSource =
		"public static function first(holder:Holder<String>, n:Int = 1):Int return holder.get() == null ? n : 0;";

	static final holderMainSource = "class Main { static function main():Int return Uses.all(); }";

	static final holderInt = "$generic:$owner:Holder[layout]<Int>";

	/**
	 * Edits a warm session builds with `--check-reuse`, each giving a fresh build's module: a specialization goes, with the
	 * specializations only it made, from a signature and then from the program, and comes back; the generic class gets a base
	 * class, then a field. One that leaves the class as it was keeps `Holder<Int>`; one that changes the class types it again.
	 */
	static function editedGenericClass(failures:Array<String>):Void {
		var withBase = holderSource.replace("class Holder<V> {",
			"class Holder<V> extends Counted {").replace("kind = Registry.register(new Kind<V>());",
			"{ super(); kind = Registry.register(new Kind<V>()); }");
		var steps:Array<{label:String, path:String, text:String, keeps:Bool}> = [
			{
				label: "a function's signature that no longer names a specialization",
				path: "Uses.hx",
				text: (usesSource.replace("first(new Holder<String>())", "first(2)")).replace(firstSource,
					"public static function first(m:Int, n:Int = 1):Int return m + n;"),
				keeps: true
			},
			{
				label: "a specialization of the generic class removed",
				path: "Uses.hx",
				text: (usesSource.replace(" + first(new Holder<String>())", "")).replace(" " + firstSource, ""),
				keeps: true
			},
			{label: "the specialization back", path: "Uses.hx", text: usesSource, keeps: true},
			{label: "a base class given to the generic class", path: "Holder.hx", text: withBase, keeps: false},
			{
				label: "a field added to the generic class",
				path: "Holder.hx",
				text: withBase.replace("public final kind:Kind<V>;",
					"public final kind:Kind<V>; public var spare:Int = 2;"),
				keeps: false
			}
		];
		var files = [
			"Kind.hx" => kindSource,
			"Holder.hx" => holderSource,
			"Counted.hx" => holderBaseSource,
			"Uses.hx" => usesSource,
			"Main.hx" => holderMainSource
		];
		var compiler = compilerOf(files);
		compiler.options = new CompileOptions({checkReuse: true});
		try
			compiler.compile("Main")
		catch (error:Dynamic) {
			failures.push('a generic class, first build: ${ValueText.of(error)}');
			return;
		}
		for (step in steps)
			try {
				var state = @:privateAccess compiler.state,
					before = compiler.sessionScope.ownerSpecializations.kept(IrSymbol.of(holderInt).id);
				files.set(step.path, step.text);
				compiler.update(step.path, step.text);
				compiler.addSourceRoot("stdlib");
				var warm = compiler.compile("Main"),
					kept = compiler.sessionScope.ownerSpecializations.kept(IrSymbol.of(holderInt).id);
				if (before == null || kept == null)
					throw 'the session keeps no specialization $holderInt';
				if (step.keeps != (kept == before))
					throw step.keeps ? 'the build typed $holderInt again' : 'the build kept $holderInt';
				var freshBytes = compilerOf(files).compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
					warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes();
				if (warmBytes.compare(freshBytes) != 0)
					throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
			} catch (error:Dynamic) {
				failures.push('a generic class, after ${step.label}: ${ValueText.of(error)}');
			}
	}

	/** `Holder` with a method whose signature names a specialization, so registering `Holder<Int>` registers uses of it. */
	static final pairedHolderSource = holderSource.replace("public function get():Null<V> return kind.last; }",
		"public function get():Null<V> return kind.last; public function both(other:Kind<V>):Array<Kind<V>> return [kind, other]; }");

	static final bumpedUsesSource = "import Kind; class Uses { public static function all():Int "
		+ "return (new Holder<Int>().get() == null ? 1 : 0) + new Holder<Int>().both(new Kind<Int>()).length + bump(1); public static function bump(n:Int):Int return n + 1; }";

	/**
	 * Edits a warm session builds, in which a kept specialization is registered as the build that typed it registered it
	 * (`TypedProgramAssembler.registerSpecialization`): a body beside `Holder<Int>` keeps it and its registration, an edit of the
	 * generic class or of a class it holds types it again and registers it afresh. Each build gives a fresh build's module; with
	 * `--check-reuse`, each kept registration is also the one registering the specialization again gives.
	 */
	static function carriedRegistration(failures:Array<String>):Void {
		carriedRegistrationIn(failures, false);
		carriedRegistrationIn(failures, true);
	}

	static function carriedRegistrationIn(failures:Array<String>, checkReuse:Bool):Void {
		var mode = checkReuse ? "with --check-reuse" : "without --check-reuse";
		var bumped = bumpedUsesSource.replace("n + 1", "n + 2");
		var steps:Array<{label:String, path:String, text:String, carried:Bool}> = [
			{label: "a body beside the specialization", path: "Uses.hx", text: bumped, carried: true},
			{label: "that body back", path: "Uses.hx", text: bumpedUsesSource, carried: true},
			{
				label: "a method body of the generic class",
				path: "Holder.hx",
				text: pairedHolderSource.replace("return [kind, other];", "return [other, kind, other];"),
				carried: false
			},
			{label: "a body after the generic class changed", path: "Uses.hx", text: bumped, carried: true},
			{
				label: "a field added to a class the specialization holds",
				path: "Kind.hx",
				text: kindSource.replace("public var last:Null<V> = null;",
					"public var last:Null<V> = null; public var spare:Int = 2;"),
				carried: false
			},
			{label: "a body after the held class changed", path: "Uses.hx", text: bumpedUsesSource, carried: true}
		];
		var files = [
			"Kind.hx" => kindSource,
			"Holder.hx" => pairedHolderSource,
			"Uses.hx" => bumpedUsesSource,
			"Main.hx" => holderMainSource
		];
		var compiler = compilerOf(files);
		if (checkReuse)
			compiler.options = new CompileOptions({checkReuse: true});
		try
			compiler.compile("Main")
		catch (error:Dynamic) {
			failures.push('a carried registration $mode, first build: ${ValueText.of(error)}');
			return;
		}
		for (step in steps)
			try {
				var before = compiler.sessionScope.ownerSpecializations.kept(IrSymbol.of(holderInt).id);
				if (before == null || before.registration == null)
					throw 'the session keeps no registration of $holderInt';
				files.set(step.path, step.text);
				compiler.update(step.path, step.text);
				var warm = compiler.compile("Main"),
					after = compiler.sessionScope.ownerSpecializations.kept(IrSymbol.of(holderInt).id);
				if (after == null || after.registration == null)
					throw 'the build left no registration of $holderInt';
				if (step.carried && (after != before || after.registration != before.registration))
					throw 'the build registered $holderInt afresh';
				if (!step.carried && (after == before || after.registration == before.registration))
					throw 'the build kept the registration of $holderInt';
				var freshBytes = compilerOf(files).compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
					warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes();
				if (warmBytes.compare(freshBytes) != 0)
					throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
			} catch (error:Dynamic) {
				failures.push('a carried registration $mode, after ${step.label}: ${ValueText.of(error)}');
			}
	}

	static final cellSource = "class Cell<V> { public var items:Array<V> = []; public function new() {} "
		+ "public function first():Null<V> return items.length > 0 ? items[0] : null; }";

	/** `Cell` whose method holds its parameter in a generic enum: a `Cell<String>` is then a specialization of its own. */
	static final enumCellSource = cellSource.replace("return items.length > 0 ? items[0] : null;",
		"{ var found:Opt<V> = items.length > 0 ? Some(items[0]) : None; return switch found { case Some(v): v; case None: null; }; }");

	static final ownersMainSource = "class Main { static function main():Int return pick(Empty); "
		+ "static function pick(slot:Slot):Int return switch slot { case Empty: bump(0); default: 1; }; "
		+ "static function bump(n:Int):Int return n + 1; }";

	/**
	 * Edits a warm session builds, in which a kept declaration asks again for the owners its types resolved to while nothing owners
	 * are decided from changed (`ProgramTypeUses.register`): a body edit keeps what `Source`'s `Cell<String>` resolved to; a
	 * signature changed elsewhere, or an edit of `Cell`'s method that makes `Cell<String>` a specialization of its own or not,
	 * resolves them afresh. Each build gives a fresh build's module; with `--check-reuse`
	 * the owners are resolved again each build, and must be those kept.
	 */
	static function resolvedOwners(failures:Array<String>):Void {
		resolvedOwnersIn(failures, false);
		resolvedOwnersIn(failures, true);
	}

	static function resolvedOwnersIn(failures:Array<String>, checkReuse:Bool):Void {
		var mode = checkReuse ? "with --check-reuse" : "without --check-reuse";
		function main(step:Int, widened:Bool):String {
			var text = ownersMainSource.replace("n + 1", 'n + $step');
			return widened ? text.replace("bump(n:Int)", "bump(n:Int, m:Int = 0)") : text;
		}
		// `keeps`: whether `Source`'s uses are kept, where the step decides it; a declaration change types every declaration again.
		var steps:Array<{label:String, path:String, text:String, keeps:Null<Bool>, carried:Bool}> = [
			{
				label: "a body beside the kept declaration",
				path: "Main.hx",
				text: main(2, false),
				keeps: true,
				carried: true
			},
			{label: "a signature changed beside it", path: "Main.hx", text: main(2, true), keeps: null, carried: true},
			{label: "a body after that", path: "Main.hx", text: main(3, true), keeps: true, carried: true},
			{
				label: "a generic enum held in the generic class's method",
				path: "Cell.hx",
				text: enumCellSource,
				keeps: null,
				carried: false
			},
			{
				label: "a body after the generic class changed",
				path: "Main.hx",
				text: main(4, true),
				keeps: true,
				carried: true
			},
			{label: "the generic class's method back", path: "Cell.hx", text: cellSource, keeps: null, carried: false}
		];
		var files = [
			"Opt.hx" => "enum Opt<T> { Some(value:T); None; }",
			"Cell.hx" => cellSource,
			"Slot.hx"
				=> "enum Slot { Filled(cell:Int); Empty; } interface Source { function cell():Null<Cell<String>>; }",
			"Main.hx" => ownersMainSource
		];
		var compiler = compilerOf(files);
		if (checkReuse)
			compiler.options = new CompileOptions({checkReuse: true});
		try
			compiler.compile("Main")
		catch (error:Dynamic) {
			failures.push('resolved owners $mode, first build: ${ValueText.of(error)}');
			return;
		}
		for (step in steps)
			try {
				var sourceKey = SymbolTable.intern("Source").toInt(),
					uses = compiler.sessionScope.typeUses.kept(sourceKey),
					before = uses == null ? null : @:privateAccess uses.resolved;
				if (before == null)
					throw "Source keeps no resolved owners";
				files.set(step.path, step.text);
				compiler.update(step.path, step.text);
				var warm = compiler.compile("Main"),
					keptUses = compiler.sessionScope.typeUses.kept(sourceKey),
					after = keptUses == null ? null : @:privateAccess keptUses.resolved;
				if (step.keeps != null && step.keeps != (keptUses == uses))
					throw step.keeps ? "the build did not keep Source's uses" : "the build kept Source's uses";
				if (after == null)
					throw "the build left Source no resolved owners";
				if (step.carried && !checkReuse && after != before)
					throw "the build resolved Source's owners afresh";
				if (!step.carried && after == before)
					throw "the build kept the owners Source resolved to";
				var freshBytes = compilerOf(files).compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
					warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes();
				if (warmBytes.compare(freshBytes) != 0)
					throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
			} catch (error:Dynamic) {
				failures.push('resolved owners $mode, after ${step.label}: ${ValueText.of(error)}');
			}
	}

	/**
	 * A class kept whole by edits of `Cell<V>`'s method body: `Field`'s variable of `Cell<String>` and the constructor that
	 * initializes it name `Cell<String>`'s owner, which the edit moves between the erased `Cell` and a specialization of its own
	 * (and back). The kept `Field.new` lowers the variable to the owner the edit gives, as a fresh build does, and the owner it no
	 * longer has is not named again by the code that named it; with and without `--check-reuse`, each build verifying its IR.
	 */
	static function ownerPolicyOfKeptFields(failures:Array<String>):Void {
		for (checkReuse in [false, true]) {
			var mode = checkReuse ? "with --check-reuse" : "without --check-reuse";
			var files = [
				"Opt.hx" => "enum Opt<T> { Some(value:T); None; }",
				"Cell.hx" => cellSource,
				"Field.hx" => "class Field { public var cell:Null<Cell<String>> = null; public function new() {} }",
				"Main.hx"
					=> "class Main { static function main():Int { var field = new Field(); field.cell = new Cell(); "
					+ "field.cell.items.push(\"a\"); return field.cell.first() == null ? 1 : 0; } }"
			];
			function compilerWith(files:Map<String, String>):Compiler {
				var compiler = compilerOf(files);
				compiler.options = new CompileOptions({checkReuse: checkReuse, verifyIr: true});
				return compiler;
			}
			var compiler = compilerWith(files);
			try
				compiler.compile("Main")
			catch (error:Dynamic) {
				failures.push('owner policy of kept fields $mode, first build: ${ValueText.of(error)}');
				continue;
			}
			for (step in [
				{label: "Cell<String> made a specialization of its own", text: enumCellSource},
				{label: "Cell<String> erased again", text: cellSource},
				{label: "Cell<String> a specialization again", text: enumCellSource}
			])
				try {
					files.set("Cell.hx", step.text);
					compiler.update("Cell.hx", step.text);
					var warm = compiler.compile("Main");
					var freshBytes = compilerWith(files).compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
						warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes();
					if (warmBytes.compare(freshBytes) != 0)
						throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
				} catch (error:Dynamic) {
					failures.push('owner policy of kept fields $mode, after ${step.label}: ${ValueText.of(error)}');
				}
		}
	}

	static function compilerOf(files:Map<String, String>):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.addSourceRoot("stdlib");
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}

	/** What the session's database keeps of the typer's state, by module, and the owner specializations by name. */
	static function kept(compiler:Compiler):Kept {
		var state = @:privateAccess compiler.state,
			keys:Map<String, Dynamic> = [],
			names:Map<String, Dynamic> = [],
			specializations:Map<String, Dynamic> = [];
		for (module in ["Lib", "Main"]) {
			var id = state.inputs.moduleId(module);
			keys.set(module, state.declarationKeys.kept(id));
			names.set(module, state.moduleNames.kept(id));
		}
		var program = state.lastTypedProgram;
		if (program != null)
			for (classDecl in program.classes)
				if (classDecl.specializationOrigin != null)
					specializations.set(classDecl.name,
						compiler.sessionScope.ownerSpecializations.kept(IrSymbol.of(classDecl.name).id));
		if (!specializations.keys().hasNext())
			throw "the program has no owner specialization";
		return {
			keys: keys,
			names: names,
			program: state.programNames.kept(0),
			specializations: specializations
		};
	}

	/** Each value kept after the rollback is the one kept before, or none. */
	static function compareKept(before:Kept, after:Kept):Void {
		for (module => value in after.keys)
			if (value != null && value != before.keys.get(module))
				throw 'the declaration keys of $module are the undone build\'s';
		for (module => value in after.names)
			if (value != null && value != before.names.get(module))
				throw 'the names of $module are the undone build\'s';
		if (after.program != null && after.program != before.program)
			throw "the names every module sees are the undone build's";
		for (name => value in after.specializations)
			if (value != null && value != before.specializations.get(name))
				throw 'the owner specialization $name is the undone build\'s';
	}

	static function sameAsFresh(warm:compiler.Compiler.CompileResult, sources:Array<String>):Void {
		var fresh = newCompiler();
		fresh.update("Lib.hx", sources[0]);
		fresh.update("Main.hx", sources[1]);
		var freshBytes = fresh.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
			warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes();
		if (warmBytes.compare(freshBytes) != 0)
			throw 'the build after the rollback differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
	}

	static function newCompiler():Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.addSourceRoot("stdlib");
		compiler.update("Lib.hx", libSource);
		compiler.update("Main.hx", mainSource);
		return compiler;
	}
}
