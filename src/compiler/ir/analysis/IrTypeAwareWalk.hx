package compiler.ir.analysis;

import compiler.core.Provides.ProviderOperation;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrProviders;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.TypeKey;
import compiler.ir.analysis.IrEdges.IrEdgeGivers;
import compiler.ir.analysis.IrEdges.IrEdgeKind;
import compiler.ir.analysis.IrReachability.IrConstructed;
import compiler.ir.analysis.PreparedEdges;
import compiler.ir.passes.enums.IrEnumDynamicDispatch;
import compiler.ir.reuse.IrStageMemos.IrWalkKey;
import compiler.ir.reuse.IrWalkMemo.IrWalkGrowth;

/** What a walk starts from: function names that are reached whatever calls them, and types that exist from the start. */
typedef IrWalkRoots = {
	/** The entry of the build kind, static initializers, `@:keep` / `@:expose` functions, native callbacks and live-host entries. */
	final functions:Array<String>;

	/** The ids (`IrTypeIds`) of types that exist without any reached function creating them (reflected native types). */
	final types:Array<Int>;
}

/** The outcome of one walk. The program is never changed. */
typedef IrWalkResult = {
	/** Symbol ids of the functions reached. */
	final reached:compiler.core.Symbol.SymbolMap<Bool>;

	/** Names of the classes that can exist at run time (the coarse set: see `IrTypeAwareWalk`). */
	final createdClasses:Map<String, Bool>;

	/** Typed operations the reached code asks for, as `operation\nTypeKey` rows (what a provider table must answer). */
	final demanded:Map<String, Bool>;

	/** Reached typed operations with no provider row, one text each (only when the walk is asked to require providers). */
	final missingProviders:Array<String>;

	/** How many reached functions are provider rows. */
	final providersReached:Int;

	/**
	 * Methods a reached call names on a class whose own implementation nothing reaches (a base class nothing constructs): the class table keeps the
	 * entry the verifier resolves the call against, and the body is not needed. Not in `reached`.
	 */
	final declarationOnly:compiler.core.Symbol.SymbolMap<Bool>;

	/** Symbol ids of the natives (`IrNative` and `IrCNative`) that reached code calls or takes as a closure. */
	final calledNatives:compiler.core.Symbol.SymbolMap<Bool>;

	/** Symbol ids of the static fields reached code reads. */
	final readGlobals:compiler.core.Symbol.SymbolMap<Bool>;
}

/**
 * Functions that code generated after the walk will call for a created class, when one of the natives that is replaced by such code is
 * called: the typed form of a dependency that has no call edge yet (a reflection copy of an observable class).
 */
typedef IrClassDependencies = {
	/** The `IrNative.symbol`s that generated code replaces: when reached code calls one, the generated code's dependencies are reached for every class. */
	final symbols:Array<String>;

	/**
	 * The functions the code generated for this class, in the program with this index, calls in place of the natives with these
	 * symbols; the walk reaches those the program has. Throws when one that must exist does not, which the last argument tells.
	 */
	final of:(IrProgramIndex, IrObject, Array<String>, String -> Bool) -> Array<IrSymbol>;

	/** What `of` reads besides the program's objects and function names, as text, which a session's walk is given (`IrWalkMemo`). */
	final inputs:String;
}

/**
 * A reachability walk that knows what a class or enum can be created, and follows typed operations to provider rows (ADR 0003 section 13,
 * `docs/design/REACHABILITY_WALK.md`). It is a pure function of a program and its roots: it reads the IR and returns sets, and nothing in the
 * enum code or the passes calls it, so the roots, the created set and the used operations are all explicit.
 *
 * Edges: calls, closures; a method call reaches its implementation in every *created* subclass of the receiver's class (an interface call:
 * in every created implementor); a typed operation (`Intrinsic`) reaches the provider row of its subject; a dynamic site (a call to a native
 * such as `__dynamic_equal`) reaches the provider rows of its operation for every created type.
 *
 * `created` is deliberately coarse and only over-approximates: a type is created when a reached function constructs it (`NewObject`,
 * `MakeEnum`), converts to or from it dynamically (`ToDyn`, `SafeCast`), has it as the type of a value of a value class, passes it across a
 * called native's signature, reads it from a static field, or holds it in a field of a created class; and when a root names it. A store
 * to a static creates nothing: the value stored was made by reached code, whose own rules created its type. A type that is only mentioned by an argument type is not created. Keeping more never miscompiles.
 */
class IrTypeAwareWalk {
	/**
	 * `dynamicSites`: the native a dynamic site calls, to the provider operations it needs of every created type (default `defaultDynamicSites`).
	 * `requireProviders`: report a reached typed operation with no row (the check that holds once the producers have run).
	 * `keepCreatedClassMethods`: every method of a created class is reached, as the plain HashLink prune does today for a mentioned class
	 * (a method can be reached by name through reflection); off, only called methods are.
	 */
	public static function run(program:IrProgram, roots:IrWalkRoots, ?dynamicSites:Map<String, Array<String>>,
			requireProviders = false,
			keepCreatedClassMethods = false, ?classDependencies:IrClassDependencies):IrWalkResult
		return new IrTypeAwareWalkState(program, roots, dynamicSites == null ? defaultDynamicSites() : dynamicSites,
			requireProviders,
			keepCreatedClassMethods, classDependencies, null).run();

