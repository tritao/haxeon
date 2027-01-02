package compiler.semantic;

import compiler.core.QualifiedName;
import compiler.query.QueryKind.QueryRead;
import compiler.query.WrittenQueryKind;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.StoredPurity.PurityNodeRecord;
import compiler.syntax.Ast;
import compiler.types.analysis.NoReturnDeclarations;
import compiler.types.analysis.PurityAnnotations;
import compiler.types.analysis.PurityInference;
import compiler.types.analysis.PurityInference.PurityDraft;
import compiler.types.analysis.PurityInference.PurityTables;
import compiler.types.analysis.ReceiverMutationInference;

/** What one module contributed to the program purity is inferred over: its canonical declarations (`CanonicalModule`). */
private class Contribution {
	public final canonical:CanonicalModule;
	public final aliases:Array<AstTypeAlias>;
	public final enums:Array<AstEnum>;
	public final abstracts:Array<AstAbstract>;
	public final interfaces:Array<AstInterface>;
	public final classes:Array<AstClass>;
	public final functions:Array<AstFunction>;

	public function new(canonical:CanonicalModule) {
		this.canonical = canonical;
		aliases = canonical.aliases;
		enums = canonical.enums;
		abstracts = canonical.abstracts;
		interfaces = canonical.interfaces;
		classes = canonical.classes;
		functions = canonical.programFunctions;
	}

	/** Whether `canonical` is the same canonical module: a module made again holds a new one. */
	public inline function heldBy(canonical:CanonicalModule):Bool
		return this.canonical == canonical;
}

/**
 * Committed purity and never-returns answers for a build, stored at key 0 in `QueryDatabase`
 * (`WrittenQueryKind<PurityAnswers>`). Holds only value maps and scalar metadata (ADR 0003 decision 14) so
 * `QueryDatabase.rollBack` restores the previous build's answers directly without mutating them in place.
 */
class PurityAnswers {
	/** The inferred-pure functions and constructions, and the value-class methods that write nothing of their receiver. */
	public final pure:Map<String, Bool>;

	/** The functions declared never to return. */
	public final noReturn:Map<String, Bool>;

	/**
	 * The answers of what the program does not declare now but did (a function of a module the entry no longer reaches): its pure
	 * functions and constructions, and its functions declared never to return. An answer a typed body read is the one it last had,
	 * so a module that leaves the program moves none, and one that comes back moves only those that come out otherwise.
	 */
	public final outsidePure:Map<String, Bool>;

	public final outsideNoReturn:Map<String, Bool>;

	/** `@:pure`-annotated functions in this build, for deterministic store persistence and `moves` comparison. */
	public final annotatedPure:Map<String, Bool>;

	/** True when `pure` / `noReturn` were restored from the query store and have not yet been solved anew. */
	public final restoredAnswers:Bool;

	public final restoredTables:Null<PurityTables>;

	/** Nodes walked vs reused from `StoredPurity` during the update that produced these answers. */
	public final walkedNodes:Int;

	public final reusedNodes:Int;

	/** The point in the facts' changes this build was brought up to date with (`DeclarationFacts.changePoint`); -1 for none. */
	public final solvedAt:Int;

	/** Monotonic version identifying the incremental cache state that produced these answers. */
	public final version:Int;

	public function new(pure:Map<String, Bool>, noReturn:Map<String, Bool>, outsidePure:Map<String, Bool>,
			outsideNoReturn:Map<String, Bool>, annotatedPure:Map<String, Bool>, restoredAnswers:Bool,
			restoredTables:Null<PurityTables>, walkedNodes:Int, reusedNodes:Int, solvedAt:Int, version:Int) {
		this.pure = pure;
		this.noReturn = noReturn;
		this.outsidePure = outsidePure;
		this.outsideNoReturn = outsideNoReturn;
		this.annotatedPure = annotatedPure;
		this.restoredAnswers = restoredAnswers;
		this.restoredTables = restoredTables;
		this.walkedNodes = walkedNodes;
		this.reusedNodes = reusedNodes;
		this.solvedAt = solvedAt;
		this.version = version;
	}
}

/**
 * The program's purity and never-returns answers (`ProgramFacts`), backed by `QueryDatabase`:
 * - Per-node dependency edges, recorded `DeclarationFacts` reads, and `ReadFilter` live in `StoredPurity` (`RecordedQueryKind`).
 * - Published whole-program answers (`PurityAnswers`) live in `answersKind` (`WrittenQueryKind<PurityAnswers>`).
 *
 * Both kinds participate directly in `QueryDatabase.commit` and `QueryDatabase.rollBack`, so failed, validated, or discarded
 * builds roll back automatically without in-place mutation of committed answers or special-case `updatingPurity` hooks.
 *
 * Purity is the greatest fixpoint `PurityInference.infer` finds: a function whose walk found no direct effect is pure while every
 * function it depends on is. Each function or construction the inference walks is a node, with what its walk found it depends on
 * and the facts the walk read (`PurityDependencyEntry`). A warm build walks again the nodes of the modules it made again and the
 * nodes that read a fact that changed (`StoredPurity.staleReadersOf`); a node whose dependencies come out the same changes nothing.
 * When some do change, the fixpoint is settled again over the nodes that can reach them: those that were impure become pure
 * tentatively where they reach a change through impure nodes, and every node that is found impure makes its pure dependents checked
 * again, which gives the greatest fixpoint again, cycles included. `--check-reuse` compares the answers with `PurityInference.infer`'s.
 */
class ProgramPurity implements compiler.types.analysis.PurityInference.PurityNames {
	@:processWide("a shared empty answer, never added to: the work maps copy it before their first write")
	static final EMPTY_MAP:Map<String, Bool> = [];

	final facts:DeclarationFacts;

	/** The nodes' records; none for a program that declares a name twice, whose every update starts over. */
	public final stored:StoredPurity;

	final answersKind:WrittenQueryKind<PurityAnswers>;

	/** Whether walking a function body whose syntax was skipped throws `BodyRequired` instead of treating it as empty. */
	var requireBodies = false;

	/** The inferred-pure functions and constructions, and the value-class methods that write nothing of their receiver. */
	public var pure(get, never):Map<String, Bool>;

	inline function get_pure():Map<String, Bool> {
		var current = answersKind.value(0);
		return current == null ? EMPTY_MAP : current.pure;
	}

	/** The functions declared never to return. */
	public var noReturn(get, never):Map<String, Bool>;

	inline function get_noReturn():Map<String, Bool> {
		var current = answersKind.value(0);
		return current == null ? EMPTY_MAP : current.noReturn;
	}

	/** Nodes walked vs reused from `StoredPurity` during the last `update` call. */
	public var walkedNodes(get, never):Int;

	inline function get_walkedNodes():Int {
		var current = answersKind.value(0);
		return current == null ? 0 : current.walkedNodes;
	}

	public var reusedNodes(get, never):Int;

	inline function get_reusedNodes():Int {
		var current = answersKind.value(0);
		return current == null ? 0 : current.reusedNodes;
	}

	// Copy-on-write working state for the build currently running `update` / `solveAnew`.
	// Never mutates maps belonging to a previously committed `PurityAnswers`.
	var workPure:Map<String, Bool> = EMPTY_MAP;
	var workPureCopied = false;
	var workNoReturn:Map<String, Bool> = EMPTY_MAP;
	var workNoReturnCopied = false;
	var workOutsidePure:Map<String, Bool> = EMPTY_MAP;
	var workOutsidePureCopied = false;
	var workOutsideNoReturn:Map<String, Bool> = EMPTY_MAP;
	var workOutsideNoReturnCopied = false;
	var workAnnotatedPure:Map<String, Bool> = EMPTY_MAP;
	var workAnnotatedPureCopied = false;
	var workWalked = 0;
	var workReused = 0;

	// Monotonic version counter; `cacheVersion` matches `answersKind.value(0).version` iff no rollback invalidated the
	// in-memory incremental fixpoint graph below.
	var versionCounter = 0;
	var cacheVersion = 0;

	// The program: what each module contributed, and its declarations by name over all of them, the signature table as
	// `SemanticProgram.fillSignatures` makes it. A declaration whose facts did not change may be held as an earlier build made it.
	var contributed:Map<String, Contribution> = [];
	var signatures:Map<String, AstFunction> = [];
	var classes:Map<String, AstClass> = [];
	var interfaces:Map<String, AstInterface> = [];
	var enums:Map<String, AstEnum> = [];
	var abstracts:Map<String, AstAbstract> = [];
	var aliases:Map<String, AstTypeAlias> = [];

	/** The classes held with methods made from other declarations (an implicit constructor, interface accessors). */
	var derivedClasses:Map<String, Bool> = [];

	var inference:Null<PurityInference> = null;

	// In-memory fixpoint graph by dense id; a node gone keeps its id with role 0. The nodes of
	// `PurityInference.SETS` stand for sets of functions; every published answer depends on that of the conversions.
	var ids:Map<String, Int> = [];
	var names:Array<String> = [];
	var roles:Array<Int> = [];
	var entries:Array<Null<PurityDependencyEntry>> = [];
	var nodePure:Array<Bool> = [];

	/** The nodes whose dependencies name each function. */
	var dependents:Map<String, Array<Int>> = [];

	/** The functions of each of `PurityInference.SETS`. */
	var sets:Array<Map<String, Bool>> = noSets();

