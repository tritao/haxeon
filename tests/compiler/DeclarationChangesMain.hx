import compiler.Compiler;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.query.QueryDatabase;
import compiler.query.QueryStore.StoredQueries;
import compiler.semantic.DeclarationFacts;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.DeclarationFacts.UnitReads;
import compiler.semantic.DeclarationPrints.ModulePrints;
import compiler.semantic.DeclarationReads;

using compiler.compilation.BackendArtifact.BackendArtifacts;

/**
 * Which edits change a declaration, as the facts record it (`DeclarationFacts.declarationsChangedAt`): a build reuses the last
 * semantic program only while none did. A body or a comment changes none, also when it moves the initializers below it; a
 * signature, a typedef, an enum's cases, an initializer, an abstract's representation or conversions, and a wire field's id each
 * change one.
 */
@:access(compiler.Compiler)
class DeclarationChangesMain {
	static function main():Void {
		oneShotReads();
		workerMemberReads();
		sharedReadsAcrossRollback();
		refreshedReadsAfterRestart();
		projectedUnitReads();
		validationRollback();
		canonicalRollbackConsistency();
		lazyRestartCanonicalOnDemand();
		lazyRestartTypeDescriptors();
		enumShapeChanges();
		keptChecks();
		provisionalNamesAreNoReads();
		bodyOnDemandKeepsItsReads();
		expectChange("a body edit", "function value():Int return 1; function main():Int return value();",
			"function value():Int return 2; function main():Int return value();", false);
		expectChange("a body edit of a function whose result is inferred",
			"function value() return 1; function main():Int return value();",
			"function value() return 2; function main():Int return value();", true);
		var noResult = "function work() { var x = 1; } function main():Int { work(); return 0; }";
		var withResult = "function work() { return 1; } function main():Int { work(); return 0; }";
		expectChange("an inferred Void body", noResult, noResult.replace("1;", "2;"), false);
		expectChange("adding a value return", noResult, withResult, true);
		expectChange("removing the last value return", withResult, noResult, true);
		expectChange("an inferred parameter in a Void body",
			"function use(x) { var a:Int = x; } function main():Int { use(1); return 0; }",
			"function use(x) { var b:Int = x; } function main():Int { use(1); return 0; }", true);
		expectChange("a signature edit", "function value():Int return 1; function main():Int return 0;",
			"function value():Float return 1.0; function main():Int return 0;", true);
		expectChange("a typedef edit", "typedef Count = Int; function main():Int { var count:Count = 1; return 0; }",
			"typedef Count = Float; function main():Int { var count:Count = 1; return 0; }", true);
		var color = "enum Color { Red; Green(shade:Int); } function main():Int { var color = Red; return 0; }";
		expectChange("an enum case edit",
			"enum Color { Red; Green; } function main():Int { var color = Red; return 0; }",
			color, true);
		expectChange("a comment after an enum", color, color + " // a comment", false);
		var meters = "abstract Meters(Float) {} function main():Int return 0;";
		expectChange("an abstract's representation", "abstract Meters(Int) {} function main():Int return 0;", meters,
			true);
		expectChange("an abstract's conversion", "abstract Meters(Float) from Int {} function main():Int return 0;",
			meters,
			true);
		expectChange("a new line after an abstract", meters, meters + "\n", false);
		expectChange("a wire field's id",
			"@:wire class Wire { @:id(1) public var value:Int = 0; public function new() {} } function main():Int return new Wire().value;",
			"@:wire class Wire { @:id(2) public var value:Int = 0; public function new() {} } function main():Int return new Wire().value;",
			true);
		var holder = "class Holder { public static inline final LIMIT = 4;\n public static var made = [1];\n"
			+ " public var next = LIMIT + 1;\n public function new() {} }\n"
			+ "function main():Int return new Holder().next + Holder.made.length;";
		expectChange("lines inserted above initializers", holder, "// a comment\n\n" + holder, false);
		expectChange("an edited initializer", holder, holder.replace("LIMIT + 1", "LIMIT + 2"), true);
		expectChange("an edited initializer below inserted lines", holder,
			"// a comment\n" + holder.replace("= 4", "= 5"), true);
		println("PASS: declaration changes");
	}