	/**
	 * The functions of `targets` that are referenced: named by `roots`, not only reachable, or called or closed over by a function
	 * of `functions` that is not a target, and with `transitive` by a target referenced; without it, the targets count as any
	 * other function. What a function calls and closes over is among its edges (`IrEdges`). In a session with `program`, the
	 * program of `functions`, the walk is the session's walk `key` (`IrWalkMemo`), so a build whose functions make the same calls
	 * takes its result; with `--check-reuse` a kept result is found again and compared. The result is the caller's.
	 */
	public static function referenced(key:IrWalkKey<compiler.core.Symbol.SymbolMap<Bool>>,
			program:Null<IrProgram>, functions:Array<IrFunction>,
			targets:compiler.core.Symbol.SymbolMap<IrFunction>, roots:Array<String>, transitive:Bool,
			stageMemos:Null<compiler.ir.reuse.IrStageMemos>):compiler.core.Symbol.SymbolMap<Bool> {
		var live = new compiler.core.Symbol.SymbolMap<Bool>();
		if (targets.isEmpty())
			return live;
		var memo:Null<compiler.ir.reuse.IrWalkMemo<IrEdges, compiler.core.Symbol.SymbolMap<Bool>>> = null;
		if (program != null && stageMemos != null) {
			var session:compiler.ir.reuse.IrWalkMemo<IrEdges, compiler.core.Symbol.SymbolMap<Bool>> =
				key.of(stageMemos),
				kept = session.kept(stageMemos.database, program, functions,
					[transitive ? "transitive" : ""].concat(roots),
					[], stageMemos.edgesOf);
			if (kept != null) {
				if (stageMemos.checks
					&& !sameSymbolSets(referenced(key, null, functions, targets, roots, transitive, null), kept))
					throw new compiler.core.InternalError('--check-reuse: the walk ${key.name()} reused references that differ from walking now');
				return kept.copy();
			}
			session.begin(stageMemos.database);
			stageMemos.readEdgesAhead(functions);
			memo = session;
		}
		if (memo != null)
			for (target in targets)
				memo.presence(target.name);
		var pending:Array<IrFunction> = [],
			scratch = IrEdges.scratch(),
			hits = memo == null ? targetReferences(functions, targets) : null;
		function mark(symbol:IrSymbol):Void {
			var id = symbol.symbolId(), target = targets.get(id);
			if (target != null && !live.exists(id)) {
				live.set(id, true);
				pending.push(target);
			}
		}
		for (name in roots) {
			if (memo != null)
				memo.presence(name);
			var symbol = IrSymbol.known(name);
			if (symbol != null)
				mark(symbol);
		}
		function scan(fn:IrFunction):Void {
			var walking = memo, edges = walking != null ? walking.summary(fn) : IrEdges.ofTypes(fn, scratch);
			for (index in 0...edges.length)
				if (IrEdges.references(edges.at(index)))
					mark(IrEdges.symbolOf(edges.at(index)));
		}
		for (position in 0...functions.length) {
			var fn = functions[position];
			if (!transitive || !targets.exists(fn.symbol.symbolId())) {
				if (hits == null)
					scan(fn);
				else {
					var found = hits[position];
					if (found != null)
						for (symbol in found)
							mark(symbol);
				}
			}
			else if (fn.retention != compiler.ir.IrFunction.IrRetention.Reachable)
				mark(fn.symbol);
		}
		if (!transitive)
			for (fn in functions)
				if (fn.retention != compiler.ir.IrFunction.IrRetention.Reachable)
					mark(fn.symbol);
		var index = 0;
		while (transitive && index < pending.length)
			scan(pending[index++]);
		if (memo != null && stageMemos != null)
			memo.end(stageMemos.database, live.copy());
		return live;
	}

	/** For each of `functions` the symbols of `targets` among its edges, read on the IR threads; null where there is one thread. */
	static function targetReferences(functions:Array<IrFunction>,
			targets:SymbolMap<IrFunction>):Null<Array<Null<Array<IrSymbol>>>> {
		var count = functions.length, threads = compiler.ir.pipeline.IrFunctionStages.irThreads();
		if (threads <= 1 || count < compiler.ir.pipeline.IrFunctionStages.PARALLEL_MIN_FUNCTIONS)
			return null;
		var hits:Array<Null<Array<IrSymbol>>> = [];
		hits.resize(count);
		compiler.core.Parallel.forEachWith(count, threads, IrEdges.scratch, (position, scratch) -> {
			var edges = IrEdges.ofTypes(functions[position], scratch), found:Null<Array<IrSymbol>> = null;
			for (index in 0...edges.length)
				if (IrEdges.references(edges.at(index))) {
					var symbol = IrEdges.symbolOf(edges.at(index));
					if (targets.exists(symbol.symbolId())) {
						if (found == null)
							found = [];
						found.push(symbol);
					}
				}
			hits[position] = found;
		});
		return hits;
	}

	static function sameSymbolSets(left:SymbolMap<Bool>, right:SymbolMap<Bool>):Bool {
		for (id in left.keys())
			if (!right.exists(id))
				return false;
		for (id in right.keys())
			if (!left.exists(id))
				return false;
		return true;
	}

	/** Whether `fn` references any function in `targets` via calls, static closures or instance closures. */
	public static function referencesAnyTarget(fn:IrFunction, targets:SymbolMap<Bool>):Bool {
		if (targets.isEmpty())
			return false;
		var body = fn.encodedBody();
		if (!body.mayContain(IrOpcode.Call) && !body.mayContain(IrOpcode.StaticClosure)
			&& !body.mayContain(IrOpcode.InstanceClosure))
			return false;
		for (block in 0...body.blockCount()) {
			var terminator = body.terminatorRow(block), row = body.firstRow(block);
			while (row >= 0 && row != terminator) {
				switch body.opcode(row) {
					case IrOpcode.Call | IrOpcode.StaticClosure | IrOpcode.InstanceClosure:
						if (targets.exists(body.symbol(row).symbolId()))
							return true;
					default:
				}
				row = body.nextRow(row);
			}
		}
		return false;
	}