	static function noSets():Array<Map<String, Bool>>
		return [for (_ in PurityInference.SETS) new Map<String, Bool>()];

	/** What tells which functions are annotated pure while the program's declarations are not held (`settleRestored`); null otherwise. */
	var restoredNames:Null<LoadedDeclarations> = null;

	/** Whether the declarations are held by name without two of the same name; otherwise each update starts over. */
	var unique = false;

	/** A node's role besides `PurityInference`'s: a construction fact, published when pure. */
	static inline final FRESH = 8;

	/** A node that stands for a set of functions. */
	static inline final SET = 16;

	public function new(facts:DeclarationFacts, stored:StoredPurity, answersKind:WrittenQueryKind<PurityAnswers>) {
		this.facts = facts;
		this.stored = stored;
		this.answersKind = answersKind;
	}

	/** Forgets everything: the next update starts over. */
	public function clear():Void {
		answersKind.clear();
		stored.clear();
		cacheVersion = 0;
		clearWork();
		reset();
	}

	/**
	 * Restores the last build's purity and no-return answers from the query store without parsing or canonicalizing modules.
	 * Leaves `solvedAt = -1` so any subsequent edit that changes declarations or modules re-solves incrementally from
	 * persisted `StoredPurity` nodes.
	 */
	public function restoreFromStore(pureKeys:Array<String>, noReturnKeys:Array<String>, outsidePureKeys:Array<String>,
			outsideNoReturnKeys:Array<String>, ?annotatedPureKeys:Array<String>, ?tables:PurityTables):Void {
		reset();
		cacheVersion = 0;
		var nextVersion = ++versionCounter;
		answersKind.write(0, new PurityAnswers([for (key in pureKeys) key => true],
			[for (key in noReturnKeys) key => true],
			[for (key in outsidePureKeys) key => true],
			[for (key in outsideNoReturnKeys) key => true],
			annotatedPureKeys == null ? [] : [for (key in annotatedPureKeys) key => true],
			true, tables, 0, 0, -1, nextVersion));
	}

	/** Sorted keys of `@:pure`-annotated functions for deterministic store persistence. */
	public function sortedAnnotatedPureKeys():Array<String> {
		var current = answersKind.value(0);
		if (current == null)
			return [];
		var keys = [for (key in current.annotatedPure.keys()) key];
		std.Comparison.sort(keys);
		return keys;
	}

	/** Sorted keys of `pure` for deterministic store persistence. */
	public function sortedPureKeys():Array<String> {
		var keys = [for (key in pure.keys()) key];
		std.Comparison.sort(keys);
		return keys;
	}

	/** Sorted keys of `noReturn` for deterministic store persistence. */
	public function sortedNoReturnKeys():Array<String> {
		var keys = [for (key in noReturn.keys()) key];
		std.Comparison.sort(keys);
		return keys;
	}

	/**
	 * Sorted names of the answers kept for what the program no longer declares, pure ones then never-returning ones; without those
	 * nothing read, for a store that leaves out the facts nothing names (`DeclarationFacts.leavesOut`).
	 */
	public function sortedOutsideKeys():{pure:Array<String>, noReturn:Array<String>} {
		var current = answersKind.value(0);
		if (current == null)
			return {pure: [], noReturn: []};
		var pureKeys = [for (key in current.outsidePure.keys()) if (!facts.leavesOut(FactAspect.Purity, key)) key],
			noReturnKeys =
				[for (key in current.outsideNoReturn.keys()) if (!facts.leavesOut(FactAspect.NoReturn, key)) key];
		std.Comparison.sort(pureKeys);
		std.Comparison.sort(noReturnKeys);
		return {pure: pureKeys, noReturn: noReturnKeys};
	}

	function reset():Void {
		contributed = [];
		signatures = [];
		classes = [];
		interfaces = [];
		enums = [];
		abstracts = [];
		aliases = [];
		derivedClasses = [];
		inference = null;
		resetGraph();
	}

	function resetGraph():Void {
		ids = [];
		names = [];
		roles = [];
		entries = [];
		nodePure = [];
		dependents = [];
		sets = noSets();
	}

	function clearWork():Void {
		workPure = EMPTY_MAP;
		workPureCopied = false;
		workNoReturn = EMPTY_MAP;
		workNoReturnCopied = false;
		workOutsidePure = EMPTY_MAP;
		workOutsidePureCopied = false;
		workOutsideNoReturn = EMPTY_MAP;
		workOutsideNoReturnCopied = false;
		workAnnotatedPure = EMPTY_MAP;
		workAnnotatedPureCopied = false;
		workWalked = 0;
		workReused = 0;
	}

	inline function setWorkPure(key:String, value:Bool):Void {
		if (workPure.exists(key) == value)
			return;
		if (!workPureCopied) {
			workPure = workPure.copy();
			workPureCopied = true;
		}
		if (value)
			workPure.set(key, true);
		else
			workPure.remove(key);
	}

	inline function setWorkNoReturn(key:String, value:Bool):Void {
		if (workNoReturn.exists(key) == value)
			return;
		if (!workNoReturnCopied) {
			workNoReturn = workNoReturn.copy();
			workNoReturnCopied = true;
		}
		if (value)
			workNoReturn.set(key, true);
		else
			workNoReturn.remove(key);
	}

	inline function setWorkOutsidePure(key:String, value:Bool):Void {
		if (workOutsidePure.exists(key) == value)
			return;
		if (!workOutsidePureCopied) {
			workOutsidePure = workOutsidePure.copy();
			workOutsidePureCopied = true;
		}
		if (value)
			workOutsidePure.set(key, true);
		else
			workOutsidePure.remove(key);
	}

	inline function setWorkOutsideNoReturn(key:String, value:Bool):Void {
		if (workOutsideNoReturn.exists(key) == value)
			return;
		if (!workOutsideNoReturnCopied) {
			workOutsideNoReturn = workOutsideNoReturn.copy();
			workOutsideNoReturnCopied = true;
		}
		if (value)
			workOutsideNoReturn.set(key, true);
		else
			workOutsideNoReturn.remove(key);
	}

	inline function setWorkAnnotatedPure(key:String, value:Bool):Void {
		if (workAnnotatedPure.exists(key) == value)
			return;
		if (!workAnnotatedPureCopied) {
			workAnnotatedPure = workAnnotatedPure.copy();
			workAnnotatedPureCopied = true;
		}
		if (value)
			workAnnotatedPure.set(key, true);
		else
			workAnnotatedPure.remove(key);
	}