	/** A check follows generated units without recording declaration lookups or indexing their readers. */
	static function oneShotReads():Void {
		var database = new QueryDatabase(), facts = new DeclarationFacts(database);
		facts.beginBuild(false, false);
		var reads = new DeclarationReads(facts, true);
		reads.begin("caller", false);
		reads.read(Signature, "callee");
		if (database.recording || facts.existing(Signature, "callee") >= 0)
			throw new InternalError("one-shot lookup opened a frame");
		reads.beginShared();
		reads.askHelper("helper");
		reads.begin("empty", false);
		reads.end();
		var shared = reads.endShared();
		reads.replay(shared, 0, shared.length);
		reads.replay(shared, 0, shared.length);
		reads.end();
		var edges = reads.units.get("caller"), empty = reads.units.get("empty");
		if (database.recording || edges == null || edges.length != 1 || facts.name(edges[0]) != "helper"
			|| empty == null || empty.length != 0)
			throw new InternalError("one-shot shared body lost or leaked a unit edge");
		var caller = facts.id(Unit, "caller");
		facts.recordUnit(caller, new UnitReads(facts.revision, edges, "Main"));
		if (facts.unitRecord(caller) == null || facts.unitCandidates("Main").length != 0)
			throw new InternalError("one-shot pruning needs forward edges only");
	}

	/** Split and full-name reads must agree, even when a restart loaded only the full names. */
	static function workerMemberReads():Void {
		var owner = SymbolTable.intern("pkg.Lib");
		function check(facts:DeclarationFacts):Void {
			var raw = facts.existing(Signature, "pkg.Lib.run"), indexed = facts.existing(Body, "pkg.Lib.run");
			if (raw < 0 || indexed < 0)
				throw new InternalError("Missing member facts");
			var count = facts.factCount(), worker = new DeclarationReads(facts, false).workerClone();
			worker.beginShared();
			worker.readMember(Signature, "pkg.Lib", "run");
			worker.readMemberBySymbol(Signature, owner, "run");
			worker.readMemberBySymbol(Body, owner, "run");
			worker.readMember(ClassField, "pkg.Lib", "missing");
			worker.readMemberBySymbol(ClassField, owner, "missing");
			worker.read(ClassField, "pkg.Lib.missing");
			worker.readMember(ClassField, "pkg.Other", "missing");
			var reads = worker.endShared();
			var localNames = worker.workerLocalNames;
			if (reads.join(",") != [raw, indexed, count, count + 1].join(",") || facts.factCount() != count
				|| localNames == null || localNames.join(",") != "pkg.Lib.missing,pkg.Other.missing")
				throw new InternalError("Worker member reads changed fact identity or modified the parent");
		}
		var database = new QueryDatabase(), facts = new DeclarationFacts(database);
		var revision = facts.beginBuild(false), raw = facts.id(Signature, "pkg.Lib.run");
		var indexed = facts.memberIdBySymbol(Body, owner, "run");
		facts.recordUnit(facts.id(Unit, "App.main"), new UnitReads(revision, [raw, indexed], "App"));
		database.commit();
		check(facts);
		var next = new QueryDatabase(), restored = new DeclarationFacts(next);
		if (!next.load("members", [database.save("members", true).bytes()]))
			throw new InternalError("Failed to restore member facts");
		check(restored);
	}

	static function printsOf(keys:Array<Int>, tags:Array<Int>, lanes:Array<Int>):ModulePrints
		return new ModulePrints(compiler.core.IntColumn.of(keys), compiler.core.IntColumn.of(tags),
			compiler.core.IntColumn.of(lanes));