	/**
	 * Whether `left` and `right` reference the exact same subset of `targets` via calls, static closures or
	 * instance closures (`IrEdges.references`).
	 */
	public static function sameTargetReferences(left:IrFunction, right:IrFunction,
			targets:SymbolMap<Bool>):Bool {
		if (left == right || targets.isEmpty())
			return true;
		var leftRefs:Null<SymbolMap<Bool>> = null,
			rightRefs:Null<SymbolMap<Bool>> = null;
		inline function collect(fn:IrFunction, out:Null<SymbolMap<Bool>>):Null<SymbolMap<Bool>> {
			var body = fn.encodedBody();
			if (body.mayContain(IrOpcode.Call) || body.mayContain(IrOpcode.StaticClosure)
				|| body.mayContain(IrOpcode.InstanceClosure)) {
				for (block in 0...body.blockCount()) {
					var terminator = body.terminatorRow(block), row = body.firstRow(block);
					while (row >= 0 && row != terminator) {
						switch body.opcode(row) {
							case IrOpcode.Call | IrOpcode.StaticClosure | IrOpcode.InstanceClosure:
								var sym = body.symbol(row);
								if (targets.exists(sym.symbolId())) {
									if (out == null)
										out = new SymbolMap<Bool>();
									out.set(sym.symbolId(), true);
								}
							default:
						}
						row = body.nextRow(row);
					}
				}
			}
			return out;
		}
		leftRefs = collect(left, leftRefs);
		rightRefs = collect(right, rightRefs);
		if (leftRefs == null && rightRefs == null)
			return true;
		if (leftRefs == null || rightRefs == null)
			return false;
		return sameSymbolSets(leftRefs, rightRefs);
	}

	/**
	 * `run` with the default dynamic sites and no providers required, as the session's walk `name` (`IrWalkMemo`): last build's
	 * result while the program gives the walk what it gave it last build, else walked again. With `--check-reuse` a kept result is
	 * walked again and compared. The result is the caller's to change.
	 */
	public static function runKept(key:IrWalkKey<IrWalkResult>, program:IrProgram,
			roots:IrWalkRoots, keepCreatedClassMethods:Bool,
			classDependencies:Null<IrClassDependencies>,
			stageMemos:compiler.ir.reuse.IrStageMemos,
			?stageRun:compiler.ir.pipeline.IrFunctionPass.IrStageRun):IrWalkResult {
		// The settings and what the class dependencies read besides the program, then the roots.
		var given = [
			keepCreatedClassMethods ? "keep created class methods" : "",
			classDependencies == null ? "" : classDependencies.symbols.join(" ") + "\n" + classDependencies.inputs
		].concat(roots.functions),
			memo:compiler.ir.reuse.IrWalkMemo<IrEdges, IrWalkResult> = key.of(stageMemos),
			kept = memo.kept(stageMemos.database, program, program.functions, given,
				roots.types.copy(), stageMemos.edgesOf, stageRun);
		if (kept != null) {
			if (stageMemos.checks
				&& !sameResult(run(program, roots, null, false, keepCreatedClassMethods, classDependencies), kept))
				throw new compiler.core.InternalError('--check-reuse: the walk ${key.name()} reused a result that differs from walking the program now');
			return kept;
		}
		memo.begin(stageMemos.database);
		stageMemos.readEdgesAhead(program.functions);
		var walk = new IrTypeAwareWalkState(program, roots, defaultDynamicSites(), false, keepCreatedClassMethods,
			classDependencies, memo),
			result = walk.run();
		memo.end(stageMemos.database, result, (grown, growth) -> walk.goOn(grown, growth));
		return result;
	}

	/** Codec for persisting an `IrWalkResult` in `IrWalkMemo.persistResultAs` (ADR 0025 decision 9). */
	public static function resultCodec():compiler.ir.reuse.IrStageMemos.IrResultCodec<IrWalkResult>
		return new compiler.ir.reuse.IrStageMemos.IrResultCodec<IrWalkResult>((result, _, output) -> {
			compiler.ir.reuse.IrStageMemos.IrResultCodec.writeSymbolSet(result.reached, output);
			compiler.ir.reuse.IrStageMemos.IrResultCodec.writeNameSet(result.createdClasses, output);
			compiler.ir.reuse.IrStageMemos.IrResultCodec.writeNameSet(result.demanded, output);
			output.int(result.missingProviders.length);
			for (missing in result.missingProviders)
				output.text(missing);
			output.int(result.providersReached);
			compiler.ir.reuse.IrStageMemos.IrResultCodec.writeSymbolSet(result.declarationOnly, output);
			compiler.ir.reuse.IrStageMemos.IrResultCodec.writeSymbolSet(result.calledNatives, output);
			compiler.ir.reuse.IrStageMemos.IrResultCodec.writeSymbolSet(result.readGlobals, output);
		}, (_, input) -> {
			var reached = compiler.ir.reuse.IrStageMemos.IrResultCodec.readSymbolSet(input),
				createdClasses = compiler.ir.reuse.IrStageMemos.IrResultCodec.readNameSet(input),
				demanded = compiler.ir.reuse.IrStageMemos.IrResultCodec.readNameSet(input),
				missingProviders = [for (_ in 0...input.count()) input.text()],
				providersReached = input.int(),
				declarationOnly = compiler.ir.reuse.IrStageMemos.IrResultCodec.readSymbolSet(input),
				calledNatives = compiler.ir.reuse.IrStageMemos.IrResultCodec.readSymbolSet(input),
				readGlobals = compiler.ir.reuse.IrStageMemos.IrResultCodec.readSymbolSet(input);
			{
				reached: reached,
				createdClasses: createdClasses,
				demanded: demanded,
				missingProviders: missingProviders,
				providersReached: providersReached,
				declarationOnly: declarationOnly,
				calledNatives: calledNatives,
				readGlobals: readGlobals
			};
		});