	/**
	 * Brings the answers up to date with the program made of `names`' modules, and moves each answer a typed body read that
	 * changed. `derived` maps each class given methods made from other declarations to the class with them, and `derivedMethods`
	 * names those methods; `owners` gives each function's module (`Class.new` a class's). `keepNodes` is true when the compile
	 * keeps a session (`StoredPurity` records per-node reads and dependencies in `QueryDatabase`); false for a one-shot compile,
	 * which infers the answers once in parallel without recording node reads.
	 */
	public function update(canonicalOf:(String) -> Null<CanonicalModule>, names:Array<String>,
			derived:Map<String, AstClass>,
			derivedMethods:Array<String>, owners:Map<String, String>, keepNodes:Bool,
			strictBodies:Bool = false):Void {
		var previousRequire = requireBodies;
		requireBodies = strictBodies;
		defer requireBodies = previousRequire;
		var prev = answersKind.value(0);
		var canIncremental = prev != null && prev.version == cacheVersion && !prev.restoredAnswers && unique
			&& prev.solvedAt >= 0 && keepNodes;
		var changes = prev != null && canIncremental ? facts.changesSince(prev.solvedAt) : null;
		var nextSolvedAt = facts.changePoint();
		if (changes == null || prev == null) {
			solveAnew(canonicalOf, names, derived, derivedMethods, owners, keepNodes, prev, nextSolvedAt);
			return;
		}
		var changed:Map<Int, Bool> = [for (id in changes) id => true];
		// What arrives and what leaves: every module made again, gone or new, and every class whose made methods changed.
		var present:Map<String, Bool> = [], leaving:Array<String> = [], arriving:Array<String> = [];
		for (name in names) {
			var canonical = canonicalOf(name);
			if (canonical == null)
				continue;
			present.set(name, true);
			var held = contributed.get(name);
			if (held != null && held.heldBy(canonical))
				continue;
			if (held != null)
				leaving.push(name);
			arriving.push(name);
		}
		for (name in contributed.keys())
			if (!present.exists(name))
				leaving.push(name);
		var touched:Map<String, Bool> = [], touchedClasses:Map<String, Bool> = [];
		var leavingKeys:Map<String, Bool> = [], leavingTypes:Map<String, Bool> = [];
		for (module in leaving) {
			var contribution = contributed.get(module);
			if (contribution == null)
				continue;
			eachKey(contribution, true, key -> {
				leavingKeys.set(key, true);
				return true;
			});
			eachType(contribution, name -> leavingTypes.set(name, true));
			for (decl in contribution.classes)
				touchedClasses.set(decl.name, true);
		}
		for (key in leavingKeys.keys())
			touched.set(key, true);
		// A name declared twice is held as the signature table holds it only when every update starts over.
		var arrivingKeys:Map<String, Bool> = [], arrivingTypes:Map<String, Bool> = [], clash = false;
		for (module in arriving) {
			var canonical = canonicalOf(module);
			if (canonical == null)
				continue;
			var contribution = new Contribution(canonical);
			eachKey(contribution, false, key -> {
				if (arrivingKeys.exists(key) || (signatures.exists(key) && !leavingKeys.exists(key)))
					clash = true;
				arrivingKeys.set(key, true);
				touched.set(key, true);
				return true;
			});
			eachType(contribution, name -> {
				if (arrivingTypes.exists(name) || ((isTypeName(name) || aliases.exists(name))
					&& !leavingTypes.exists(name)))
					clash = true;
				arrivingTypes.set(name, true);
			});
			for (decl in contribution.classes) {
				touchedClasses.set(decl.name, true);
				var made = derived.get(decl.name);
				if (made != null)
					for (method in made.methods)
						touched.set(decl.name + "." + method.name, true);
			}
		}
		if (clash) {
			solveAnew(canonicalOf, names, derived, derivedMethods, owners, keepNodes, prev, nextSolvedAt);
			return;
		}

		// Begin copy-on-write working state from `prev` (never mutates `prev`'s maps).
		workPure = prev.pure;
		workPureCopied = false;
		workNoReturn = prev.noReturn;
		workNoReturnCopied = false;
		workOutsidePure = prev.outsidePure;
		workOutsidePureCopied = false;
		workOutsideNoReturn = prev.outsideNoReturn;
		workOutsideNoReturnCopied = false;
		workAnnotatedPure = prev.annotatedPure;
		workAnnotatedPureCopied = false;
		workWalked = 0;
		workReused = 0;

		// A class whose made methods changed is held again: one given them or losing them, or one whose made method's signature
		// goes through a change (an implicit constructor's, through its base's), or a copy of an interface's default whose body changed.
		var refreshed:Map<String, Bool> = [];
		for (name in derivedMethods)
			if (changed.exists(facts.existing(FactAspect.Signature, name)))
				refreshed.set(QualifiedName.parentOrEmpty(name), true);
		for (name => declaration in derived)
			if (!derivedClasses.exists(name) || !sameMethods(classes.get(name), declaration)
				|| copiesChangedDefault(declaration, changed))
				refreshed.set(name, true);
		for (name in derivedClasses.keys())
			if (!derived.exists(name))
				refreshed.set(name, true);
		var holdAgain = [for (name in refreshed.keys()) if (!touchedClasses.exists(name)) name];
		for (name in holdAgain) {
			touchedClasses.set(name, true);
			var held = classes.get(name);
			if (held != null)
				for (method in held.methods)
					touched.set(name + "." + method.name, true);
			var made = derived.get(name);
			if (made != null)
				for (method in made.methods)
					touched.set(name + "." + method.name, true);
		}
		// A type whose shape changed can change what the functions named under it are taken for (`roleOf`), and the constructions
		// of the classes extending it; those of its own module are touched already.
		var shapes:Map<String, Bool> = [], scalars = false;
		for (id in changes)
			if (facts.aspect(id) == FactAspect.Shape) {
				var name = facts.name(id);
				shapes.set(name, true);
				if (aliases.exists(name) || abstracts.exists(name))
					scalars = true;
			}
		if (shapes.iterator().hasNext()) {
			for (key in signatures.keys())
				if (shapes.exists(QualifiedName.parentOrEmpty(key)))
					touched.set(key, true);
			for (name in classes.keys())
				if (extendsAny(name, shapes))
					touchedClasses.set(name, true);
		}
		var before:Map<String, Bool> = [],
			noReturnBefore:Map<String, Bool> = [],
			annotatedBefore:Map<String, Bool> = [];
		for (key in touched.keys()) {
			remember(before, key);
			remember(before, ReceiverMutationInference.PREFIX + key);
			noReturnBefore.set(key, workNoReturn.exists(key) || workOutsideNoReturn.exists(key));
			annotatedBefore.set(key, isAnnotatedPure(key));
		}
		for (name in touchedClasses.keys())
			remember(before, PurityInference.constructorFact(name));

		for (module in leaving)
			forget(module);
		for (name in holdAgain) {
			var made = derived.get(name);
			hold(name, made ?? contributedClass(name, owners), made != null);
		}
		for (module in arriving) {
			var canonical = canonicalOf(module);
			if (canonical != null)
				add(module, canonical, derived);
		}
		for (name in shapes.keys())
			if (aliases.exists(name) || abstracts.exists(name))
				scalars = true;

		var kinds = false;
		for (id in changes)
			if (facts.aspect(id) == FactAspect.Kind)
				kinds = true;
		if (kinds || holdAgain.length > 0)
			inference = newInference();
		var nodesChanged:Map<String, Bool> = [];
		for (key in touched.keys()) {
			walkFunction(key, owners, nodesChanged, false, true);
			var hasExplicitPure = signatures.exists(key)
				&& PurityAnnotations.hasPureAnnotation(key, signatures, classes);
			setWorkAnnotatedPure(key, hasExplicitPure);
			var answer = noReturnOf(key);
			if (!declares(key)) {
				// Out of the program, it keeps the answer it had.
				if (noReturnBefore.get(key) == true)
					setWorkOutsideNoReturn(key, true);
				setWorkNoReturn(key, false);
				continue;
			}
			setWorkOutsideNoReturn(key, false);
			setWorkNoReturn(key, answer);
			if (answer != noReturnBefore.get(key)) {
				var id = facts.existing(FactAspect.NoReturn, key);
				if (id >= 0)
					facts.changed(id);
			}
			if (annotatedBefore.get(key) != isAnnotatedPure(key))
				nodesChanged.set(key, true);
		}
		for (name in touchedClasses.keys())
			walkConstruction(name, owners, nodesChanged, false, true);
		// The nodes of other modules that read a fact that changed, found via `StoredPurity`'s `ReadFilter`.
		for (storedId in stored.staleReadersOf(changes)) {
			var rec = stored.nodeAt(storedId);
			if (rec == null)
				continue;
			var name = stored.nameOf(storedId);
			if (rec.role & FRESH != 0)
				walkConstruction(name.removePrefix(PurityInference.constructorFact("")), owners, nodesChanged,
					true, true);
			else
				walkFunction(name, owners, nodesChanged, true, true);
		}
		updateSets(nodesChanged);
		receivers(scalars ? null : touched, before);
		publish(settle(nodesChanged), before);
		for (name => answer in before) {
			var declared = declares(name);
			if (declared)
				setWorkOutsidePure(name, false);
			if (answerOf(name) == answer)
				continue;
			if (!declared) {
				// Out of the program, it keeps the answer it had.
				if (answer)
					setWorkOutsidePure(name, true);
				continue;
			}
			var id = facts.existing(FactAspect.Purity, name);
			if (id >= 0)
				facts.changed(id);
		}
		var nextVersion = ++versionCounter;
		cacheVersion = nextVersion;
		answersKind.write(0, new PurityAnswers(workPure, workNoReturn, workOutsidePure, workOutsideNoReturn,
			workAnnotatedPure, false, null, workWalked, workReused, nextSolvedAt, nextVersion));
		clearWork();
	}