	/** An abandoned source build must return the external fingerprint to its comparison-only role. */
	static function validationRollback():Void {
		var database = new QueryDatabase(), facts = new DeclarationFacts(database);
		var purity = database.register(new compiler.semantic.StoredPurity(database, facts));
		facts.beginBuild(false);
		var external = facts.id(Body, "App.run"), owned = facts.id(Body, "Lib.run");
		facts.prints.set("App", printsOf([external * 4 + 3, owned * 4], [2048, 512], [1, 2, 3, 4, 5, 6, 7, 8]));
		facts.prints.set("Lib", printsOf([owned * 4], [512], [5, 6, 7, 8]));
		database.commit();
		var bytes = database.snapshot("validation", [
			facts.snapshotModules(name -> name == "Lib", [], purity),
			facts.prints.snapshotModules(name -> name == "Lib"),
			facts.prints.snapshotValidation(name -> name != "Lib")
		]).bytes();
		var next = new QueryDatabase(), restored = new DeclarationFacts(next);
		if (!next.load("validation", [bytes]))
			throw new InternalError("failed to restore validation prints");
		var prints = restored.prints;
		if (prints.of("Lib") == null || restored.existing(Body, "App.run") != -1)
			throw new InternalError("reading owned prints must not intern external validation keys");
		var comparison = prints.validationOf("App");
		if (comparison == null || !comparison.same(printsOf([
			restored.existing(Body, "Lib.run") * 4,
			restored.existing(Body, "App.run") * 4 + 3
		],
			[512, 2048], [5, 6, 7, 8, 1, 2, 3, 4])))
			throw new InternalError("named validation must remap and sort keys with their tags and digest lanes");
		restored.beginBuild(false);
		prints.set("App", ModulePrints.EMPTY);
		if (prints.of("App") == null || prints.validationOf("App") != null)
			throw new InternalError("source did not replace validation prints");
		next.rollBack(0);
		if (prints.of("App") != null || prints.validationOf("App") == null)
			throw new InternalError("rollback did not restore validation prints");
	}

	/** A package may depend on a cycle of helpers owned by another module. */
	static function projectedUnitReads():Void {
		var database = new QueryDatabase(), facts = new DeclarationFacts(database);
		var purity = database.register(new compiler.semantic.StoredPurity(database, facts));
		var at = facts.beginBuild(false),
			root = facts.id(Unit, "Lib.run"),
			first = facts.id(Unit, "Shared.first"),
			second = facts.id(Unit, "Shared.second"),
			unused = facts.id(Unit, "Shared.unused"),
			body = facts.id(Body, "Shared.second"),
			unrelated = facts.id(Body, "Shared.unused");
		facts.changed(body);
		facts.changed(unrelated);
		// Implicit constructors can have dependency edges without a print or a current reader.
		facts.setDependencies(facts.id(Signature, "Lib.new"), [facts.id(Members, "Lib")]);
		facts.recordUnit(root, new UnitReads(at, [first], "Lib"));
		facts.recordUnit(first, new UnitReads(at, [second], "Shared"));
		facts.recordUnit(second, new UnitReads(at, [first, body], "Shared"));
		facts.recordUnit(unused, new UnitReads(at, [], "Shared"));
		database.commit();
		var bytes = database.snapshot("selected", [facts.snapshotModules(name -> name == "Lib", [], purity)]).bytes();
		var next = new QueryDatabase(), restored = new DeclarationFacts(next);
		if (!next.load("selected", [bytes]))
			throw new InternalError("failed to restore selected unit reads");
		var signature = restored.existing(Signature, "Lib.new"),
			through = signature < 0 ? null : restored.dependenciesOf(signature);
		if (through == null || through.length != 1 || through[0] != restored.existing(Members, "Lib"))
			throw new InternalError("unit snapshot lost a derived signature dependency");
		if (restored.changedRevision(restored.existing(Body, "Shared.second")) != at
			|| restored.existing(Body, "Shared.unused") != -1)
			throw new InternalError("unit snapshot must keep change stamps only for reachable leaves");
		for (name in ["Lib.run", "Shared.first", "Shared.second"])
			if (restored.unitRecord(restored.existing(Unit, name)) == null)
				throw new InternalError('missing reachable unit record $name');
		if (restored.existing(Unit, "Shared.unused") != -1 || facts.unitRecord(unused) == null)
			throw new InternalError("projection must exclude unrelated records and preserve the live database");
	}