	/** Whether two walks found the same, for `--check-reuse`. */
	static function sameResult(left:IrWalkResult, right:IrWalkResult):Bool {
		return compiler.ir.IrDeclarationEquality.sameSymbolSet(left.reached, right.reached)
			&& compiler.ir.IrDeclarationEquality.sameNameSet(left.createdClasses, right.createdClasses)
			&& compiler.ir.IrDeclarationEquality.sameNameSet(left.demanded, right.demanded)
			&& compiler.ir.IrDeclarationEquality.sameSymbolSet(left.declarationOnly, right.declarationOnly)
			&& compiler.ir.IrDeclarationEquality.sameSymbolSet(left.calledNatives, right.calledNatives)
			&& compiler.ir.IrDeclarationEquality.sameSymbolSet(left.readGlobals, right.readGlobals)
			&& left.providersReached == right.providersReached
			&& left.missingProviders.join("\n") == right.missingProviders.join("\n");
	}

	/** The natives that act as dynamic sites, and the provider operations (without detail) they need of each type. */
	public static function defaultDynamicSites():Map<String, Array<String>> {
		var sites:Map<String, Array<String>> = [];
		var equality:Array<String> = [ProviderOperation.Equals, ProviderOperation.ReflectEquals];
		var test:Array<String> = [ProviderOperation.DynamicTest];
		sites.set("__dynamic_equal", equality);
		// The reflective enum dispatcher, made after the walk, compares what is not one of its enums with `__dynamic_equal`.
		sites.set(IrEnumDynamicDispatch.REFLECT, equality);
		sites.set("__std_is_of_type", test);
		sites.set("__std_is_exact_type", test);
		return sites;
	}

	/** Functions whose name says they are generated (`$...`) but whose kind says nothing: a helper no walk can place without its name. */
	public static function kindlessHelpers(program:IrProgram):Array<String> {
		var names:Array<String> = [];
		for (fn in program.functions)
			if (fn.symbol.hasFlag(compiler.ir.IrSymbol.FLAG_SYNTHETIC))
				switch fn.kind {
					case Ordinary:
						names.push(fn.name);
					default:
				}
		return names;
	}

	/**
	 * The side-by-side counts of the diagnostic: everything present, what today's walk (`IrReachability`, the plain HashLink prune) keeps,
	 * and what this walk keeps, as lines of text. Objects count the classes with a reached method.
	 */
	public static function compare(program:IrProgram, roots:IrWalkRoots,
			?dynamicSites:Map<String, Array<String>>):Array<String> {
		var today = IrReachability.withGeneratedRuntimeRoots(program, roots.functions[0], roots.functions.slice(1),
			true);
		var strict = run(program, roots, dynamicSites, false, false);
		var wide = run(program, roots, dynamicSites, false, true);
		var providersAll = 0;
		for (fn in program.functions)
			switch fn.provides {
				case Serves(_, _):
					providersAll++;
				case None:
			}
		var providersToday = 0;
		for (fn in program.functions)
			if (today.exists(fn.symbol.symbolId()))
				switch fn.provides {
					case Serves(_, _):
						providersToday++;
					case None:
				}
		return [
			'functions: all ${program.functions.length}, today ${countSymbols(today)}, type-aware ${countSymbols(wide.reached)} (called methods only: ${countSymbols(strict.reached)})',
			'objects with a reached method: all ${program.objects.length}, today ${objectsKeptSymbols(program, today)}, type-aware ${objectsKeptSymbols(program, wide.reached)} (called methods only: ${objectsKeptSymbols(program, strict.reached)})',
			'providers: all $providersAll, today $providersToday, type-aware ${wide.providersReached} (called methods only: ${strict.providersReached})',
			'created classes: ${count(wide.createdClasses)}',
			'kindless helpers: ${kindlessHelpers(program).length}'
		];
	}

	static function count(set:Map<String, Bool>):Int {
		var total = 0;
		for (_ in set.keys())
			total++;
		return total;
	}

	static function countSymbols(set:SymbolMap<Bool>):Int {
		var total = 0;
		for (_ in set.keys())
			total++;
		return total;
	}

	static function objectsKeptSymbols(program:IrProgram, reached:SymbolMap<Bool>):Int {
		var total = 0;
		for (object in program.objects) {
			var any = false;
			for (method in object.methods)
				if (reached.exists(method.functionName.symbolId()))
					any = true;
			if (any)
				total++;
		}
		return total;
	}
}

/** One dispatch the walk has met: a method called on a class or interface, re-expanded whenever a class becomes created. */
private typedef DispatchSite = {
	final typeName:String;
	final method:String;
	final isInterface:Bool;
	final candidateIds:Array<SymbolId>;

	/** Those of `candidateIds` that no expansion found created yet: the walk went to the method of each other one. */
	var waiting:Array<SymbolId>;
}

private class IrTypeAwareWalkState {
	final roots:IrWalkRoots;
	/** The dynamic sites (`IrTypeAwareWalk.run`) by the id of the native's name. */
	final dynamicSites:Map<Int, Array<SymbolId>> = [];

	final requireProviders:Bool;
	final keepCreatedClassMethods:Bool;
	final classDependencies:Null<IrClassDependencies>;
	final memo:Null<compiler.ir.reuse.IrWalkMemo<IrEdges, IrWalkResult>>;
	final dependencySymbolsDone = new SymbolMap<Bool>();

	/** The symbols in `dependencySymbolsDone`, for the classes that join later. */
	final dependencySymbols:Array<String> = [];

	/** The index of the program being walked, let go once it is: a session keeps the walk, not the program. */
	var walked:Null<IrProgramIndex>;