	/**
	 * Brings answers restored from the store up to date with a build whose edits, in the modules `edited`, changed bodies and
	 * functions alone (`SemanticAssembly.onlyFunctionsChanged`, `added` naming the new ones), without loading the program: the
	 * stored nodes that read what changed, and the edited functions the store holds no node of (a compilation unit's holds its
	 * own modules'), are walked again, loading what they name (`moduleOf`, `canonicalOf`), and the fixpoint is settled over the stored graph when one depends on other functions than it did. Gives false, keeping the answers
	 * restored, when an answer a typed body may have read moved or cannot be told without the whole program: `update` then works
	 * them out over it, and moves them.
	 */
	public function updateRestored(edited:Array<String>, added:Map<String, Bool>,
			@:escaping moduleOf:(String) -> Null<String>,
			@:escaping canonicalOf:(String) -> Null<CanonicalModule>,
			strictBodies:Bool = false):Bool {
		var previousRequire = requireBodies;
		requireBodies = strictBodies;
		defer requireBodies = previousRequire;
		var prev = answersKind.value(0), tables = prev == null ? null : prev.restoredTables;
		if (prev == null || tables == null || !stored.hasNodes())
			return false;
		final prior = prev;
		var loaded = new LoadedDeclarations(prev.annotatedPure, moduleOf, canonicalOf);
		var local = PurityInference.createLocal(loaded.signatures, loaded.classes, loaded, tables);
		var moved:Map<String, Bool> = [], walked:Map<Int, PurityNodeRecord> = [], otherwise = false, count = 0;
		// A method added beside one it overrides or that overrides it joins that one's family (`PurityTables.overrideFamilies`), which
		// the methods calling it depend on; any other only occupies its name in the classes it extends.
		var occupied:Array<String> = [];
		for (name in added.keys()) {
			var owner = QualifiedName.parentOrEmpty(name),
				method = QualifiedName.last(name),
				declaration = loaded.classes.entry(owner);
			if (declaration == null || !declaresInstance(declaration, method))
				continue;
			if (tables.overridden.exists(name))
				return false;
			var seen:Map<String, Bool> = [owner => true], base = declaration.base;
			while (base != null) {
				var baseName = switch base {
					case NamedType(name) | AppliedType(name, _): name;
					default: null;
				};
				var parent = baseName == null || seen.exists(baseName) ? null : loaded.classes.entry(baseName);
				if (baseName == null || parent == null)
					break;
				seen.set(baseName, true);
				if (declaresInstance(parent, method))
					return false;
				occupied.push(baseName + "." + method);
				base = parent.base;
			}
		}
		if (occupied.length > 0) {
			var overridden = tables.overridden.copy();
			for (name in occupied)
				overridden.set(name, true);
			tables = {
				overridden: overridden,
				overrideFamilies: tables.overrideFamilies,
				getters: tables.getters,
				setters: tables.setters,
				constructors: tables.constructors
			};
		}
		var reached:Array<String> = [], construction = PurityInference.constructorFact("");
		// Walks node `name`, `before` as stored; false when what it depends on cannot be told.
		function walk(name:String, module:String, before:Null<PurityNodeRecord>):Bool {
			var record = walkRestored(local, loaded, name, module);
			if (record == null)
				return before == null;
			if ((before != null && before.role != record.role) || !tellsDependencies(loaded, record))
				return false;
			walked.set(stored.idOf(name), record);
			count++;
			if (before == null || !PurityDependencyEntry.sameDependencies(before.dependencies, record.dependencies))
				otherwise = true;
			var needs = record.dependencies;
			if (needs != null)
				for (needed in needs)
					reached.push(needed);
			return true;
		}
		for (id in 0...stored.resultLimit) {
			var record = stored.nodeAt(id);
			if (record != null && !facts.currentResultSince(record, record.revision)
				&& !walk(stored.nameOf(id), record.module, record))
				return false;
		}
		for (module in edited) {
			var canonical = canonicalOf(module);
			if (canonical == null)
				return false;
			var told = true;
			eachKey(new Contribution(canonical), false, key -> {
				if (!told)
					return false;
				var fn = loaded.signatures.entry(key);
				if (fn != null && (NoReturnDeclarations.has(fn) != prior.noReturn.exists(key)
					|| PurityAnnotations.hasPureAnnotation(key, loaded.signatures.loadedEntries(),
					loaded.classes.loadedEntries()) != prior.annotatedPure.exists(key)))
					told = false;
				else if (stored.nodeByName(key) == null)
					told = walk(key, module, null);
				return told;
			});
			for (declaration in canonical.classes) {
				var name = PurityInference.constructorFact(declaration.name);
				if (told && stored.nodeByName(name) == null)
					told = walk(name, module, null);
			}
			if (!told)
				return false;
			for (declaration in canonical.classes)
				if (PurityInference.isValueClass(declaration)) {
					for (field in declaration.fields)
						loaded.loadScalar(field.type);
					for (method in declaration.methods) {
						var name = declaration.name + "." + method.name, key = ReceiverMutationInference.PREFIX + name;
						var answer = PurityInference.readOnlyReceiver(name, method, loaded.classes.loadedEntries(),
							loaded.abstracts, loaded.aliases);
						if (answer != prev.pure.exists(key))
							moved.set(key, answer);
					}
				}
		}
		// What the walked nodes depend on and the store holds no node of, as the methods made for a unit's classes.
		while (reached.length > 0) {
			var name = reached.pop();
			if (name != null && stored.nodeByName(name) == null && !walked.exists(stored.idOf(name))
				&& !walk(name,
				moduleOf(name.removePrefix(construction)) ?? "",
				null))
				return false;
		}
		if (otherwise)
			settleRestored(walked, loaded, prev.pure, moved);
		for (name in moved.keys())
			if (facts.existing(FactAspect.Purity, name) >= 0)
				return false;
		for (id => record in walked)
			stored.setNode(stored.nameOf(id), record.role, record.module, record);
		var pure = prev.pure;
		if (moved.iterator().hasNext()) {
			pure = pure.copy();
			for (name => answer in moved)
				if (answer)
					pure.set(name, true);
				else
					pure.remove(name);
		}
		if (count > 0 || occupied.length > 0)
			answersKind.write(0, new PurityAnswers(pure, prev.noReturn, prev.outsidePure, prev.outsideNoReturn,
				prev.annotatedPure, true, tables, count, 0, -1, ++versionCounter));
		return true;
	}

	/** Whether `declaration` declares the instance method `method`, other than its constructor. */
	static function declaresInstance(declaration:AstClass, method:String):Bool {
		if (method != "new")
			for (declared in declaration.methods)
				if (declared.name == method && !declared.isStatic)
					return true;
		return false;
	}

	/**
	 * What the walk of node `name` of module `module` finds, or null when it is no node.
	 */
	function walkRestored(local:PurityInference, loaded:LoadedDeclarations, name:String,
			module:String):Null<PurityNodeRecord> {
		var construction = PurityInference.constructorFact(""), role:Int, found:PurityDependencyEntry;
		if (name.startsWith(construction)) {
			var owner = name.removePrefix(construction),
				declaration = loaded.classes.entry(owner),
				fn = loaded.signatures.entry(owner + ".new");
			if (declaration == null || local.freshConstructorKey(owner) == null || (fn != null && fn.isExtern == true))
				return null;
			role = FRESH;
			found = local.record(facts, constructionReads(owner),
				() -> local.constructionDependencies(owner, declaration, fn));
		} else {
			var fn = loaded.signatures.entry(name);
			role = fn == null ? 0 : local.roleOf(name, fn, loaded.abstracts);
			if (fn == null || role == 0)
				return null;
			if (requireBodies && fn.body.skipped)
				throw new compiler.syntax.AstBody.BodyRequired(name, fn.span.file.path);
			found = local.record(facts, ownReads(name, fn), () -> local.dependenciesOf(fn, name));
		}
		return new PurityNodeRecord(role, module, stored.groupOf(module), found.revision, found.readsArray(),
			found.dependencies);
	}

	/** Whether `record`'s walk found every function it looked for that is a node: one the loaded declarations miss leaves it unknown. */
	function tellsDependencies(loaded:LoadedDeclarations, record:PurityNodeRecord):Bool {
		for (i in 0...record.readCount) {
			var read = record.readAt(i);
			var id = QueryRead.key(read);
			if (QueryRead.kind(read) == facts.index && facts.aspect(id) == FactAspect.Signature) {
				var name = facts.name(id);
				if (loaded.signatures.entry(name) == null && stored.nodeByName(name) != null)
					return false;
			}
		}
		return true;
	}

	/** Settles the fixpoint over the stored graph with the nodes `walked` in place of theirs, and puts in `moved` each answer not in `pure` as it is. */
	function settleRestored(walked:Map<Int, PurityNodeRecord>, loaded:LoadedDeclarations,
			pure:Map<String, Bool>, moved:Map<String, Bool>):Void {
		reset();
		restoredNames = loaded;
		for (id in 0...stored.resultLimit) {
			var record = stored.nodeAt(id);
			if (record != null && !walked.exists(id))
				installRestoredNode(stored.nameOf(id), record.role, record);
		}
		for (id => record in walked)
			installRestoredNode(stored.nameOf(id), record.role, record);
		updateSets(null);
		settle(null);
		restoredNames = null;
		eachPublished((name, answer) -> if (answer != pure.exists(name)) moved.set(name, answer));
		reset();
	}