	/** Rechecking a producer can leave its read set unchanged while advancing the revision it validated. */
	static function refreshedReadsAfterRestart():Void {
		var database = new QueryDatabase(), facts = new DeclarationFacts(database);
		var revision = facts.beginBuild(false), body = facts.id(Body, "Lib.run"), unit = facts.id(Unit, "Lib.run");
		facts.recordUnit(unit, new UnitReads(revision, [body], "Lib"));
		database.commit();
		var base = database.save("unit revisions", true).bytes();
		revision = facts.beginBuild(false);
		facts.changed(body);
		facts.recordUnit(unit, new UnitReads(revision, [body], "Lib"));
		database.commit();
		var delta = database.save("unit revisions", false).bytes();
		var next = new QueryDatabase(), restored = new DeclarationFacts(next);
		if (!next.load("unit revisions", [base, delta]))
			throw new InternalError("failed to restore the refreshed unit");
		var record = restored.unitRecord(restored.id(Unit, "Lib.run"));
		if (record == null || record.revision != revision || restored.firstChanged(record) >= 0)
			throw new InternalError("the restored unit forgot the revision it checked");
		restored.beginBuild(false);
		restored.changed(restored.id(Body, "Lib.run"));
		if (restored.firstChanged(record) < 0)
			throw new InternalError("the restored unit missed a later edit");
	}

	/** A method edit moves the whole enum table. Only constructor edits also move the payload dependency. */
	static function enumShapeChanges():Void {
		var compiler = new Compiler("stdlib"), facts = compiler.state.declarationFacts;
		function build(payload:String, result:Int):Void {
			compiler.update("Main.hx", 'enum Item { Value(v:$payload); public function count():Int return $result; } '
				+ "function main():Int return 0;");
			compiler.compile("Main");
		}
		build("Int", 1);
		var shapes = facts.id(Kind, DeclarationFacts.KIND_ENUM_SHAPES),
			enums = facts.id(Kind, DeclarationFacts.KIND_ENUMS),
			before = facts.revision;
		build("Int", 2);
		if (facts.changedRevision(shapes) > before || facts.changedRevision(enums) <= before)
			throw new InternalError("an enum method edit must change the members but preserve the payloads");
		before = facts.revision;
		build("String", 2);
		if (facts.changedRevision(shapes) <= before)
			throw new InternalError("an enum payload edit must invalidate constructor readers");
	}

	/** Rebuild with overlapping reads in two modules and both versions of a unit that moved between them. */
	static function sharedReadsAcrossRollback():Void {
		var database = new QueryDatabase(), facts = new DeclarationFacts(database);
		var revision = facts.beginBuild(false);
		var shared = [for (i in 0...512) facts.id(Body, "shared" + i)];
		var old = facts.id(Body, "old"), next = facts.id(Body, "next");
		var a = facts.id(Unit, "a"), b = facts.id(Unit, "b"), c = facts.id(Unit, "c");
		facts.recordUnit(a, new UnitReads(revision, shared.concat([old]), "A"));
		facts.recordUnit(b, new UnitReads(revision, shared, "A"));
		facts.recordUnit(c, new UnitReads(revision, shared, "B"));
		var commit = database.commit();
		revision = facts.beginBuild(false);
		facts.recordUnit(a, new UnitReads(revision, shared.concat([next]), "B"));
		function readers(key:Int, expected:Array<Int>):Void {
			var since = facts.changePoint();
			facts.changed(key);
			var found = facts.unitsReading(since);
			if (found == null || found.join(",") != expected.join(","))
				throw new InternalError('unexpected readers for $key: $found, expected $expected');
		}
		readers(shared[0], [a, b, c]);
		readers(next, [a]);
		readers(old, []);
		database.rollBack(commit);
		readers(old, [a]);
		readers(next, []);
		readers(shared[shared.length - 1], [a, b, c]);
	}