	var index(get, never):IrProgramIndex;

	/** The program's functions, the last of each name, for a walk outside a session (`functionOf`), by the id of their names. */
	final functions:Map<Int, IrFunction> = [];

	/** The names the walk went to that no function has. */
	final absent = new SymbolMap<Bool>();

	/** Its natives, by the id of their names (`IrSymbol`). */
	final natives:Map<Int, IrNative> = [];
	final cNatives:Map<Int, IrCNative> = [];
	/** The class each native returns an instance of, by the symbol id of its name (`IrConstructed.nativeResults`). */
	final nativeResults:Map<Int, String>;
	final staticTypes = new SymbolMap<IrType>();

	/** Operation, then the id of the type served (`IrTypeIds`), to the functions serving it. */
	final providers = new SymbolMap<Map<Int, Array<IrFunction>>>();

	/** The functions reached, by symbol id. */
	var reached = new SymbolMap<Bool>();
	/** The ids of the types created: the classes, and each enum in both its forms (`create`). */
	final created:Map<Int, Bool> = [];

	/** `created` and `createdClassIds` in the order they were made, so an expansion looks only at those made since the last one. */
	final createdOrder:Array<Int> = [];

	final createdClassOrder:Array<SymbolId> = [];

	/** How much of `createdOrder` each dynamic operation went over, and of `createdClassOrder` the text methods. */
	var operationsServed = new SymbolMap<Int>();

	var textsReached = 0;
	var exceptionsReached = 0;

	final createdClassIds = new SymbolMap<Bool>();
	final createdEnums = new SymbolMap<Bool>();

	/** The typed operations asked for, as `demanded` rows: by operation, then type id, so each row's text is written once. */
	final demandedIds = new SymbolMap<Map<Int, Bool>>();

	final missing:Array<String> = [];
	final pending:Array<IrFunction> = [];
	final sites:Array<DispatchSite> = [];

	/** The edges followed: each is followed once, whatever other functions give it. A session keeps them with the result. */
	final followed:IrEdgeGivers;

	final dynamicOperations = new SymbolMap<Bool>();
	var stringUsed:Bool = false;
	var providersReached:Int = 0;
	var calledNatives = new SymbolMap<Bool>();
	var readGlobals = new SymbolMap<Bool>();
	final boxDynamicOpId:SymbolId;
	final viewDynamicOpId:SymbolId;

	/** The edges a walk outside a session reads each function's into, one after the other. */
	final scratch = IrEdges.scratch();

	/** The edges of the program's functions, for a walk outside a session of a program large enough to read them on threads. */
	final prepared:Null<PreparedEdges>;

	/** The last `IrWalkResult` returned by `finish()`, reused directly when `goOn` adds only inert unreached functions. */
	var lastResult:Null<IrWalkResult> = null;

	public function new(program:IrProgram, roots:IrWalkRoots, dynamicSites:Map<String, Array<String>>,
			requireProviders:Bool, keepCreatedClassMethods:Bool,
			classDependencies:Null<IrClassDependencies>,
			memo:Null<compiler.ir.reuse.IrWalkMemo<IrEdges, IrWalkResult>>) {
		this.classDependencies = classDependencies;
		this.memo = memo;
		followed = memo == null ? new IrEdgeGivers() : memo.followEdges(edges -> edges);
		this.roots = roots;
		this.boxDynamicOpId = SymbolTable.intern(ProviderOperation.BoxDynamic);
		this.viewDynamicOpId = SymbolTable.intern(ProviderOperation.ViewDynamic);
		for (name => operations in dynamicSites)
			this.dynamicSites.set(IrSymbol.of(name).id, [for (op in operations) SymbolTable.intern(op)]);
		this.requireProviders = requireProviders;
		this.keepCreatedClassMethods = keepCreatedClassMethods;
		walked = IrProgramIndex.of(program);
		prepared = memo == null ? PreparedEdges.of(program.functions) : null;
		for (fn in program.functions) {
			if (memo == null)
				functions.set(fn.symbol.id, fn);
			switch fn.provides {
				case Serves(type, operation):
					// Indexed by the whole operation and by its base: a typed operation names the former (`inline-enum-helper:box`), a dynamic
					// site asks for the latter (every `equals:...` helper of a type).
					var id = IrTypeIds.id(type);
					addProvider(providers, SymbolTable.intern(operation), id, fn);
					var baseOp = IrProviders.base(operation);
					if (baseOp != operation)
						addProvider(providers, SymbolTable.intern(baseOp), id, fn);
				case None:
			}
		}
		for (native in program.natives)
			natives.set(IrSymbol.of(native.name).id, native);
		for (native in program.cNatives)
			cNatives.set(IrSymbol.of(native.name).id, native);
		nativeResults = IrConstructed.nativeResults(program);
		for (field in program.staticFields)
			staticTypes.set(SymbolTable.intern(field.name), IrTypeTools.valueType(field.type));
	}

	static function addProvider(providers:SymbolMap<Map<Int, Array<IrFunction>>>, operation:SymbolId, type:Int,
			fn:IrFunction):Void {
		var byType = providers.get(operation);
		if (byType == null) {
			byType = [];
			providers.set(operation, byType);
		}
		var served = byType.get(type);
		if (served == null) {
			served = [];
			byType.set(type, served);
		}
		served.push(fn);
	}

	function providersOf(operation:SymbolId, type:Int):Null<Array<IrFunction>> {
		var byType = providers.get(operation);
		return byType == null ? null : byType.get(type);
	}

	public function run():IrWalkResult {
		for (type in roots.types)
			createId(type);
		for (name in roots.functions)
			reachNamed(name, true);
		return finish();
	}