	/** Infers every answer anew (reusing `StoredPurity` nodes whose recorded reads still hold), and moves each answer a typed body read that it changes. */
	function solveAnew(canonicalOf:(String) -> Null<CanonicalModule>, names:Array<String>,
			derived:Map<String, AstClass>,
			derivedMethods:Array<String>, owners:Map<String, String>, keepNodes:Bool, prev:Null<PurityAnswers>,
			nextSolvedAt:Int):Void {
		var previousPure = prev == null ? EMPTY_MAP : prev.pure,
			previousNoReturn = prev == null ? EMPTY_MAP : prev.noReturn,
			previousOutsidePure = prev == null ? EMPTY_MAP : prev.outsidePure,
			previousOutsideNoReturn = prev == null ? EMPTY_MAP : prev.outsideNoReturn,
			previousAnnotated = prev == null ? EMPTY_MAP : prev.annotatedPure,
			wasAnnotated = (name:String) -> previousAnnotated.exists(name) || PurityAnnotations.isPureByName(name),
			moves = prev != null;
		workPure = [];
		workPureCopied = true;
		workNoReturn = [];
		workNoReturnCopied = true;
		workOutsidePure = [];
		workOutsidePureCopied = true;
		workOutsideNoReturn = [];
		workOutsideNoReturnCopied = true;
		workAnnotatedPure = [];
		workAnnotatedPureCopied = true;
		workWalked = 0;
		workReused = 0;
		reset();
		unique = keepNodes;
		// In the signature table's order (`SemanticProgram.fillSignatures`), so that a name declared twice is held as it holds it.
		var canonicalList:Array<{name:String, canonical:CanonicalModule}> = [];
		for (name in names) {
			var canonical = canonicalOf(name);
			if (canonical != null)
				canonicalList.push({name: name, canonical: canonical});
		}
		var types:Map<String, Bool> = [];
		for (entry in canonicalList) {
			var canonical = entry.canonical;
			if (keepNodes) {
				var contribution = new Contribution(canonical);
				contributed.set(entry.name, contribution);
				eachType(contribution, name -> {
					if (types.exists(name))
						unique = false;
					types.set(name, true);
				});
			}
			for (decl in canonical.aliases)
				aliases.set(decl.name, decl);
			for (decl in canonical.enums)
				enums.set(decl.name, decl);
		}
		for (entry in canonicalList)
			for (decl in entry.canonical.interfaces) {
				interfaces.set(decl.name, decl);
				for (method in decl.methods)
					claim(decl.name + "." + method.name, method);
			}
		for (entry in canonicalList)
			for (decl in entry.canonical.classes) {
				var held = derived.get(decl.name) ?? decl;
				if (keepNodes && held != decl)
					derivedClasses.set(decl.name, true);
				classes.set(decl.name, held);
				for (method in held.methods)
					claim(decl.name + "." + method.name, method);
			}
		for (entry in canonicalList)
			for (decl in entry.canonical.abstracts) {
				abstracts.set(decl.name, decl);
				for (method in decl.methods)
					claim(decl.name + "." + method.name,
						SemanticProgram.withOwnerTypeParameters(method, decl.typeParameters));
			}
		for (entry in canonicalList)
			for (fn in entry.canonical.programFunctions)
				claim(fn.name, fn);
		var currentInference = newInference();
		inference = currentInference;
		if (!keepNodes) {
			// The fixpoint needs call edges, but no declaration reads. Nodes with no outgoing edges
			// share their immutable result, distinguishing a direct effect from an empty dependency set.
			var noReads:Array<Int> = [],
				effect = new PurityDependencyEntry(0, noReads, null),
				leaf = new PurityDependencyEntry(0, noReads, []);
			function node(needs:Null<Map<String, Bool>>):PurityDependencyEntry
				return needs == null ? effect : needs.size() == 0 ? leaf
					: new PurityDependencyEntry(0, noReads, PurityDependencyEntry.listed(needs));
			var sigKeys:Array<String> = [],
				sigFns:Array<AstFunction> = [];
			for (key => fn in signatures) {
				sigKeys.push(key);
				sigFns.push(fn);
			}
			var count = sigKeys.length,
				rolesOut:Array<Int> = [],
				depsOut:Array<Null<Map<String, Bool>>> = [],
				noRetOut:Array<Bool> = [],
				annotatedOut:Array<Bool> = [];
			if (requireBodies)
				for (index in 0...count)
					if (sigFns[index].body.skipped
						&& currentInference.roleOf(sigKeys[index], sigFns[index], abstracts) != 0)
						throw new compiler.syntax.AstBody.BodyRequired(sigKeys[index], sigFns[index].span.file.path);
			rolesOut.resize(count);
			depsOut.resize(count);
			noRetOut.resize(count);
			annotatedOut.resize(count);
			var threads = count >= 64 ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
			if (threads > 1)
				compiler.core.Parallel.forEachWith(count, threads, () -> 0, (index, _) -> {
					var key = sigKeys[index],
						fn = sigFns[index],
						owner = compiler.core.QualifiedName.parent(key),
						annotated = PurityAnnotations.hasPureAnnotationOf(fn, owner, classes),
						role = annotated || PurityAnnotations.isPureByName(key)
							? 0 : currentInference.roleOfWithOwner(key, fn, abstracts, owner, true);
					rolesOut[index] = role;
					depsOut[index] = role != 0 ? currentInference.dependenciesOfWithOwner(fn, key, owner) : null;
					noRetOut[index] = NoReturnDeclarations.has(fn);
					annotatedOut[index] = annotated;
				});
			else
				for (index in 0...count) {
					var key = sigKeys[index],
						fn = sigFns[index],
						owner = compiler.core.QualifiedName.parent(key),
						annotated = PurityAnnotations.hasPureAnnotationOf(fn, owner, classes),
						role = annotated || PurityAnnotations.isPureByName(key)
							? 0 : currentInference.roleOfWithOwner(key, fn, abstracts, owner, true);
					rolesOut[index] = role;
					depsOut[index] = role != 0 ? currentInference.dependenciesOfWithOwner(fn, key, owner) : null;
					noRetOut[index] = NoReturnDeclarations.has(fn);
					annotatedOut[index] = annotated;
				}
			for (index in 0...count) {
				var key = sigKeys[index];
				if (noRetOut[index])
					workNoReturn.set(key, true);
				if (annotatedOut[index])
					workAnnotatedPure.set(key, true);
				var role = rolesOut[index];
				if (role != 0) {
					var id = nodeOf(key);
					roles[id] = role;
					entries[id] = node(depsOut[index]);
					attach(id);
				}
			}
			for (name => declaration in classes) {
				var fn = signatures.get(name + ".new");
				var role = currentInference.freshConstructorKey(name) == null || (fn != null && fn.isExtern == true)
					? 0 : FRESH;
				if (role != 0) {
					var id = nodeOf(PurityInference.constructorFact(name));
					roles[id] = role;
					entries[id] = node(currentInference.constructionDependencies(name, declaration, fn));
					attach(id);
				}
			}
		} else if (!walkedColdInParallel(currentInference, owners, derived)) {
			var useStore = unique;
			var derivedSet:Null<Map<String, Bool>> = useStore && derivedMethods.length > 0
				? [for (method in derivedMethods) method => true] : null;
			var liveNodes:Map<String, Bool> = [];
			for (key => fn in signatures) {
				if (NoReturnDeclarations.has(fn))
					workNoReturn.set(key, true);
				if (PurityAnnotations.hasPureAnnotation(key, signatures, classes))
					workAnnotatedPure.set(key, true);
				if (useStore && (derivedSet == null || !derivedSet.exists(key))) {
					var role = currentInference.roleOf(key, fn, abstracts);
					if (role == 0)
						continue;
					var kept = stored.nodeByName(key);
					if (kept != null && kept.role == role
						&& facts.currentResultSince(kept, kept.revision)) {
						var module = owners.get(key) ?? "";
						if (kept.module != module)
							stored.setNode(key, role, module, kept);
						installRestoredNode(key, role, kept);
						liveNodes.set(key, true);
						workReused++;
						continue;
					}
				}
				walkFunction(key, owners, null, false, useStore);
				if (useStore) {
					var id = ids.get(key);
					if (id != null && roles[id] != 0)
						liveNodes.set(key, true);
				}
			}
			for (name in classes.keys()) {
				if (useStore && !derived.exists(name)) {
					var fn = signatures.get(name + ".new");
					var role = currentInference.freshConstructorKey(name) == null || (fn != null && fn.isExtern == true)
						? 0 : FRESH;
					if (role == 0)
						continue;
					var ctorKey = PurityInference.constructorFact(name);
					var kept = stored.nodeByName(ctorKey);
					if (kept != null && kept.role == role
						&& facts.currentResultSince(kept, kept.revision)) {
						var module = owners.get(name + ".new") ?? "";
						if (kept.module != module)
							stored.setNode(ctorKey, role, module, kept);
						installRestoredNode(ctorKey, role, kept);
						liveNodes.set(ctorKey, true);
						workReused++;
						continue;
					}
				}
				walkConstruction(name, owners, null, false, useStore);
				if (useStore) {
					var ctorKey = PurityInference.constructorFact(name);
					var id = ids.get(ctorKey);
					if (id != null && roles[id] != 0)
						liveNodes.set(ctorKey, true);
				}
			}
			// Remove any persisted/previous nodes that are no longer part of the program.
			for (storedId in 0...stored.resultLimit)
				if (stored.nodeAt(storedId) != null && !liveNodes.exists(stored.nameOf(storedId)))
					stored.write(storedId, null);
		}
		updateSets(null);
		receivers(null, null);
		publish(settle(null), null);
		// Local walks still need the inference tables. Only reuse verification inspects the solved graph.
		if (!keepNodes && !facts.database.checkReuse)
			resetGraph();
		if (moves) {
			// What the program no longer declares keeps the answer it had, as `update` keeps it.
			facts.forEach(FactAspect.Purity, (id, name) -> {
				var was = previousPure.exists(name) || previousOutsidePure.exists(name) || wasAnnotated(name);
				if (was == answerOf(name))
					return;
				if (!declares(name))
					workOutsidePure.set(name, true);
				else
					facts.changed(id);
			});
			facts.forEach(FactAspect.NoReturn, (id, name) -> {
				var was = previousNoReturn.exists(name) || previousOutsideNoReturn.exists(name);
				if (was == workNoReturn.exists(name))
					return;
				if (!declares(name))
					workOutsideNoReturn.set(name, true);
				else
					facts.changed(id);
			});
		}
		var nextVersion = ++versionCounter;
		cacheVersion = nextVersion;
		answersKind.write(0, new PurityAnswers(workPure, workNoReturn, workOutsidePure, workOutsideNoReturn,
			workAnnotatedPure, false, null, workWalked, workReused, nextSolvedAt, nextVersion));
		clearWork();
	}