	/**
	 * A class in a module an edit leaves alone is checked again when the edit changes what its checks read: a method it
	 * overrides, an abstract method it has to write, a type it shows that turns internal. An edit that changes none of those
	 * builds, and taking the edit back builds again.
	 */
	static function keptChecks():Void {
		function edited(what:String, files:Array<Array<String>>, file:String, broken:String, message:String,
				harmless:String):Void {
			var compiler = new Compiler("stdlib"), original = "";
			for (entry in files) {
				compiler.update(entry[0], entry[1]);
				if (entry[0] == file)
					original = entry[1];
			}
			compiler.compile("Main");
			compiler.update(file, harmless);
			compiler.compile("Main");
			compiler.update(file, broken);
			var failed:Null<String> = null;
			try
				compiler.compile("Main")
			catch (error:compiler.core.Diagnostic.CompileError)
				failed = error.message;
			if (failed == null || !failed.contains(message))
				throw new InternalError('$what: expected "$message" from a class the edit left alone, got ${failed == null ? "a build" : failed}');
			compiler.update(file, original);
			compiler.compile("Main");
		}
		var derived = [
			"Derived.hx",
			"class Derived extends Base { public function new() { super(); } override public function size(n:Int):Int return n + 1; }"
		],
			main = ["Main.hx", "class Main { static function main():Int return new Derived().size(1); }"];
		edited("an inherited method's signature", [
			["Base.hx", "class Base { public function new() {} public function size(n:Int):Int return n; }"],
			derived,
			main
		], "Base.hx", "class Base { public function new() {} public function size(n:String):Int return 0; }",
			"incompatible signature with inherited",
			"class Base { public function new() {} public function size(n:Int):Int return n; public function other():Int return 0; }");
		edited("a new abstract method", [
			["Base.hx", "abstract class Base { public function new() {} public function size(n:Int):Int return n; }"],
			derived,
			main
		], "Base.hx",
			"abstract class Base { public function new() {} public function size(n:Int):Int return n; public abstract function area():Int; }",
			"must write abstract method",
			"abstract class Base { public function new() {} public function size(n:Int):Int return n; public function other():Int return 0; }");
		edited("a type turning internal", [
			["Kind.hx", "class Kind { public function new() {} }"],
			["Use.hx", "class Use { public var kind:Kind; public function new() { kind = new Kind(); } }"],
			["Main.hx", "class Main { static function main():Int { new Use(); return 0; } }"]
		], "Kind.hx", "internal class Kind { public function new() {} }", "which is internal",
			"class Kind { public function new() {} public var count:Int = 0; }");
	}