	/**
	 * What the walk finds going on from where it ended, in `program`, which adds `growth` to the program walked. Null, and nothing
	 * followed, when a name it went to now has a function or a class, whose place something else took, a provider joined, or a class
	 * gained a method one it extends has, which a call through the class went to before.
	 */
	public function goOn(program:IrProgram, growth:IrWalkGrowth):Null<IrWalkResult> {
		for (fn in growth.joined)
			if (absent.exists(fn.symbol.symbolId()) || !fn.provides.match(None) || fn.retention != Reachable)
				return null;
		if (growth.classes.length == 0 && growth.widened.length == 0 && growth.changed.length == 0
			&& lastResult != null)
			return lastResult;
		for (object in growth.classes)
			if (createdClassIds.exists(SymbolTable.intern(object.name))
				|| followed.has(IrEdges.edge(IrEdgeKind.Value, IrTypeIds.id(Obj(SymbolTable.intern(object.name))))))
				return null;
		var grown = IrProgramIndex.of(program);
		for (entry in growth.widened) {
			var base = entry.object.base;
			if (base != null)
				for (method in entry.methods)
					if (grown.findMethodSymbol(base, method.name) != null)
						return null;
		}
		walked = grown;
		// The sets the walk gave before stay what they were.
		reached = reached.copy();
		calledNatives = calledNatives.copy();
		readGlobals = readGlobals.copy();
		for (object in growth.classes) {
			var id = SymbolTable.intern(object.name);
			for (site in sites)
				if (site.isInterface ? index.implementsInterface(object.name,
					site.typeName) : index.isObjectSubtype(object.name,
					site.typeName))
					site.candidateIds.push(id);
			reachDependencies(object, dependencySymbols);
		}
		for (entry in growth.widened) {
			// What `createClass` takes of a created class: the types its fields hold and its methods, here the ones it gained.
			if (createdClassIds.exists(SymbolTable.intern(entry.object.name))) {
				for (type in entry.gained)
					create(IrTypeTools.valueType(type));
				if (keepCreatedClassMethods)
					for (method in entry.methods)
						reach(method.functionName, false);
			}
			// The code generated for a class reads its members and those it inherits.
			if (classDependencies != null && dependencySymbols.length > 0)
				for (object in index.subtypesOf(entry.object.name))
					reachDependencies(object, dependencySymbols);
		}
		// A class created before may have gained a method the walk looked for, so the expansions start over.
		for (site in sites)
			site.waiting = site.candidateIds;
		operationsServed = new SymbolMap<Int>();
		textsReached = exceptionsReached = 0;
		for (fn in growth.changed)
			followEdges(fn);
		return finish();
	}

	/** Follows what is pending to the end, and tells what the walk found. */
	function finish():IrWalkResult {
		while (true) {
			drain();
			expand();
			if (pending.length == 0)
				break;
		}
		// The verifier resolves a method call against the receiver class's table, so the class keeps the entry even when no instance can
		// exist (a base class nothing constructs); only the declaration is needed, the body is not (see `declarationOnly`).
		var declarationOnly = new SymbolMap<Bool>();
		for (site in sites)
			if (!site.isInterface) {
				var declared = index.findMethodSymbol(site.typeName, site.method);
				if (declared != null && !reached.exists(declared.symbolId()))
					declarationOnly.set(declared.symbolId(), true);
			}
		walked = null;
		var createdClasses:Map<String, Bool> = [];
		for (id in createdClassIds.keys())
			createdClasses.set(id.name(), true);
		var demanded:Map<String, Bool> = [];
		for (opId => types in demandedIds) {
			var opName = opId.name();
			for (type in types.keys())
				demanded.set(IrProviders.row(IrTypeIds.type(type), opName), true);
		}
		var result:IrWalkResult = {
			reached: reached,
			createdClasses: createdClasses,
			demanded: demanded,
			missingProviders: missing,
			providersReached: providersReached,
			declarationOnly: declarationOnly,
			calledNatives: calledNatives,
			readGlobals: readGlobals
		};
		lastResult = result;
		return result;
	}

	function get_index():IrProgramIndex {
		var known = walked;
		if (known == null)
			throw new compiler.core.InternalError("a type-aware walk looked at its program after it ended");
		return known;
	}

	/** `reach` of the function named `name`, if the program has one. */
	function reachNamed(name:String, root:Bool):Void {
		var symbol = IrSymbol.known(name);
		if (symbol != null)
			reach(symbol, root);
		else
			absent.set(SymbolTable.intern(name), true);
	}

	function functionOf(symbol:IrSymbol):Null<IrFunction> {
		var session = memo;
		return session == null ? functions.get(symbol.id) : session.functionOf(symbol);
	}

	function reach(symbol:IrSymbol, root:Bool):Void {
		var fn = functionOf(symbol);
		if (fn == null)
			absent.set(symbol.symbolId(), true);
		else if (!reached.exists(symbol.symbolId())) {
			pending.push(fn);
			if (root) {
				var session = memo;
				if (session != null)
					session.signature(fn);
				create(fn.result);
				for (argument in fn.arguments)
					create(argument.type);
			}
		}
	}

	function drain():Void {
		while (pending.length > 0) {
			var fn = pending.pop();
			if (fn == null)
				break;
			var symId = fn.symbol.symbolId();
			if (reached.exists(symId))
				continue;
			reached.set(symId, true);
			switch fn.provides {
				case Serves(_, _):
					providersReached++;
				case None:
			}
			// Roots' signatures were made created in `reach`; elsewhere a type is created by what the code does with it.
			followEdges(fn);
		}
	}

