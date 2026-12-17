package compiler.ir.analysis;

import compiler.core.Maps;
import compiler.core.Provides.ProviderOperation;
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
import compiler.ir.analysis.IrReachability.IrConstructed;
import compiler.ir.passes.enums.IrEnumDynamicDispatch;
import compiler.ir.reuse.IrStageMemos.IrWalkKey;
import haxe.ds.ReadOnlyArray;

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

	/** The functions the code generated for this class in place of the native with this symbol calls; throws when one that must exist does not. */
	final of:(String, String) -> Array<String>;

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
	 * `memo`: the session's walk being computed, which gives the functions' edges and records which it followed (`IrWalkMemo`).
	 */
	public static function run(program:IrProgram, roots:IrWalkRoots, ?dynamicSites:Map<String, Array<String>>,
			requireProviders = false,
			keepCreatedClassMethods = false, ?classDependencies:IrClassDependencies,
			?memo:compiler.ir.reuse.IrWalkMemo<IrWalkSummary, IrWalkResult>):IrWalkResult {
		var walk = new IrTypeAwareWalkState(program, roots, dynamicSites == null ? defaultDynamicSites() : dynamicSites,
			requireProviders,
			keepCreatedClassMethods, classDependencies, memo);
		return walk.run();
	}

	/**
	 * The functions of `targets` that are referenced: named by `roots`, not only reachable, or called or closed over by a function
	 * of `functions` that is not a target, and with `transitive` by a target referenced; without it, the targets count as any
	 * other function. What a function calls and closes over is its walk summary (`IrWalkSummary`). In a session with `program`, the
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
		var memo:Null<compiler.ir.reuse.IrWalkMemo<IrWalkSummary, compiler.core.Symbol.SymbolMap<Bool>>> = null;
		if (program != null && stageMemos != null) {
			var session:compiler.ir.reuse.IrWalkMemo<IrWalkSummary, compiler.core.Symbol.SymbolMap<Bool>> =
				key.of(stageMemos),
				kept = session.kept(stageMemos.database, program, functions,
					[transitive ? "transitive" : ""].concat(roots),
					[], stageMemos.walkSummary);
			if (kept != null) {
				if (stageMemos.checks
					&& !sameSymbolSets(referenced(key, null, functions, targets, roots, transitive, null), kept))
					throw new compiler.core
						.InternalError('--check-reuse: the walk ${key.name()} reused references that differ from walking now');
				return kept.copy();
			}
			session.begin(stageMemos.database);
			memo = session;
		}
		if (memo != null)
			for (target in targets)
				memo.presence(target.name);
		var pending:Array<IrFunction> = [], scratch = IrWalkSummary.scratch();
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
			var walking = memo, summary = walking != null ? walking.summary(fn) : IrWalkSummary.of(fn, scratch);
			for (symbol in summary.calls)
				mark(symbol);
			for (symbol in summary.staticClosures)
				mark(symbol);
			for (symbol in summary.instanceClosures)
				mark(symbol);
		}
		for (fn in functions)
			if (!transitive || !targets.exists(fn.symbol.symbolId()))
				scan(fn);
			else if (fn.retention != compiler.ir.IrFunction.IrRetention.Reachable)
				mark(fn.symbol);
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

	static function sameSymbolSets(left:SymbolMap<Bool>, right:SymbolMap<Bool>):Bool {
		for (id in left.keys())
			if (!right.exists(id))
				return false;
		for (id in right.keys())
			if (!left.exists(id))
				return false;
		return true;
	}

	/**
	 * Whether `left` and `right` reference the exact same subset of `targets` via calls, static closures or
	 * instance closures (matching `IrWalkSummary.fillBody`).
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
			stageMemos:compiler.ir.reuse.IrStageMemos):IrWalkResult {
		// The settings and what the class dependencies read besides the program, then the roots.
		var given = [
			keepCreatedClassMethods ? "keep created class methods" : "",
			classDependencies == null ? "" : classDependencies.symbols.join(" ") + "\n" + classDependencies.inputs
		].concat(roots.functions),
			memo:compiler.ir.reuse.IrWalkMemo<IrWalkSummary, IrWalkResult> = key.of(stageMemos),
			kept = memo.kept(stageMemos.database, program, program.functions, given,
				roots.types.copy(), stageMemos.walkSummary);
		if (kept != null) {
			if (stageMemos.checks
				&& !sameResult(run(program, roots, null, false, keepCreatedClassMethods, classDependencies), kept))
				throw new compiler.core
					.InternalError('--check-reuse: the walk ${key.name()} reused a result that differs from walking the program now');
			return kept;
		}
		memo.begin(stageMemos.database);
		var result = run(program, roots, null, false, keepCreatedClassMethods, classDependencies, memo);
		memo.end(stageMemos.database, result);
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
				reached:reached,
					createdClasses:createdClasses,
					demanded:demanded,
					missingProviders:missingProviders,
					providersReached:providersReached,
					declarationOnly:declarationOnly,
					calledNatives:calledNatives,
					readGlobals:readGlobals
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
		var reflective:Array<String> = [ProviderOperation.ReflectEquals];
		var test:Array<String> = [ProviderOperation.DynamicTest];
		sites.set("__dynamic_equal", equality);
		sites.set(IrEnumDynamicDispatch.REFLECT, reflective);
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
}

private class IrTypeAwareWalkState {
	final program:IrProgram;
	final roots:IrWalkRoots;
	/** The dynamic sites (`IrTypeAwareWalk.run`) by the id of the native's name. */
	final dynamicSites:Map<Int, Array<SymbolId>> = [];

	final requireProviders:Bool;
	final keepCreatedClassMethods:Bool;
	final classDependencies:Null<IrClassDependencies>;
	final memo:Null<compiler.ir.reuse.IrWalkMemo<IrWalkSummary, IrWalkResult>>;
	final dependencySymbolsDone = new SymbolMap<Bool>();
	final index:IrProgramIndex;
	/** The program's functions, the last of each name, and its natives, by the id of their names (`IrSymbol`). */
	final functions:Map<Int, IrFunction> = [];

	final natives:Map<Int, IrNative> = [];
	final cNatives:Map<Int, IrCNative> = [];
	/** The class each native returns an instance of, by the symbol id of its name (`IrConstructed.nativeResults`). */
	final nativeResults:Map<Int, String>;
	final staticTypes = new SymbolMap<IrType>();

	/** Operation, then the id of the type served (`IrTypeIds`), to the functions serving it. */
	final providers = new SymbolMap<Map<Int, Array<IrFunction>>>();

	/** The functions reached, by symbol id. */
	final reached = new SymbolMap<Bool>();
	/** The ids of the types created: the classes, and each enum in both its forms (`create`). */
	final created:Map<Int, Bool> = [];

	final createdClassIds = new SymbolMap<Bool>();
	final createdEnums = new SymbolMap<Bool>();

	/** The typed operations asked for, as `demanded` rows: by operation, then type id, so each row's text is written once. */
	final demandedIds = new SymbolMap<Map<Int, Bool>>();

	final missing:Array<String> = [];
	final pending:Array<IrFunction> = [];
	final sites:Array<DispatchSite> = [];
	/** The methods with a dispatch site, by receiver class and by receiver interface. */
	final classSites = new SymbolMap<SymbolMap<Bool>>();

	final interfaceSites = new SymbolMap<SymbolMap<Bool>>();
	final dynamicOperations = new SymbolMap<Bool>();
	final nativesDone:Map<Int, Bool> = [];
	var stringUsed:Bool = false;
	var providersReached:Int = 0;
	final declarationOnly = new SymbolMap<Bool>();
	final calledNatives = new SymbolMap<Bool>();
	final readGlobals = new SymbolMap<Bool>();
	final boxDynamicOpId:SymbolId;
	final viewDynamicOpId:SymbolId;

	/** The summary a walk outside a session reads each function into, one after the other. */
	final scratch = IrWalkSummary.scratch();

	public function new(program:IrProgram, roots:IrWalkRoots, dynamicSites:Map<String, Array<String>>,
			requireProviders:Bool, keepCreatedClassMethods:Bool,
			classDependencies:Null<IrClassDependencies>,
			memo:Null<compiler.ir.reuse.IrWalkMemo<IrWalkSummary, IrWalkResult>>) {
		this.classDependencies = classDependencies;
		this.memo = memo;
		this.program = program;
		this.roots = roots;
		this.boxDynamicOpId = SymbolTable.intern(ProviderOperation.BoxDynamic);
		this.viewDynamicOpId = SymbolTable.intern(ProviderOperation.ViewDynamic);
		for (name => operations in dynamicSites)
			this.dynamicSites.set(IrSymbol.of(name).id, [for (op in operations) SymbolTable.intern(op)]);
		this.requireProviders = requireProviders;
		this.keepCreatedClassMethods = keepCreatedClassMethods;
		index = IrProgramIndex.of(program);
		for (fn in program.functions) {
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
		while (true) {
			drain();
			expand();
			if (pending.length == 0)
				break;
		}
		var createdClasses:Map<String, Bool> = [];
		for (id in createdClassIds.keys())
			createdClasses.set(id.name(), true);
		var demanded:Map<String, Bool> = [];
		for (opId => types in demandedIds) {
			var opName = opId.name();
			for (type in types.keys())
				demanded.set(IrProviders.row(IrTypeIds.type(type), opName), true);
		}
		return {
			reached: reached,
			createdClasses: createdClasses,
			demanded: demanded,
			missingProviders: missing,
			providersReached: providersReached,
			declarationOnly: declarationOnly,
			calledNatives: calledNatives,
			readGlobals: readGlobals
		};
	}

	/** `reach` of the function named `name`, if the program has one. */
	function reachNamed(name:String, root:Bool):Void {
		var symbol = IrSymbol.known(name);
		if (symbol != null)
			reach(symbol, root);
	}

	function reach(symbol:IrSymbol, root:Bool):Void {
		var fn = functions.get(symbol.id);
		if (fn != null && !reached.exists(symbol.symbolId())) {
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
			var session = memo;
			follow(fn, session != null ? session.summary(fn) : IrWalkSummary.of(fn, scratch));
		}
	}

	/** The edges of `fn`, a reached function, from its summary. */
	function follow(fn:IrFunction, summary:IrWalkSummary):Void {
		for (name in summary.outputObjects) {
			var object = index.object(name);
			if (object != null && IrConstructed.withoutConstruction(name, object))
				createClass(name);
		}
		for (name in summary.newObjects)
			createClass(name);
		for (symbol in summary.calls) {
			// A native returns an instance of the class its declaration names (`IrConstructed`).
			var made = nativeResults.get(symbol.id);
			if (made != null)
				createClass(made);
			callTarget(symbol);
			dispatcherSite(symbol);
		}
		for (symbol in summary.staticClosures)
			callTarget(symbol);
		for (symbol in summary.instanceClosures) {
			reach(symbol, false);
			dispatcherSite(symbol);
		}
		for (type in summary.types)
			createId(type);
		for (symbol in summary.readGlobals) {
			readGlobals.set(symbol.symbolId(), true);
			var type = staticTypes.get(symbol.symbolId());
			if (type != null)
				create(type);
		}
		for (index in 0...summary.siteTypes.length)
			site(summary.siteTypes[index], summary.siteMethods[index], summary.siteInterfaces[index]);
		// A call of an enum's box or view helper before the helper exists is the typed operation that asks for it.
		for (symbol in summary.calls) {
			var requested = IrEnumDynamicDispatch.helperType(symbol);
			if (requested == null || functions.exists(symbol.id))
				continue;
			var isBox = symbol.hasFlag(IrSymbol.FLAG_ENUM_DYNAMIC_BOX),
				operationId = isBox ? boxDynamicOpId : viewDynamicOpId,
				type = IrTypeIds.id(requested);
			createId(type);
			var served = providersOf(operationId, type);
			if (demand(operationId, type) && served == null && requireProviders) {
				var operation = isBox ? ProviderOperation.BoxDynamic : ProviderOperation.ViewDynamic;
				missing.push('${fn.name}: $operation of ${TypeKey.of(IrTypeIds.type(type)).toString()} has no provider');
			}
			if (served != null)
				for (provider in served)
					reach(provider.symbol, false);
		}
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
		if (functions.exists(id))
			reach(target, false);
		else {
			// A call to an optional-field method request names the value method the storage pass will specialize.
			switch target.request {
				case OptionalFieldMethod(_, _, method, _):
					reachNamed(method, false);
				default:
			}
			// A native constructs exactly the class its declaration returns (`IrConstructed`); an argument was constructed by the caller, which the
			// walk already sees. A C native's call becomes `CNativeCall` only at the end of assembly, so it is a call by name here, like any native.
			var cNative = cNatives.get(id), native = natives.get(id);
			if (native != null || cNative != null)
				calledNatives.set(target.symbolId(), true);
			if (cNative != null && !nativesDone.exists(id)) {
				nativesDone.set(id, true);
				create(cNative.result);
			}
			if (native != null && !nativesDone.exists(id)) {
				nativesDone.set(id, true);
				create(native.result);
				if (native.generatedFunctionDependencies != null)
					for (dependency in native.generatedFunctionDependencies)
						reachNamed(dependency, false);
				if (native.symbol == "__std_string")
					stringUsed = true;
			}
			var operations = dynamicSites.get(id);
			if (operations != null)
				for (operation in operations)
					dynamicOperations.set(operation, true);
		}
	}

	/**
	 * A call or method value of a typed dispatcher (`IrTypedDispatch.callName`), which IR generation names for a generic
	 * interface's method before `typed-interface-dispatch` generates it: the interface method call it stands for.
	 */
	inline function dispatcherSite(symbol:IrSymbol):Void
		switch symbol.request {
			case TypedDispatch(contract, method):
				site(contract, method, true);
			default:
		}

	function site(typeName:String, method:String, isInterface:Bool):Void {
		var typeId = SymbolTable.intern(typeName),
			methodId = SymbolTable.intern(method),
			seen = isInterface ? interfaceSites : classSites,
			methods = seen.get(typeId);
		if (methods == null) {
			methods = new SymbolMap<Bool>();
			seen.set(typeId, methods);
		}
		if (!methods.exists(methodId)) {
			methods.set(methodId, true);
			var candidates = isInterface ? index.implementorsOf(typeName) : index.subtypesOf(typeName);
			var candidateIds = [for (c in candidates) SymbolTable.intern(c.name)];
			sites.push({
				typeName: typeName,
				method: method,
				isInterface: isInterface,
				candidateIds: candidateIds
			});
		}
	}

	/** Makes a class created, with the classes it extends and the types its fields hold. */
	function createClass(name:String):Void {
		var current = SymbolTable.intern(name);
		var bases = index.objectBaseIds();
		while (!current.isNone() && !createdClassIds.exists(current)) {
			createdClassIds.set(current, true);
			created.set(IrTypeIds.id(Obj(SymbolTable.intern(current.name()))), true);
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

	/** `create` of the type with id `id`: the types without parts create nothing. */
	inline function createId(id:Int):Void
		if (id >= IrTypeIds.SIMPLE_COUNT)
			create(IrTypeIds.type(id));

	/** Makes a type created, with the classes it extends and the types its fields hold. */
	function create(type:IrType):Void
		switch type {
			case Obj(nameSym): var name = nameSym.name();
				createClass(name);
			case Enum(nameSym), EnumTag(nameSym): var name = nameSym.name();
				var enumId = SymbolTable.intern(name);
				if (!createdEnums.exists(enumId)) {
					createdEnums.set(enumId, true);
					// The tag form and the full form of one enum are the same enum to its providers.
					created.set(IrTypeIds.id(Enum(SymbolTable.intern(name))), true);
					created.set(IrTypeIds.id(EnumTag(SymbolTable.intern(name))), true);
				}
			case Array(element), Nullable(element), Iterator(element):
				create(element);
			case Function(arguments, result):
				for (argument in arguments)
					create(argument);
				create(result);
			default:
		}

	/** Re-derives the edges that depend on which types are created. */
	function expand():Void {
		for (site in sites) {
			// The verifier resolves a method call against the receiver class's table, so the class keeps the entry even when no instance can
			// exist (a base class nothing constructs); only the declaration is needed, the body is not (see `declarationOnly`).
			if (!site.isInterface) {
				var declared = index.findMethodSymbol(site.typeName, site.method);
				if (declared != null && !reached.exists(declared.symbolId()))
					declarationOnly.set(declared.symbolId(), true);
			}
			for (candidateId in site.candidateIds)
				if (createdClassIds.exists(candidateId)) {
					var method = index.findMethodSymbol(candidateId.name(), site.method);
					if (method != null)
						reach(method, false);
				}
		}
		for (operation in dynamicOperations.keys()) {
			var byType = providers.get(operation);
			if (byType != null)
				for (type in created.keys()) {
					var served = byType.get(type);
					if (served != null)
						for (provider in served)
							reach(provider.symbol, false);
				}
		}
		// Code is generated in place of a native that reached code calls, for every class; what it calls is reached here, once per symbol.
		if (classDependencies != null)
			for (id in [for (id in calledNatives.keys()) id]) {
				var native = natives.get(id.toInt()),
					dependencies = classDependencies;
				if (native == null || dependencies == null)
					continue;
				var depSymId = SymbolTable.intern(native.symbol);
				if (dependencySymbolsDone.exists(depSymId) || dependencies.symbols.indexOf(native.symbol) < 0)
					continue;
				dependencySymbolsDone.set(depSymId, true);
				for (object in program.objects)
					for (dependency in dependencies.of(object.name, native.symbol))
						reachNamed(dependency, false);
			}
		if (stringUsed)
			for (id in createdClassIds.keys()) {
				var method = index.findMethodSymbol(id.name(), "__string");
				if (method != null)
					reach(method, false);
			}
	}
}

/**
 * What one function gives the type-aware walk, read once from its instructions: the names and types its edges and creations
 * depend on, each kind in the order the instructions first name it. The walk resolves them against the program (`follow`), so
 * the summary depends on the function alone, and a session's walk keeps it while the function is the same (`IrWalkMemo`).
 */
class IrWalkSummary {
	// A summary owns only its nonempty columns. Empty columns are immutable across all walks.
	@:processWide("shared empty read-only column")
	static final noNames:ReadOnlyArray<String> = [];
	@:processWide("shared empty read-only column")
	static final noSymbols:ReadOnlyArray<IrSymbol> = [];
	@:processWide("shared empty read-only column")
	static final noTypes:ReadOnlyArray<Int> = [];
	@:processWide("shared empty read-only column")
	static final noFlags:ReadOnlyArray<Bool> = [];


	/** The classes an instruction's output has (made created when they need no construction). */
	public var outputObjects(get, never):ReadOnlyArray<String>;
	var outputObjectsData:Null<Array<String>>;
	inline function get_outputObjects():ReadOnlyArray<String>
		return outputObjectsData == null ? noNames : outputObjectsData;

	public var newObjects(get, never):ReadOnlyArray<String>;
	var newObjectsData:Null<Array<String>>;
	inline function get_newObjects():ReadOnlyArray<String>
		return newObjectsData == null ? noNames : newObjectsData;

	/** The targets of `Call`s. */
	public var calls(get, never):ReadOnlyArray<IrSymbol>;
	var callsData:Null<Array<IrSymbol>>;
	inline function get_calls():ReadOnlyArray<IrSymbol>
		return callsData == null ? noSymbols : callsData;

	public var staticClosures(get, never):ReadOnlyArray<IrSymbol>;
	var staticClosuresData:Null<Array<IrSymbol>>;
	inline function get_staticClosures():ReadOnlyArray<IrSymbol>
		return staticClosuresData == null ? noSymbols : staticClosuresData;
	public var instanceClosures(get, never):ReadOnlyArray<IrSymbol>;
	var instanceClosuresData:Null<Array<IrSymbol>>;
	inline function get_instanceClosures():ReadOnlyArray<IrSymbol>
		return instanceClosuresData == null ? noSymbols : instanceClosuresData;

	/** The ids of the types made, converted to or from `Dyn`: `MakeEnum`, `ToDyn`, `SafeCast`. */
	public var types(get, never):ReadOnlyArray<Int>;
	var typesData:Null<Array<Int>>;
	inline function get_types():ReadOnlyArray<Int>
		return typesData == null ? noTypes : typesData;

	/** The static fields read. */
	public var readGlobals(get, never):ReadOnlyArray<IrSymbol>;
	var readGlobalsData:Null<Array<IrSymbol>>;
	inline function get_readGlobals():ReadOnlyArray<IrSymbol>
		return readGlobalsData == null ? noSymbols : readGlobalsData;

	/** The method calls: receiver class or interface, method, whether the receiver is an interface. */
	public var siteTypes(get, never):ReadOnlyArray<String>;
	var siteTypesData:Null<Array<String>>;
	inline function get_siteTypes():ReadOnlyArray<String>
		return siteTypesData == null ? noNames : siteTypesData;

	public var siteMethods(get, never):ReadOnlyArray<String>;
	var siteMethodsData:Null<Array<String>>;
	inline function get_siteMethods():ReadOnlyArray<String>
		return siteMethodsData == null ? noNames : siteMethodsData;
	public var siteInterfaces(get, never):ReadOnlyArray<Bool>;
	var siteInterfacesData:Null<Array<Bool>>;
	inline function get_siteInterfaces():ReadOnlyArray<Bool>
		return siteInterfacesData == null ? noFlags : siteInterfacesData;

	function new() {}

	/** A summary to read functions into one after the other (`of`), for a walk that keeps none. */
	public static function scratch():IrWalkSummary
		return new IrWalkSummary();

	/** The summary of `fn`, read into `scratch`, which the next call reuses: a walk outside a session allocates none per function. */
	public static function of(fn:IrFunction, scratch:IrWalkSummary):IrWalkSummary {
		scratch.clear();
		scratch.fill(fn);
		return scratch;
	}

	/** Reads the summary of `fn`. */
	public static function read(fn:IrFunction):IrWalkSummary {
		var summary = new IrWalkSummary();
		summary.fill(fn);
		return summary;
	}

	static inline function reset<T>(column:Null<Array<T>>):Void {
		if (column != null)
			column.truncate(0);
	}

	function clear():Void {
		reset(outputObjectsData);
		reset(newObjectsData);
		reset(callsData);
		reset(staticClosuresData);
		reset(instanceClosuresData);
		reset(typesData);
		reset(readGlobalsData);
		reset(siteTypesData);
		reset(siteMethodsData);
		reset(siteInterfacesData);
	}

	/** Adds what `fn`'s rows give the walk. */
	function fill(fn:IrFunction):Void
		fillBody(fn.encodedBody());

	/** `fill` on a body's rows, in layout order, as the instructions are: the same summary. */
	function fillBody(body:compiler.ir.IrBody):Void {
		var lastOutputTypeId = -1;
		for (block in 0...body.blockCount()) {
			var terminator = body.terminatorRow(block), row = body.firstRow(block);
			while (row >= 0 && row != terminator) {
				var output = body.output(row);
				if (output.exists()) {
					var outTypeId = body.valueTypeId(output);
					if (outTypeId >= IrTypeIds.SIMPLE_COUNT && outTypeId != lastOutputTypeId) {
						lastOutputTypeId = outTypeId;
						switch IrTypeIds.type(outTypeId) {
							case Obj(nameSym): var name = nameSym.name();
								outputObjectsData = once(outputObjectsData, name);
							default:
						}
					}
				}
				var op = body.opcode(row);
				switch op {
					case IrOpcode.NewObject:
						newObjectsData = once(newObjectsData, body.symbol(row).name);
					case IrOpcode.Call:
						callsData = once(callsData, body.symbol(row));
					case IrOpcode.StaticClosure:
						staticClosuresData = once(staticClosuresData, body.symbol(row));
					case IrOpcode.InstanceClosure:
						instanceClosuresData = once(instanceClosuresData, body.symbol(row));
					case IrOpcode.MakeEnum:
						var enumName = body.symbol(row).name;
						if (output.exists())
							switch body.valueType(output) {
								case Enum(nameSym) if (nameSym.name() == enumName):
									addType(body.valueTypeId(output));
								default:
									addType(IrTypeIds.id(Enum(SymbolTable.intern(enumName))));
							}
								else
								addType(IrTypeIds.id(Enum(SymbolTable.intern(enumName))));
					case IrOpcode.ToDyn:
						addType(body.valueTypeId(body.operand(row, 0)));
					case IrOpcode.SafeCast:
						addType(body.valueTypeId(output));
					// What `IrStructureAccess` expands it to after the walk: the object to `Dynamic` and the by-name reader or writer for
					// any other object, which casts the field's value from `Dynamic` or boxes it, and a split field's helper.
					case IrOpcode.StructureGet, IrOpcode.StructureSet:
						compiler.ir.passes.objects.IrStructureAccess.eachRequiredHelper(body, row,
							name -> {
								callsData = once(callsData, IrSymbol.of(name));
							});
						addType(body.valueTypeId(body.operand(row, 0)));
						addType(op == IrOpcode.StructureGet
							? body.valueTypeId(output) : body.valueTypeId(body.operand(row,
							1)));
					case IrOpcode.FieldGet:
						if (body.valueType(body.operand(row, 0)).match(Dyn))
							callsData = once(callsData, IrSymbol.of("__reflect_field"));
					case IrOpcode.FieldSet:
						if (body.valueType(body.operand(row, 0)).match(Dyn))
							callsData = once(callsData, IrSymbol.of("__reflect_set_field"));
					case IrOpcode.GlobalGet:
						readGlobalsData = once(readGlobalsData, body.symbol(row));
					case IrOpcode.MethodCall:
						switch body.valueType(body.operand(row, 0)) {
							case Obj(nameSym): var name = nameSym.name();
								site(name, body.symbol(row).name, false);
							case Virtual(nameSym): var name = nameSym.name();
								site(name, body.symbol(row).name, true);
							default:
						}
					default:
				}
				row = body.nextRow(row);
			}
		}
	}

	/** `name` added to `list` unless a short list has it already: a repeat costs the walk nothing but a no-op. */
	static inline function once<T>(list:Null<Array<T>>, name:T):Array<T> {
		if (list == null)
			return [name];
		if (list.length >= 32 || list.indexOf(name) < 0)
			list.push(name);
		return list;
	}

	function addType(id:Int):Void {
		if (typesData == null)
			typesData = [id];
		else
			typesData.push(id);
	}

	function site(typeName:String, method:String, isInterface:Bool):Void {
		var receivers = siteTypesData, methods = siteMethodsData, interfaces = siteInterfacesData;
		if (receivers == null || methods == null || interfaces == null) {
			siteTypesData = [typeName];
			siteMethodsData = [method];
			siteInterfacesData = [isInterface];
			return;
		}
		if (receivers.length < 32)
			for (index in 0...receivers.length)
				if (receivers[index] == typeName && methods[index] == method && interfaces[index] == isInterface)
					return;
		receivers.push(typeName);
		methods.push(method);
		interfaces.push(isInterface);
	}

	/**
	 * Writes `summary` to a store, types through the segment's identities: a session keeps each function's summary there
	 * (`IrStageMemos.walkSummary`, ADR 0025 decision 9), so a restarted walk reads no body.
	 */
	public static function write(summary:IrWalkSummary, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		inline function names(list:ReadOnlyArray<String>):Void {
			output.int(list.length);
			for (name in list)
				output.text(name);
		}
		inline function symbols(list:ReadOnlyArray<IrSymbol>):Void {
			output.int(list.length);
			for (symbol in list)
				output.text(symbol.name);
		}
		names(summary.outputObjects);
		names(summary.newObjects);
		symbols(summary.calls);
		symbols(summary.staticClosures);
		symbols(summary.instanceClosures);
		symbols(summary.readGlobals);
		names(summary.siteTypes);
		names(summary.siteMethods);
		output.int(summary.types.length);
		for (type in summary.types)
			output.int(table.typeIndex(IrTypeIds.type(type)));
		for (isInterface in summary.siteInterfaces)
			output.int(isInterface ? 1 : 0);
	}

	public static function readStored(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrWalkSummary {
		inline function names():Null<Array<String>> {
			var count = input.count();
			return count == 0 ? null : [for (_ in 0...count) input.text()];
		}
		inline function symbols():Null<Array<IrSymbol>> {
			var count = input.count();
			return count == 0 ? null : [for (_ in 0...count) IrSymbol.of(input.text())];
		}
		var summary = new IrWalkSummary();
		summary.outputObjectsData = names();
		summary.newObjectsData = names();
		summary.callsData = symbols();
		summary.staticClosuresData = symbols();
		summary.instanceClosuresData = symbols();
		summary.readGlobalsData = symbols();
		var receivers = names();
		summary.siteTypesData = receivers;
		summary.siteMethodsData = names();
		var count = input.count();
		if (count > 0)
			summary.typesData = [for (_ in 0...count) IrTypeIds.id(table.typeAt(input.int()))];
		if (receivers != null)
			summary.siteInterfacesData = [for (_ in 0...receivers.length) input.int() != 0];
		return summary;
	}

	/** Whether two summaries name the same edges, for `--check-reuse`. */
	public static function same(left:IrWalkSummary, right:IrWalkSummary):Bool {
		// Name by name: a session compares the summary of every function an edit made again.
		inline function names(a:ReadOnlyArray<String>, b:ReadOnlyArray<String>):Bool
			return IrObjectTools.sameNames(a, b);
		if (!names(left.outputObjects, right.outputObjects) || !names(left.newObjects, right.newObjects)
			|| !sameSymbols(left.calls, right.calls) || !sameSymbols(left.staticClosures, right.staticClosures)
			|| !sameSymbols(left.instanceClosures, right.instanceClosures)
			|| !sameSymbols(left.readGlobals, right.readGlobals)
			|| !names(left.siteTypes, right.siteTypes) || !names(left.siteMethods, right.siteMethods)
			|| left.siteInterfaces.length != right.siteInterfaces.length
			|| !IrTypeIds.sameList(left.types, right.types))
			return false;
		for (index in 0...left.siteInterfaces.length)
			if (left.siteInterfaces[index] != right.siteInterfaces[index])
				return false;
		return true;
	}

	/** Whether two lists name the same symbols in the same order: an interned name is one symbol, so identity is equality. */
	static function sameSymbols(left:ReadOnlyArray<IrSymbol>, right:ReadOnlyArray<IrSymbol>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}
}