	/** An untaken build rolled back through `QueryDatabase` keeps `canonicalModules` and prints consistent. */
	static function canonicalRollbackConsistency():Void {
		var compiler = new Compiler("stdlib");
		var useSource =
			"import Shapes; class Use { public static function size(value:Named):Int return value.name.byteLength(); }";
		var mainSource = "class Main { static function main():Int return Use.size({name: \"ab\"}); }";
		compiler.update("Shapes.hx", "typedef Named = {name:String}; typedef Counted = {count:Int};");
		compiler.update("Use.hx", useSource);
		compiler.update("Main.hx", mainSource);
		compiler.compile("Main");
		var facts = compiler.state.declarationFacts;
		var signature = facts.existing(FactAspect.Signature, "Use.size");
		function goesThrough(type:String):Bool {
			var through = facts.dependenciesOf(signature), kind = facts.existing(FactAspect.TypeKind, type);
			return through != null && kind >= 0 && through.indexOf(kind) >= 0;
		}
		if (compiler.state.canonicalOf("Use") == null || compiler.state.canonicalOf("Shapes") == null
			|| !facts.prints.isDerivedCurrent("Use") || !goesThrough("Named"))
			throw new InternalError("initial build did not populate canonicalModules and derived prints");
		var takenPrints = facts.prints.of("Use");
		compiler.validate("Use.hx", useSource.replace("(value:Named):Int return value.name.byteLength()",
			"(value:Counted):Int return value.count"), "Main");
		if (facts.prints.of("Use") != takenPrints)
			throw new InternalError("rollback did not restore Use prints");
		if (compiler.state.canonicalOf("Use") != null)
			throw new InternalError("rollback did not drop canonicalModules for module edited in untaken build");
		if (compiler.state.canonicalOf("Shapes") == null || compiler.state.canonicalOf("Main") == null)
			throw new InternalError("rollback dropped canonicalModules for untouched modules");
		if (facts.prints.isDerivedCurrent("Use"))
			throw new InternalError("rollback left derived prints current for rolled-back module");
		if (!facts.prints.isDerivedCurrent("Shapes") || !facts.prints.isDerivedCurrent("Main"))
			throw new InternalError("rollback invalidated derived prints for untouched modules");
		compiler.update("Main.hx", mainSource + "\n");
		compiler.compile("Main");
		if (compiler.state.canonicalOf("Use") == null || !facts.prints.isDerivedCurrent("Use")
			|| !goesThrough("Named") || goesThrough("Counted"))
			throw new InternalError("subsequent build did not restore canonicalModules and fact dependencies for Use");
	}

	/** A lazy restart computes `canonicalModules` only for touched or demanded modules. */
	static function lazyRestartCanonicalOnDemand():Void {
		var identity = "canonical-lazy-restart";
		var usedSource = "class Used { public static function compute(n:Int):Int return n + 1; }";
		var unrelatedSource = "class Unrelated { public static function value():Int return 10; }";
		var mainSource = "function main():Int return Used.compute(3) + Unrelated.value();";
		var first = new Compiler("stdlib");
		first.livePatching = false;
		first.update("Used.hx", usedSource);
		first.update("Unrelated.hx", unrelatedSource);
		first.update("Main.hx", mainSource);
		first.compile("Main", null, false);
		first.state.storedModules.capture(first.state);
		var storeBytes = first.state.queries.save(identity, true).bytes();

		var restarted = new Compiler("stdlib", null, null, new StoredQueries(identity, [storeBytes], true));
		restarted.livePatching = false;
		if (!restarted.storeLoaded)
			throw new InternalError("restarted compiler did not load query store");
		restarted.update("Used.hx", usedSource.replace("n + 1", "n + 5"));
		restarted.update("Unrelated.hx", unrelatedSource);
		restarted.update("Main.hx", mainSource);
		restarted.compile("Main", null, false);
		if (restarted.state.canonicalOf("Used") == null)
			throw new InternalError("lazy restart did not compute canonicalModules for touched module Used");
		if (restarted.state.canonicalOf("Unrelated") != null || restarted.state.canonicalOf("Main") != null)
			throw new InternalError("lazy restart eagerly computed canonicalModules for untouched modules");
	}