	/** Follows the edges `fn` is the first to give. */
	function followEdges(fn:IrFunction):Void {
		var session = memo,
			ready = prepared,
			edges = session != null ? session.summary(fn) : (ready == null ? null : ready.take(fn))
				?? IrEdges.ofTypes(fn, scratch),
			giver = fn.symbol.functionKey();
		for (index in 0...edges.length)
			if (followed.take(edges.at(index), giver))
				follow(edges.at(index), giver);
	}

	/** Follows `edge`, which the reached function with the key `giver` is the first to give. */
	function follow(edge:Int, giver:Int):Void
		switch IrEdges.kindOf(edge) {
			case IrEdgeKind.Value:
				switch IrTypeIds.type(IrEdges.subject(edge)) {
					case Obj(name):
						var nameStr = name.name();
						var object = index.object(nameStr);
						if (object != null && IrConstructed.withoutConstruction(nameStr, object))
							createClass(nameStr);
					default:
				}
			case IrEdgeKind.Construct:
				createClass(IrEdges.nameOf(edge));
			case IrEdgeKind.Call:
				var symbol = IrEdges.symbolOf(edge);
				// A native returns an instance of the class its declaration names (`IrConstructed`).
				var made = nativeResults.get(symbol.id);
				if (made != null)
					createClass(made);
				callTarget(symbol);
				dispatcherSite(symbol, giver);
				enumHelper(symbol, giver);
			case IrEdgeKind.StaticClosure:
				callTarget(IrEdges.symbolOf(edge));
			case IrEdgeKind.InstanceClosure:
				var symbol = IrEdges.symbolOf(edge);
				reach(symbol, false);
				dispatcherSite(symbol, giver);
			case IrEdgeKind.Convert:
				createId(IrEdges.subject(edge));
			case IrEdgeKind.GlobalRead:
				var id = compiler.core.Symbol.SymbolId.fromInt(IrEdges.subject(edge)), type = staticTypes.get(id);
				readGlobals.set(id, true);
				if (type != null)
					create(type);
			case IrEdgeKind.ClassSite:
				site(edge, false);
			case IrEdgeKind.InterfaceSite:
				site(edge, true);
			case IrEdgeKind.Thrown:
				stringUsed = true;
			default:
				throw new compiler.core.InternalError('The type-aware walk follows no edge of kind ${(IrEdges.kindOf(edge) : Int)}');
		}

	/** A call of an enum's box or view helper before the helper exists is the typed operation that asks for it. */
	function enumHelper(symbol:IrSymbol, giver:Int):Void {
		var requested = IrEnumDynamicDispatch.helperType(symbol);
		if (requested == null || functionOf(symbol) != null)
			return;
		var isBox = symbol.hasFlag(IrSymbol.FLAG_ENUM_DYNAMIC_BOX),
			operationId = isBox ? boxDynamicOpId : viewDynamicOpId,
			type = IrTypeIds.id(requested);
		createId(type);
		var served = providersOf(operationId, type);
		if (demand(operationId, type) && served == null && requireProviders) {
			var operation = isBox ? ProviderOperation.BoxDynamic : ProviderOperation.ViewDynamic;
			missing.push('${IrSymbol.ofFunctionKey(giver).name}: $operation of ${TypeKey.of(IrTypeIds.type(type)).toString()} has no provider');
		}
		if (served != null)
			for (provider in served)
				reach(provider.symbol, false);
	}

	/** Records that reached code asks `operation` of the type with id `type`; true the first time it is asked. */
	function demand(operation:SymbolId, type:Int):Bool {
		var types = demandedIds.get(operation);
		if (types == null) {
			types = [];
			demandedIds.set(operation, types);
		} else if (types.exists(type))
			return false;
		types.set(type, true);
		return true;
	}

	function callTarget(target:IrSymbol):Void {
		var id = target.id;
		if (functionOf(target) != null)
			reach(target, false);
		else {
			absent.set(target.symbolId(), true);
			// A call to an optional-field method request names the value method the storage pass will specialize.
			switch target.request {
				case OptionalFieldMethod(_, _, method, _) | OptionalPlace(Call(_, method, _)):
					reachNamed(method, false);
				default:
			}
			// A native constructs exactly the class its declaration returns (`IrConstructed`); an argument was constructed by the caller, which the
			// walk already sees. A C native's call becomes `CNativeCall` only at the end of assembly, so it is a call by name here, like any native.
			var cNative = cNatives.get(id), native = natives.get(id);
			if (native != null || cNative != null)
				calledNatives.set(target.symbolId(), true);
			if (cNative != null)
				create(cNative.result);
			if (native != null) {
				create(native.result);
				if (native.generatedFunctionDependencies != null)
					for (dependency in native.generatedFunctionDependencies)
						reachNamed(dependency, false);
				if (native.symbol == "__std_string")
					stringUsed = true;
			} else if (isArrayIndexStringNative(target.name))
				reachNamed(StdlibNames.WASM_STRINGS_INT_TO_STRING, false);
			var operations = dynamicSites.get(id);
			if (operations != null)
				for (operation in operations)
					dynamicOperations.set(operation, true);
		}
	}

	static function isArrayIndexStringNative(name:String):Bool
		return name == "__array_check_cast" || name == "__array_set_any" || name == "__array_push_any"
			|| name == "__array_unshift_any" || name == "__array_insert_any" || name == "__array_concat_any";

	/**
	 * A call or method value of a typed dispatcher (`IrTypedDispatch.callName`), which IR generation names for a generic
	 * interface's method before `typed-interface-dispatch` generates it: the interface method call it stands for.
	 */
	inline function dispatcherSite(symbol:IrSymbol, giver:Int):Void
		switch symbol.request {
			case TypedDispatch(contract, method):
				var edge = IrEdges.site(contract, method, true);
				if (followed.take(edge, giver))
					site(edge, true);
			default:
		}