	/**
	 * `solveAnew` for a session's first build, which has no stored node to reuse: the walks are drafted on several threads, then
	 * recorded and stored one at a time in the order `solveAnew` walks them, so that facts and nodes get the same ids. Returns
	 * false, having done nothing, when there is a stored node or too little to share out.
	 */
	function walkedColdInParallel(currentInference:PurityInference, owners:Map<String, String>,
			derived:Map<String, AstClass>):Bool {
		if (stored.hasNodes())
			return false;
		var keys:Array<String> = [],
			fns:Array<AstFunction> = [];
		for (key => fn in signatures) {
			keys.push(key);
			fns.push(fn);
		}
		var threads = keys.length >= 64 ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
		if (threads <= 1)
			return false;
		var classNames = [for (name in classes.keys()) name],
			functionCount = keys.length,
			count = functionCount + classNames.length,
			rolesOut:Array<Int> = [],
			drafts:Array<Null<PurityDraft>> = [],
			noRetOut:Array<Bool> = [],
			annotatedOut:Array<Bool> = [];
		if (requireBodies)
			for (index in 0...functionCount)
				if (fns[index].body.skipped && currentInference.roleOf(keys[index], fns[index], abstracts) != 0)
					throw new compiler.syntax.AstBody.BodyRequired(keys[index], fns[index].span.file.path);
		rolesOut.resize(count);
		drafts.resize(count);
		noRetOut.resize(functionCount);
		annotatedOut.resize(functionCount);
		compiler.core.Parallel.forEachWith(count, threads, () -> currentInference.forWorker(), (index, worker) -> {
			if (index < functionCount) {
				var key = keys[index],
					fn = fns[index],
					owner = compiler.core.QualifiedName.parent(key),
					annotated = PurityAnnotations.hasPureAnnotationOf(fn, owner, classes),
					role = annotated || PurityAnnotations.isPureByName(key)
						? 0 : worker.roleOfWithOwner(key, fn, abstracts, owner, true);
				rolesOut[index] = role;
				noRetOut[index] = NoReturnDeclarations.has(fn);
				annotatedOut[index] = annotated;
				drafts[index] = role == 0 ? null : worker.draft(() -> worker.dependenciesOfWithOwner(fn, key, owner));
			} else {
				var name = classNames[index - functionCount],
					fn = signatures.get(name + ".new");
				final declaration = classes.get(name);
				var role = declaration == null || worker.freshConstructorKey(name) == null
					|| (fn != null && fn.isExtern == true) ? 0 : FRESH;
				rolesOut[index] = role;
				drafts[index] = declaration == null || role == 0
					? null : worker.draft(() -> worker.constructionDependencies(name, declaration, fn));
			}
		});
		for (index in 0...functionCount) {
			var key = keys[index];
			if (noRetOut[index])
				workNoReturn.set(key, true);
			if (annotatedOut[index])
				workAnnotatedPure.set(key, true);
			final draft = drafts[index];
			if (draft != null)
				setNode(key, rolesOut[index], ownReads(key, fns[index]), () -> currentInference.replay(draft),
					owners.get(key), null, true, unique);
		}
		for (index in functionCount...count) {
			final draft = drafts[index];
			var name = classNames[index - functionCount];
			if (draft != null)
				setNode(PurityInference.constructorFact(name), rolesOut[index], constructionReads(name),
					() -> currentInference.replay(draft), owners.get(name + ".new"), null, true, unique);
		}
		return true;
	}

	/**
	 * Whether the program declares what answer `name` is of: a function, the receiver of a value method
	 * (`ReceiverMutationInference.PREFIX`), or a class's construction (`PurityInference.constructorFact`).
	 */
	function declares(name:String):Bool {
		if (name.startsWith(ReceiverMutationInference.PREFIX))
			return signatures.exists(name.removePrefix(ReceiverMutationInference.PREFIX));
		var construction = PurityInference.constructorFact("");
		if (name.startsWith(construction))
			return classes.exists(name.removePrefix(construction));
		return signatures.exists(name);
	}

	/** Holds `fn` under `key`, noting a name held twice. */
	function claim(key:String, fn:AstFunction):Void {
		if (signatures.exists(key))
			unique = false;
		signatures.set(key, fn);
	}

	/**
	 * Calls `key` with the signature table's key of each function `contribution` declares: a class's methods as the class is held
	 * (with its made methods) when `held`, as contributed otherwise.
	 */
	function eachKey(contribution:Contribution, held:Bool, key:(String) -> Bool):Void {
		for (decl in contribution.interfaces)
			for (method in decl.methods)
				key(decl.name + "." + method.name);
		for (decl in contribution.classes) {
			var holding = held ? classes.get(decl.name) : null;
			for (method in (holding ?? decl).methods)
				key(decl.name + "." + method.name);
		}
		for (decl in contribution.abstracts)
			for (method in decl.methods)
				key(decl.name + "." + method.name);
		for (fn in contribution.functions)
			key(fn.name);
	}

	/** Calls `type` with the name of each type `contribution` declares. */
	static function eachType(contribution:Contribution, type:(String) -> Void):Void {
		for (decl in contribution.aliases)
			type(decl.name);
		for (decl in contribution.enums)
			type(decl.name);
		for (decl in contribution.abstracts)
			type(decl.name);
		for (decl in contribution.interfaces)
			type(decl.name);
		for (decl in contribution.classes)
			type(decl.name);
	}

	/** Drops what module `module` contributed. */
	function forget(module:String):Void {
		var contribution = contributed.get(module);
		if (contribution == null)
			return;
		contributed.remove(module);
		eachKey(contribution, true, key -> signatures.remove(key));
		for (decl in contribution.classes) {
			classes.remove(decl.name);
			derivedClasses.remove(decl.name);
		}
		for (decl in contribution.interfaces)
			interfaces.remove(decl.name);
		for (decl in contribution.abstracts)
			abstracts.remove(decl.name);
		for (decl in contribution.enums)
			enums.remove(decl.name);
		for (decl in contribution.aliases)
			aliases.remove(decl.name);
	}

	/** Holds what module `module` contributes (`canonical`), its classes as `derived` gives them where it does. */
	function add(module:String, canonical:CanonicalModule, derived:Map<String, AstClass>):Void {
		var contribution = new Contribution(canonical);
		contributed.set(module, contribution);
		for (decl in contribution.aliases)
			aliases.set(decl.name, decl);
		for (decl in contribution.enums)
			enums.set(decl.name, decl);
		for (decl in contribution.interfaces) {
			interfaces.set(decl.name, decl);
			for (method in decl.methods)
				signatures.set(decl.name + "." + method.name, method);
		}
		for (decl in contribution.classes) {
			var made = derived.get(decl.name);
			hold(decl.name, made ?? decl, made != null);
		}
		for (decl in contribution.abstracts) {
			abstracts.set(decl.name, decl);
			for (method in decl.methods)
				signatures.set(decl.name + "." + method.name,
					SemanticProgram.withOwnerTypeParameters(method, decl.typeParameters));
		}
		for (fn in contribution.functions)
			signatures.set(fn.name, fn);
	}

	/** Holds class `declaration` under its name, with its methods, in place of the one held; `made` when given made methods. */
	function hold(name:String, declaration:Null<AstClass>, made:Bool):Void {
		var held = classes.get(name);
		if (held != null)
			for (method in held.methods)
				signatures.remove(name + "." + method.name);
		derivedClasses.remove(name);
		if (declaration == null) {
			classes.remove(name);
			return;
		}
		classes.set(name, declaration);
		for (method in declaration.methods)
			signatures.set(name + "." + method.name, method);
		if (made)
			derivedClasses.set(name, true);
	}

	/** The class `name` as its module contributed it, without methods made from other declarations. */
	function contributedClass(name:String, owners:Map<String, String>):Null<AstClass> {
		var module = owners.get(name + ".new"), contribution = module == null ? null : contributed.get(module);
		if (contribution != null)
			for (decl in contribution.classes)
				if (decl.name == name)
					return decl;
		return null;
	}

	/** Whether two versions of a class declare the same methods, each copy of an interface's default taken from the same one. */
	static function sameMethods(left:Null<AstClass>, right:AstClass):Bool {
		if (left == null || left.methods.length != right.methods.length)
			return false;
		for (index in 0...left.methods.length)
			if (left.methods[index].name != right.methods[index].name
				|| defaultBody(left.methods[index]) != defaultBody(right.methods[index]))
				return false;
		return true;
	}

	/** Whether class `name` extends, directly or not, a class in `bases`. */
	function extendsAny(name:String, bases:Map<String, Bool>):Bool {
		var seen:Map<String, Bool> = [], current = classes.get(name);
		while (current != null && current.base != null) {
			var base = switch current.base {
				case NamedType(baseName), AppliedType(baseName, _): baseName;
				default: null;
			};
			if (base == null || seen.exists(base))
				return false;
			if (bases.exists(base))
				return true;
			seen.set(base, true);
			current = classes.get(base);
		}
		return false;
	}

	function newInference():PurityInference
		return PurityInference.create(signatures, classes, enums, this);

	/** Declaration indexes for local walks. A restart can supply these before any ASTs are loaded. */
	public function currentTables():Null<PurityTables> {
		var current = answersKind.value(0);
		if (current != null && current.restoredAnswers)
			return current.restoredTables;
		if (current == null || current.version != cacheVersion
			|| (inference == null && !contributed.iterator().hasNext()))
			return null;
		var currentInference = inference;
		if (currentInference == null) {
			currentInference = newInference();
			inference = currentInference;
		}
		return currentInference.indexes();
	}

	public function isAnnotatedPure(name:String):Bool
		return PurityAnnotations.isDeclaredPure(name, signatures, classes);

	public function isTypeName(name:String):Bool
		return PurityAnnotations.isTypeName(name, classes, interfaces, enums, abstracts);