	/** Builds `before`, then `after`, and checks whether the second build changed a declaration. */
	/**
	 * A restart stays lazy when an edit adds methods, and takes the last build's type descriptors: the edited class's own must list
	 * the methods added, its interface's default among the rest.
	 */
	static function lazyRestartTypeDescriptors():Void {
		var identity = "descriptors-lazy-restart",
			files = [
				"Sized.hx"
					=> "interface Sized { public function size():Int; public function twice():Int return size() * 2; }",
				"Unrelated.hx" => "class Unrelated { public static function value():Int return 10; }",
				"Between.hx" => "class Between { public static function value():Int return Unrelated.value(); }",
				"Main.hx" => "function main():Int { var used = new Used(); Between.value();"
					+ " var type:Class<Used> = Used; return type.classFields().length * 10 + type.instanceFields().length + used.twice(); }"
			];
		function used(added:String):String
			return "class Used implements Sized { public function new() {} public function size():Int return 1;"
				+ ' public static function one():Int return 1; $added }';
		function setup(?store:StoredQueries):Compiler {
			var made = new Compiler("stdlib", null, null, store);
			made.livePatching = false;
			for (path => text in files)
				made.update(path, text);
			return made;
		}
		files.set("Used.hx", used(""));
		var first = setup();
		var fields = GeneratedProgramRunner.exitCode(first.compile("Main", null, false));
		first.state.storedModules.capture(first.state);
		var restarted = setup(new StoredQueries(identity, [first.state.queries.save(identity, true).bytes()], true));
		if (!restarted.storeLoaded)
			throw new InternalError("restarted compiler did not load query store");
		function edit(added:String, more:Int):Void {
			files.set("Used.hx", used(added));
			restarted.update("Used.hx", used(added));
			var built = restarted.compile("Main", null, false),
				fresh = setup().compile("Main", null, false),
				exit = GeneratedProgramRunner.exitCode(built);
			if (exit != fields + more || built.artifact.hashLink().hashLinkBytes().toBytes()
				.compare(fresh.artifact.hashLink().hashLinkBytes().toBytes()) != 0)
				throw new InternalError('a restart after "$added" describes the class as it was: $exit, not ${fields + more}');
		}
		edit("public static function two():Int return 2;", 10);
		if (restarted.state.canonicalOf("Unrelated") != null)
			throw new InternalError("the restart loaded every declaration, so it took no stored descriptor");
		edit("public static function two():Int return 2; public function three():Int return 3;", 11);
	}

	/**
	 * A helper's name in a body typed with its own `T` is provisional until the body is elaborated, numbered by what the process
	 * typed before (`TypingSession.representedName`). Asking whether such a call is pure is no read: a restart would record another.
	 */
	static function provisionalNamesAreNoReads():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", "enum Failure { Empty; } class Holder<T> { final held:T; final limit:Int; "
			+ "public function new(held:T, limit:Int) { this.held = held; this.limit = limit; } "
			+ "public function take():Result<T, Failure> { "
			+ "var answer:Result<T, Failure> = limit > 1 ? Ok(held) : Err(Empty); "
			+ "if (limit > 0 && answer.isOk()) return answer; return Err(Empty); } } "
			+ "function main():Int return new Holder<() -> Int>(() -> 1, 2).take().isOk() ? 1 : 0;");
		compiler.compile("Main");
		var facts = compiler.state.declarationFacts;
		for (id in 0...facts.factCount())
			if (facts.name(id).contains("$parameter-name:") || facts.name(id).contains("$open-name:"))
				throw new InternalError('a unit read the provisional name "${facts.name(id)}"');
	}

	/**
	 * Entering a body reads its own declaration (its null safety metadata), which is that body's read. A body typed on demand,
	 * here for its result, is first asked for by whichever unit comes first, and a restart asks in another order.
	 */
	static function bodyOnDemandKeepsItsReads():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", "class Lib { public static function value() return 1; } "
			+ "class Main { static function main():Int return Lib.value(); }");
		compiler.compile("Main");
		var facts = compiler.state.declarationFacts;
		var own = facts.existing(ClassField, "Lib.value");
		function reads(unit:String):Bool {
			var record = facts.unitRecord(facts.existing(Unit, unit));
			if (record == null)
				throw new InternalError('no record of what "$unit" read');
			return record.reads.contains(own);
		}
		if (own < 0 || !reads("Lib.value"))
			throw new InternalError("a body typed on demand did not record the read of its own declaration");
		if (reads("Main.main"))
			throw new InternalError("a unit recorded what entering a body it asked for read");
	}

	static function expectChange(what:String, before:String, after:String, changes:Bool):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", before);
		compiler.compile("Main");
		var built = compiler.state.declarationFacts.revision;
		compiler.update("Main.hx", after);
		compiler.compile("Main");
		if ((compiler.state.declarationFacts.declarationsChangedAt > built) != changes)
			throw new InternalError(what + (changes ? " changed no declaration" : " changed a declaration"));
	}
}