	function site(edge:Int, isInterface:Bool):Void {
		var typeName = IrEdges.siteType(edge),
			candidates = isInterface ? index.implementorsOf(typeName) : index.subtypesOf(typeName);
		var candidateIds = [for (candidate in candidates) SymbolTable.intern(candidate.name)];
		sites.push({
			typeName: SymbolTable.shared(typeName),
			method: SymbolTable.shared(IrEdges.siteMethod(edge)),
			isInterface: isInterface,
			candidateIds: candidateIds,
			waiting: candidateIds
		});
	}

	/** Makes a class created, with the classes it extends and the types its fields hold. */
	function createClass(name:String):Void {
		var current = SymbolTable.intern(name);
		var bases = index.objectBaseIds();
		while (!current.isNone() && !createdClassIds.exists(current)) {
			createdClassIds.set(current, true);
			createdClassOrder.push(current);
			markCreated(IrTypeIds.id(Obj(current)));
			var object = index.objectById(current);
			if (object == null)
				break;
			for (field in object.fields)
				create(IrTypeTools.valueType(field.type));
			if (keepCreatedClassMethods)
				for (method in object.methods)
					reach(method.functionName, false);
			var base = bases.get(current);
			current = base != null ? base : compiler.core.Symbol.SymbolId.NONE;
		}
	}

	function markCreated(type:Int):Void
		if (!created.exists(type)) {
			created.set(type, true);
			createdOrder.push(type);
		}

	/** `create` of the type with id `id`: the types without parts create nothing. */
	inline function createId(id:Int):Void
		if (id >= IrTypeIds.SIMPLE_COUNT)
			create(IrTypeIds.type(id));

	/** Makes a type created, with the classes it extends and the types its fields hold. */
	function create(type:IrType):Void
		switch type {
			case Obj(name):
				createClass(name.name());
			case Enum(name), EnumTag(name):
				if (!createdEnums.exists(name)) {
					createdEnums.set(name, true);
					// The tag form and the full form of one enum are the same enum to its providers.
					markCreated(IrTypeIds.id(Enum(name)));
					markCreated(IrTypeIds.id(EnumTag(name)));
				}
			case Array(element), Nullable(element), Iterator(element):
				create(element);
			case Function(arguments, result):
				for (argument in arguments)
					create(argument);
				create(result);
			default:
		}

	/** Reaches what the code generated for `object` in place of the natives with `symbols` calls. */
	function reachDependencies(object:IrObject, symbols:Array<String>):Void {
		var dependencies = classDependencies;
		if (dependencies != null && symbols.length > 0)
			for (dependency in dependencies.of(index, object, symbols, hasFunction))
				reach(dependency, false);
	}

	function hasFunction(name:String):Bool {
		var symbol = IrSymbol.known(name);
		return symbol != null && functionOf(symbol) != null;
	}

	/** Re-derives the edges that depend on which types are created. */
	function expand():Void {
		for (site in sites) {
			var waiting = site.waiting, arrived = 0;
			for (candidateId in waiting)
				if (createdClassIds.exists(candidateId)) {
					arrived++;
					var method = index.findMethodSymbol(candidateId.name(), site.method);
					if (method != null)
						reach(method, false);
				}
			if (arrived > 0)
				site.waiting = arrived == waiting.length
					? [] : [for (candidateId in waiting) if (!createdClassIds.exists(candidateId)) candidateId];
		}
		for (operation in dynamicOperations.keys()) {
			var byType = providers.get(operation);
			if (byType != null) {
				for (at in (operationsServed.get(operation) ?? 0)...createdOrder.length) {
					var served = byType.get(createdOrder[at]);
					if (served != null)
						for (provider in served)
							reach(provider.symbol, false);
				}
				operationsServed.set(operation, createdOrder.length);
			}
		}
		// Code is generated in place of a native that reached code calls, for every class; what it calls is reached here, once per symbol.
		var dependencies = classDependencies;
		if (dependencies != null) {
			var called:Array<String> = [];
			for (id in calledNatives.keys()) {
				var native = natives.get(id.toInt());
				if (native == null || native.name == compiler.ir.passes.IrTargetLowering.DYNAMIC_OBJECT_SET_FIELD)
					continue;
				var symbol = SymbolTable.intern(native.symbol);
				if (dependencySymbolsDone.exists(symbol) || dependencies.symbols.indexOf(native.symbol) < 0)
					continue;
				dependencySymbolsDone.set(symbol, true);
				dependencySymbols.push(native.symbol);
				called.push(native.symbol);
			}
			if (called.length > 0)
				for (object in index.objects())
					reachDependencies(object, called);
		}
		// Dynamic stringification calls `__string` on any created class; the VM also calls `__string`
		// directly when formatting thrown exceptions, even when the module never calls `Std.string`.
		var bases = index.objectBaseIds(),
			exceptionId = SymbolTable.intern(StdlibNames.EXCEPTION);
		function isExceptionClass(id:SymbolId):Bool {
			var cur = id;
			while (!cur.isNone()) {
				if (cur == exceptionId)
					return true;
				var base = bases.get(cur);
				cur = base != null ? base : compiler.core.Symbol.SymbolId.NONE;
			}
			return false;
		}
		function reachText(id:SymbolId):Void {
			var method = index.findMethodSymbol(id.name(), "__string");
			if (method != null)
				reach(method, false);
		}
		if (stringUsed) {
			for (at in textsReached...createdClassOrder.length)
				reachText(createdClassOrder[at]);
			textsReached = createdClassOrder.length;
		} else {
			for (at in exceptionsReached...createdClassOrder.length)
				if (isExceptionClass(createdClassOrder[at]))
					reachText(createdClassOrder[at]);
			exceptionsReached = createdClassOrder.length;
		}
	}
}