	/** The answer a typed body reads for `name` (`TypingSession.isPureCall`). */
	function answerOf(name:String):Bool
		return workPure.exists(name) || isAnnotatedPure(name);

	function noReturnOf(name:String):Bool {
		var fn = signatures.get(name);
		return fn != null && NoReturnDeclarations.has(fn);
	}

	/** Keeps `name`'s answer as it is now, the first time it is asked to. */
	function remember(before:Null<Map<String, Bool>>, name:String):Void
		if (before != null && !before.exists(name))
			before.set(name, answerOf(name) || workOutsidePure.exists(name));

	function nodeOf(name:String):Int {
		var id = ids.get(name);
		if (id == null) {
			id = this.names.length;
			ids.set(name, id);
			this.names.push(name);
			roles.push(0);
			entries.push(null);
			nodePure.push(false);
		}
		return id;
	}

	/** Installs a persisted `StoredPurity` node directly into the fixpoint graph without re-walking its AST body. */
	function installRestoredNode(name:String, role:Int, entry:PurityDependencyEntry):Void {
		var id = nodeOf(name);
		roles[id] = role;
		entries[id] = entry;
		attach(id);
	}

	function requireInference():PurityInference {
		var current = inference;
		if (current == null)
			throw new compiler.core.InternalError("ProgramPurity inference not initialized");
		return current;
	}

	/** Walks function `key` again where what it is taken for or what its walk read changed, or always (`force`). */
	function walkFunction(key:String, owners:Map<String, String>, nodesChanged:Null<Map<String, Bool>>,
			force:Bool, recordInStore:Bool):Void {
		var currentInference = requireInference();
		var fn = signatures.get(key);
		if (fn == null) {
			setNode(key, 0, [FactAspect.Signature, key, FactAspect.Body, key], () -> null, owners.get(key),
				nodesChanged, force, recordInStore);
			return;
		}
		final signature = fn;
		var role = currentInference.roleOf(key, signature, abstracts), body = defaultBody(signature) ?? key;
		// What was found over another body, which need not have changed, says nothing of this one: a copy of an interface's default
		// is of another interface's now, or the class declares the method itself.
		setNode(key, role, ownReads(key, signature), () -> {
			if (requireBodies && signature.body.skipped)
				throw new compiler.syntax.AstBody.BodyRequired(key, signature.span.file.path);
			return currentInference.dependenciesOf(signature, key);
		}, owners.get(key), nodesChanged, force || !walkedOver(key, body), recordInStore);
	}

	/**
	 * The facts a walk of function `key` reads of its own, as `PurityInference.record` takes them. A body the parse skipped
	 * (`AstBody.skipped`) is not read, so what its placeholder gives was found over no body (`walkedOver`), and the next walk of
	 * the key makes it again.
	 */
	static function ownReads(key:String, fn:AstFunction):Array<Dynamic>
		return fn.body.skipped ? [FactAspect.Signature, key] : [
			FactAspect.Signature,
			key,
			FactAspect.Body,
			defaultBody(fn) ?? key
		];

	/** Whether what is held of function `key` was found over the body of `body`. */
	function walkedOver(key:String, body:String):Bool {
		var id = ids.get(key), entry = id == null ? null : entries[id], fact = facts.existing(FactAspect.Body, body);
		return entry != null && fact >= 0
			&& entry.containsRead(QueryRead.of(facts.index, fact));
	}

	/** The interface's method (`Interface.method`) whose body `fn` is a copy of (`InterfaceDefaults`); null for one with its own. */
	static function defaultBody(fn:AstFunction):Null<String> {
		var copied = fn.interfaceDefault;
		return copied == null ? null : copied.owner + "." + fn.name;
	}

	/** Whether a method of `declaration` is a copy of an interface's default whose body is in `changed`. */
	function copiesChangedDefault(declaration:AstClass, changed:Map<Int, Bool>):Bool {
		for (method in declaration.methods) {
			var body = defaultBody(method);
			if (body != null && changed.exists(facts.existing(FactAspect.Body, body)))
				return true;
		}
		return false;
	}

	/** The facts a walk of the construction of class `name` reads of its own, as `PurityInference.record` takes them. */
	static function constructionReads(name:String):Array<Dynamic>
		return [
			FactAspect.Shape,
			name,
			FactAspect.Members,
			name,
			FactAspect.Signature,
			name + ".new",
			FactAspect.Body,
			name + ".new"
		];

	/** Walks the construction of class `name` again where it changed, or always (`force`). */
	function walkConstruction(name:String, owners:Map<String, String>, nodesChanged:Null<Map<String, Bool>>,
			force:Bool, recordInStore:Bool):Void {
		var currentInference = requireInference();
		var declaration = classes.get(name), fn = signatures.get(name + ".new");
		var own = constructionReads(name);
		if (declaration == null) {
			setNode(PurityInference.constructorFact(name), 0, own, () -> null, owners.get(name + ".new"), nodesChanged,
				force, recordInStore);
			return;
		}
		final classDecl = declaration;
		var role = currentInference.freshConstructorKey(name) == null || (fn != null && fn.isExtern == true)
			? 0 : FRESH;
		setNode(PurityInference.constructorFact(name), role, own,
			() -> currentInference.constructionDependencies(name, classDecl, fn), owners.get(name + ".new"),
			nodesChanged, force, recordInStore);
	}

	/**
	 * Gives node `name` role `role`, walking it (`compute`, its own facts `own`) when it is new, its role changed, what its walk read
	 * changed, or `force`; a node whose role or dependencies changed is put in `nodesChanged`.
	 */
	function setNode(name:String, role:Int, own:Array<Dynamic>, compute:() -> Null<Map<String, Bool>>,
			module:Null<String>, nodesChanged:Null<Map<String, Bool>>, force:Bool, recordInStore:Bool):Void {
		var id = ids.get(name);
		if (role == 0) {
			if (id != null && roles[id] != 0) {
				detach(id);
				roles[id] = 0;
				entries[id] = null;
				if (recordInStore)
					stored.removeNode(name);
				if (nodesChanged != null)
					nodesChanged.set(name, true);
			}
			return;
		}
		if (id == null)
			id = nodeOf(name);
		var entry = entries[id];
		if (!force && roles[id] == role && entry != null && facts.currentResultSince(entry, entry.revision))
			return;
		workWalked++;
		var found = requireInference().record(facts, own, compute);
		if (recordInStore) {
			var storedId = stored.setNode(name, role, module, found);
			var storedRecord = stored.nodeAt(storedId);
			if (storedRecord != null)
				found = storedRecord;
		}
		var same = roles[id] == role && entry != null && PurityDependencyEntry.sameDependencies(entry.dependencies,
			found.dependencies);
		if (!same)
			detach(id);
		roles[id] = role;
		entries[id] = found;
		if (!same) {
			attach(id);
			if (nodesChanged != null)
				nodesChanged.set(name, true);
		}
	}

	function attach(id:Int):Void {
		var entry = entries[id], needs = entry == null ? null : entry.dependencies;
		if (needs != null)
			for (dependency in needs) {
				var list = dependents.get(dependency);
				if (list == null)
					dependents.set(dependency, list = []);
				list.push(id);
			}
	}

	function detach(id:Int):Void {
		var entry = entries[id];
		if (entry != null && entry.dependencies != null)
			for (dependency in entry.dependencies) {
				var list = dependents.get(dependency);
				if (list != null)
					list.remove(id);
			}
	}

	/** Makes the set nodes (`PurityInference.SETS`) depend on the functions there are in each now, of `nodesChanged` (every node when null). */
	function updateSets(nodesChanged:Null<Map<String, Bool>>):Void {
		var moved = [for (_ in PurityInference.SETS) nodesChanged == null];
		var changedNames:Iterator<String> = nodesChanged == null ? names.iterator() : nodesChanged.keys();
		for (name in changedNames) {
			var id = ids.get(name), role = id == null ? 0 : roles[id];
			for (index in 0...sets.length) {
				var members = sets[index], member = role & PurityInference.SETS[index].role != 0;
				if (member != members.exists(name)) {
					moved[index] = true;
					member ? members.set(name, true) : members.remove(name);
				}
			}
		}
		for (index in 0...sets.length)
			if (moved[index] || !ids.exists(PurityInference.SETS[index].name))
				setSet(PurityInference.SETS[index].name, sets[index], nodesChanged);
	}

	function setSet(name:String, members:Map<String, Bool>, nodesChanged:Null<Map<String, Bool>>):Void {
		var id = nodeOf(name);
		detach(id);
		roles[id] = SET;
		entries[id] = new PurityDependencyEntry(facts.revision, [], [for (member in members.keys()) member]);
		attach(id);
		if (nodesChanged != null)
			nodesChanged.set(name, true);
	}

	/** Whether `name` is pure as a dependency: a node in the fixpoint, or else by annotation. */
	inline function valueOf(name:String):Bool {
		var id = ids.get(name);
		var restored = restoredNames;
		return id != null && roles[id] != 0 ? nodePure[id] : restored != null ? restored.isAnnotatedPure(name)
			: isAnnotatedPure(name);
	}

	/**
	 * Settles the greatest fixpoint again after the nodes and names in `changed` changed, from the one before, or from nothing when
	 * null; returns the nodes whose answer moved, with each one's answer before.
	 */
	function settle(changed:Null<Map<String, Bool>>):Map<Int, Bool> {
		var was:Map<Int, Bool> = [], work:Array<Int> = [];
		if (changed == null) {
			// From nothing: every node is pure until it is found impure.
			for (id in 0...names.length)
				if (roles[id] != 0) {
					nodePure[id] = true;
					work.push(id);
				}
			propagate(work, null);
			return was;
		}
		var region:Array<Int> = [], inRegion:Map<Int, Bool> = [];
		// The nodes that can become pure: those that reach a change through impure nodes.
		var queue = [for (name in changed.keys()) name], index = 0;
		for (name in queue) {
			var id = ids.get(name);
			if (id != null && roles[id] != 0 && !inRegion.exists(id)) {
				inRegion.set(id, true);
				region.push(id);
			}
		}
		while (index < queue.length) {
			var list = dependents.get(queue[index++]);
			if (list != null)
				for (id in list)
					if (!inRegion.exists(id) && !nodePure[id]) {
						inRegion.set(id, true);
						region.push(id);
						queue.push(names[id]);
					}
		}
		for (id in region) {
			was.set(id, nodePure[id]);
			nodePure[id] = true;
			work.push(id);
		}
		// What else may be impure now: the dependents of a changed name that is no node, or no longer one.
		for (name in changed.keys()) {
			var id = ids.get(name);
			if (id == null || roles[id] == 0) {
				if (id != null && !was.exists(id)) {
					was.set(id, nodePure[id]);
					nodePure[id] = false;
				}
				var list = dependents.get(name);
				if (list != null)
					for (dependent in list)
						work.push(dependent);
			}
		}
		propagate(work, was);
		for (id in [for (k in was.keys()) k])
			if (was.get(id) == nodePure[id] && !changed.exists(names[id]))
				was.remove(id);
		return was;
	}

	/**
	 * Makes impure each node of `work` with a dependency that is impure, and each pure node depending on one made impure, keeping
	 * in `was` that it was pure.
	 */
	function propagate(work:Array<Int>, was:Null<Map<Int, Bool>>):Void {
		while (work.length > 0) {
			var id:Int = work.pop() ?? 0;
			var entry = entries[id];
			if (roles[id] == 0 || !nodePure[id] || entry == null)
				continue;
			var needs = entry.dependencies, impure = needs == null;
			if (needs != null)
				for (dependency in needs)
					if (!valueOf(dependency)) {
						impure = true;
						break;
					}
			if (!impure)
				continue;
			if (was != null && !was.exists(id))
				was.set(id, true);
			nodePure[id] = false;
			var list = dependents.get(names[id]);
			if (list != null)
				for (dependent in list)
					if (nodePure[dependent])
						work.push(dependent);
		}
	}

	/** Whether node `id`'s answer is published: a function's or a construction's, or an operator set's. */
	inline function published(id:Int):Bool
		return roles[id] & (PurityInference.CANDIDATE | FRESH) != 0
			|| (roles[id] & SET != 0 && PurityInference.publishesSet(names[id]));

	/** What is published of node `id`: any expression of a function may run a conversion, so its answer needs theirs. */
	inline function answers(id:Int, conversionsPure:Bool):Bool
		return nodePure[id] && (conversionsPure || roles[id] & SET != 0);

	/** Calls `each` with the answer of each node of the settled fixpoint that is published (`publish`). */
	function eachPublished(each:(name:String, answer:Bool) -> Void):Void {
		var conversions = ids.get(PurityInference.CONVERSIONS),
			conversionsPure = conversions != null && nodePure[conversions];
		for (id in 0...names.length)
			if (published(id))
				each(names[id], answers(id, conversionsPure));
	}

	/**
	 * Publishes the answers of the nodes in `moved` (every node when the conversions' answer moved), keeping in `before` each
	 * published answer as it was.
	 */
	function publish(moved:Map<Int, Bool>, before:Null<Map<String, Bool>>):Void {
		var conversions = ids.get(PurityInference.CONVERSIONS)
			?? throw new compiler.core.InternalError("The conversions node has no id"),
			conversionsPure = nodePure[conversions];
		var every = before == null || moved.exists(conversions);
		var nodes = every ? [for (id in 0...names.length) id] : [for (id in moved.keys()) id];
		for (id in nodes) {
			var name = names[id],
				answer = published(id) && answers(id, conversionsPure);
			if (answer == workPure.exists(name))
				continue;
			remember(before, name);
			setWorkPure(name, answer);
		}
	}

	/**
	 * Decides again which methods write nothing of their value-class receiver, of `names` (every method of a value class when
	 * null, as after a typedef or abstract changed, which decide what a field holds).
	 */
	function receivers(names:Null<Map<String, Bool>>, before:Null<Map<String, Bool>>):Void {
		var keys = names == null ? [
			for (name => declaration in classes)
				if (PurityInference.isValueClass(declaration))
				for (method in declaration.methods)
				name + "." + method.name
		] : [for (name in names.keys()) name];
		if (names == null)
			for (key in workPure.keys())
				if (key.startsWith(ReceiverMutationInference.PREFIX))
					keys.push(key.removePrefix(ReceiverMutationInference.PREFIX));
		for (name in keys) {
			var fn = signatures.get(name), key = ReceiverMutationInference.PREFIX + name;
			var answer = fn != null && PurityInference.readOnlyReceiver(name, fn, classes, abstracts, aliases);
			if (answer == workPure.exists(key))
				continue;
			remember(before, key);
			setWorkPure(key, answer);
		}
	}

	/**
	 * `--check-reuse`: the answers and what each node was found to depend on are what `PurityInference.infer` finds over
	 * `signatures` and the rest, the tables made anew from the program.
	 */
	public function check(signatures:Map<String, AstFunction>, classes:Map<String, AstClass>,
			interfaces:Map<String, AstInterface>, enums:Map<String, AstEnum>, abstracts:Map<String, AstAbstract>,
			aliases:Map<String, AstTypeAlias>, keepNodes:Bool):Void {
		var found:Map<String, Null<Map<String, Bool>>> = [];
		var fresh = PurityInference.infer(signatures, classes, abstracts, aliases, enums,
			new DeclaredPurityNames(signatures, classes, interfaces, enums, abstracts), found);
		function fail(message:String):Void
			throw new compiler.core.InternalError("--check-reuse: purity kept across builds " + message);
		var currentPure = pure, currentNoReturn = noReturn;
		for (name in currentPure.keys())
			if (!fresh.exists(name))
				fail('makes $name pure, which inference anew leaves impure');
		for (name in fresh.keys())
			if (!currentPure.exists(name))
				fail('leaves $name impure, which inference anew makes pure');
		var freshNoReturn = NoReturnDeclarations.declared(signatures);
		for (name in currentNoReturn.keys())
			if (!freshNoReturn.exists(name))
				fail('says $name never returns');
		for (name in freshNoReturn.keys())
			if (!currentNoReturn.exists(name))
				fail('misses that $name never returns');
		for (name => needs in found) {
			var id = ids.get(name), entry = id == null ? null : entries[id];
			if (id == null || entry == null || roles[id] & SET != 0)
				fail('has no node for $name');
			else if (!PurityDependencyEntry.sameDependencies(entry.dependencies, PurityDependencyEntry.listed(needs)))
				fail('takes $name to depend on other functions than inference anew');
		}
		for (id in 0...names.length)
			if (roles[id] != 0 && roles[id] & SET == 0 && !found.exists(names[id]))
				fail('has a node for ${names[id]}, which inference anew does not walk');
		// What `StoredPurity` holds in `QueryDatabase` matches the live fixpoint graph.
		if (keepNodes && unique) {
			var expected:Map<String, Bool> = [];
			for (id in 0...names.length) {
				var role = roles[id], entry = entries[id];
				if (role == 0 || role & SET != 0 || entry == null)
					continue;
				var name = names[id];
				expected.set(name, true);
				var rec = stored.nodeByName(name);
				if (rec == null || rec.role != role
					|| !PurityDependencyEntry.sameDependencies(rec.dependencies, entry.dependencies))
					fail('stores other node for $name than it has');
			}
			for (storedId in 0...stored.resultLimit) {
				if (stored.nodeAt(storedId) != null && !expected.exists(stored.nameOf(storedId)))
					fail('stores extra node ${stored.nameOf(storedId)}');
			}
		}
	}
}

/** `PurityInference.PurityNames` of a set of declarations, as `ProgramPurity`'s are of those it keeps. */
private class DeclaredPurityNames implements compiler.types.analysis.PurityInference.PurityNames {
	final signatures:Map<String, AstFunction>;
	final classes:Map<String, AstClass>;
	final interfaces:Map<String, AstInterface>;
	final enums:Map<String, AstEnum>;
	final abstracts:Map<String, AstAbstract>;

	public function new(signatures:Map<String, AstFunction>, classes:Map<String, AstClass>,
			interfaces:Map<String, AstInterface>,
			enums:Map<String, AstEnum>, abstracts:Map<String, AstAbstract>) {
		this.signatures = signatures;
		this.classes = classes;
		this.interfaces = interfaces;
		this.enums = enums;
		this.abstracts = abstracts;
	}

	public function isAnnotatedPure(name:String):Bool
		return PurityAnnotations.isDeclaredPure(name, signatures, classes);

	public function isTypeName(name:String):Bool
		return PurityAnnotations.isTypeName(name, classes, interfaces, enums, abstracts);
}
