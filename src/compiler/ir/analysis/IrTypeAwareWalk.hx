package compiler.ir.analysis;

import compiler.core.Maps;
import compiler.core.Provides.ProviderOperation;
import compiler.ir.analysis.IrReachability.IrConstructed;
import compiler.ir.model.Ir;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.model.IrProviders;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrTypeIdentity;
import compiler.ir.model.IrTypeIds;
import compiler.ir.model.IrTypeTools;
import compiler.ir.model.TypeKey;
import compiler.ir.passes.enums.IrEnumDynamicDispatch;
import compiler.ir.passes.nullability.IrOptionalFieldStorage;
import compiler.ir.reuse.IrStageMemos.IrWalkKey;

/** What a walk starts from: function names that are reached whatever calls them, and types that exist from the start. */
typedef IrWalkRoots = {
	/** The entry of the build kind, static initializers, `@:keep` / `@:expose` functions, native callbacks and live-host entries. */
	final functions:Array<String>;

	/** Types that exist without any reached function creating them (the types in a root's signature, reflected native types). */
	final types:Array<IrType>;
}

/** The outcome of one walk. The program is never changed. */
typedef IrWalkResult = {
	/** Names of the functions reached. */
	final reached:Map<String, Bool>;

	/** `TypeKey` texts of the types that can exist at run time (the coarse set: see `IrTypeAwareWalk`). */
	final created:Map<String, Bool>;

	/** Names of the classes in `created`. */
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
	final declarationOnly:Map<String, Bool>;

	/** Names of the natives (`IrNative` and `IrCNative`) that reached code calls or takes as a closure. */
	final calledNatives:Map<String, Bool>;

	/** Names of the static fields reached code reads. */
	final readGlobals:Map<String, Bool>;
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
@:nullSafety(Strict)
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
	public static function referenced(key:IrWalkKey<Map<String, Bool>>,
			program:Null<IrProgram>, functions:Array<IrFunction>,
			targets:Map<String, IrFunction>, roots:Array<String>, transitive:Bool,
			stageMemos:Null<compiler.ir.reuse.IrStageMemos>):Map<String, Bool> {
		var live:Map<String, Bool> = [];
		if (Maps.isEmpty(targets))
			return live;
		var memo:Null<compiler.ir.reuse.IrWalkMemo<IrWalkSummary, Map<String, Bool>>> = null;
		if (program != null && stageMemos != null) {
			var session:compiler.ir.reuse.IrWalkMemo<IrWalkSummary, Map<String, Bool>> = key.of(stageMemos),
				kept = session.kept(stageMemos.database, program, functions,
					[transitive ? "transitive" : ""].concat(roots),
					[], stageMemos.walkSummary);
			if (kept != null) {
				if (stageMemos.checks
					&& !sameNames(referenced(key, null, functions, targets, roots, transitive, null), kept))
					throw new compiler.core
						.InternalError('--check-reuse: the walk ${key.name()} reused references that differ from walking now');
				return kept.copy();
			}
			session.begin(stageMemos.database);
			memo = session;
		}
		// The targets by the id of their names: every edge of every function is checked against them.
		var byId:Map<Int, IrFunction> = [];
		for (name => target in targets)
			byId.set(IrSymbol.of(name).id, target);
		var pending:Array<IrFunction> = [], scratch = IrWalkSummary.scratch();
		function mark(symbol:IrSymbol):Void {
			var target = byId.get(symbol.id);
			if (target != null && !live.exists(symbol.name)) {
				live.set(symbol.name, true);
				pending.push(target);
			}
		}
		for (name in roots) {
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
			if (!transitive || !byId.exists(fn.symbol.id))
				scan(fn);
			else if (fn.retention != compiler.ir.model.IrFunction.IrRetention.Reachable)
				mark(fn.symbol);
		if (!transitive)
			for (fn in functions)
				if (fn.retention != compiler.ir.model.IrFunction.IrRetention.Reachable)
					mark(fn.symbol);
		var index = 0;
		while (transitive && index < pending.length)
			scan(pending[index++]);
		if (memo != null && stageMemos != null)
			memo.end(stageMemos.database, live.copy());
		return live;
	}

	static function sameNames(left:Map<String, Bool>, right:Map<String, Bool>):Bool {
		for (name in left.keys())
			if (!right.exists(name))
				return false;
		for (name in right.keys())
			if (!left.exists(name))
				return false;
		return true;
	}

	/**
	 * Whether `left` and `right` reference the exact same subset of `targets` via calls, static closures or
	 * instance closures (matching `IrWalkSummary.fillBody`).
	 */
	public static function sameTargetReferences(left:IrFunction, right:IrFunction,
			targets:Map<String, Bool>):Bool {
		if (left == right || Maps.isEmpty(targets))
			return true;
		var leftRefs:Null<Map<String, Bool>> = null,
			rightRefs:Null<Map<String, Bool>> = null;
		inline function collect(fn:IrFunction, out:Null<Map<String, Bool>>):Null<Map<String, Bool>> {
			var body = fn.encodedBody();
			if (body.mayContain(IrOpcode.Call) || body.mayContain(IrOpcode.StaticClosure)
				|| body.mayContain(IrOpcode.InstanceClosure)) {
				for (block in 0...body.blockCount()) {
					var terminator = body.terminatorRow(block), row = body.firstRow(block);
					while (row >= 0 && row != terminator) {
						switch body.opcode(row) {
							case IrOpcode.Call | IrOpcode.StaticClosure | IrOpcode.InstanceClosure:
								var target = body.symbol(row).name;
								if (targets.exists(target)) {
									if (out == null)
										out = [];
									out.set(target, true);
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
		return sameNames(leftRefs, rightRefs);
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
				[for (type in roots.types) IrTypeIds.id(type)], stageMemos.walkSummary);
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
			compiler.ir.reuse.IrStageMemos.IrResultCodec.writeNameSet(result.reached, output);
			compiler.ir.reuse.IrStageMemos.IrResultCodec.writeNameSet(result.created, output);
			compiler.ir.reuse.IrStageMemos.IrResultCodec.writeNameSet(result.createdClasses, output);
			compiler.ir.reuse.IrStageMemos.IrResultCodec.writeNameSet(result.demanded, output);
			output.int(result.missingProviders.length);
			for (missing in result.missingProviders)
				output.text(missing);
			output.int(result.providersReached);
			compiler.ir.reuse.IrStageMemos.IrResultCodec.writeNameSet(result.declarationOnly, output);
			compiler.ir.reuse.IrStageMemos.IrResultCodec.writeNameSet(result.calledNatives, output);
			compiler.ir.reuse.IrStageMemos.IrResultCodec.writeNameSet(result.readGlobals, output);
		}, (_, input) -> {
			var reached = compiler.ir.reuse.IrStageMemos.IrResultCodec.readNameSet(input),
				created = compiler.ir.reuse.IrStageMemos.IrResultCodec.readNameSet(input),
				createdClasses = compiler.ir.reuse.IrStageMemos.IrResultCodec.readNameSet(input),
				demanded = compiler.ir.reuse.IrStageMemos.IrResultCodec.readNameSet(input),
				missingProviders = [for (_ in 0...input.count()) input.text()],
				providersReached = input.int(),
				declarationOnly = compiler.ir.reuse.IrStageMemos.IrResultCodec.readNameSet(input),
				calledNatives = compiler.ir.reuse.IrStageMemos.IrResultCodec.readNameSet(input),
				readGlobals = compiler.ir.reuse.IrStageMemos.IrResultCodec.readNameSet(input);
			{
				reached:reached,
					created:created,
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
		function same(a:Map<String, Bool>, b:Map<String, Bool>):Bool {
			for (key in a.keys())
				if (!b.exists(key))
					return false;
			for (key in b.keys())
				if (!a.exists(key))
					return false;
			return true;
		}
		return same(left.reached, right.reached) && same(left.created, right.created)
			&& same(left.createdClasses, right.createdClasses) && same(left.demanded, right.demanded)
			&& same(left.declarationOnly, right.declarationOnly) && same(left.calledNatives, right.calledNatives)
			&& same(left.readGlobals, right.readGlobals)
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
		sites.set(IrExactTypeFacts.TEST, test);
		return sites;
	}

	/** Functions whose name says they are generated (`$...`) but whose kind says nothing: a helper no walk can place without its name. */
	public static function kindlessHelpers(program:IrProgram):Array<String> {
		var names:Array<String> = [];
		for (fn in program.functions)
			if (StringTools.startsWith(fn.name, "$"))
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
			if (today.exists(fn.name))
				switch fn.provides {
					case Serves(_, _):
						providersToday++;
					case None:
				}
		return [
			'functions: all ${program.functions.length}, today ${count(today)}, type-aware ${count(wide.reached)} (called methods only: ${count(strict.reached)})',
			'objects with a reached method: all ${program.objects.length}, today ${objectsKept(program, today)}, type-aware ${objectsKept(program, wide.reached)} (called methods only: ${objectsKept(program, strict.reached)})',
			'providers: all $providersAll, today $providersToday, type-aware ${wide.providersReached} (called methods only: ${strict.providersReached})',
			'created types: ${count(wide.created)}, created classes: ${count(wide.createdClasses)}',
			'kindless helpers: ${kindlessHelpers(program).length}'
		];
	}

	static function count(set:Map<String, Bool>):Int {
		var total = 0;
		for (_ in set.keys())
			total++;
		return total;
	}

	static function objectsKept(program:IrProgram, reached:Map<String, Bool>):Int {
		var total = 0;
		for (object in program.objects) {
			var any = false;
			for (method in object.methods)
				if (reached.exists(method.functionName.name))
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
}

@:nullSafety(Strict)
private class IrTypeAwareWalkState {
	final program:IrProgram;
	final roots:IrWalkRoots;
	/** The dynamic sites (`IrTypeAwareWalk.run`) by the id of the native's name. */
	final dynamicSites:Map<Int, Array<String>> = [];

	final requireProviders:Bool;
	final keepCreatedClassMethods:Bool;
	final classDependencies:Null<IrClassDependencies>;
	final memo:Null<compiler.ir.reuse.IrWalkMemo<IrWalkSummary, IrWalkResult>>;
	final dependencySymbolsDone:Map<String, Bool> = [];
	final index:IrProgramIndex;
	/** The program's functions, the last of each name, and its natives, by the id of their names (`IrSymbol`). */
	final functions:Map<Int, IrFunction> = [];

	final natives:Map<Int, IrNative> = [];
	final cNatives:Map<Int, IrCNative> = [];
	final nativeResults:Map<String, String>;
	final staticTypes:Map<String, IrType> = [];

	/** Operation, then `TypeKey` text, to the functions serving it. */
	final providers:Map<String, Map<String, Array<IrFunction>>> = [];

	/** The functions reached, by name: the walk's result, which `reachedIds` holds by the id of each name. */
	final reached:Map<String, Bool> = [];

	final reachedIds:Map<Int, Bool> = [];
	final created:Map<String, Bool> = [];
	final createdClasses:Map<String, Bool> = [];
	final createdEnums:Map<String, Bool> = [];
	final demanded:Map<String, Bool> = [];
	final missing:Array<String> = [];
	final missingSeen:Map<String, Bool> = [];
	final pending:Array<IrFunction> = [];
	final sites:Array<DispatchSite> = [];
	/** The methods with a dispatch site, by receiver class and by receiver interface. */
	final classSites:Map<String, Map<String, Bool>> = [];

	final interfaceSites:Map<String, Map<String, Bool>> = [];
	final dynamicOperations:Map<String, Bool> = [];
	final nativesDone:Map<Int, Bool> = [];
	var stringUsed:Bool = false;
	var providersReached:Int = 0;
	final declarationOnly:Map<String, Bool> = [];
	final calledNatives:Map<String, Bool> = [];
	final readGlobals:Map<String, Bool> = [];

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
		for (name => operations in dynamicSites)
			this.dynamicSites.set(IrSymbol.of(name).id, operations);
		this.requireProviders = requireProviders;
		this.keepCreatedClassMethods = keepCreatedClassMethods;
		index = IrProgramIndex.of(program);
		for (fn in program.functions) {
			functions.set(fn.symbol.id, fn);
			switch fn.provides {
				case Serves(type, operation):
					// Indexed by the whole operation and by its base: a typed operation names the former (`inline-enum-helper:box`), a dynamic
					// site asks for the latter (every `equals:...` helper of a type).
					addProvider(providers, operation, type.toString(), fn);
					if (IrProviders.base(operation) != operation)
						addProvider(providers, IrProviders.base(operation), type.toString(), fn);
				case None:
			}
		}
		for (native in program.natives)
			natives.set(IrSymbol.of(native.name).id, native);
		for (native in program.cNatives)
			cNatives.set(IrSymbol.of(native.name).id, native);
		nativeResults = IrConstructed.nativeResults(program);
		for (field in program.staticFields)
			staticTypes.set(field.name, IrTypeTools.valueType(field.type));
	}

	static function addProvider(providers:Map<String, Map<String, Array<IrFunction>>>, operation:String, type:String,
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

	function providersOf(operation:String, type:String):Null<Array<IrFunction>> {
		var byType = providers.get(operation);
		return byType == null ? null : byType.get(type);
	}

	public function run():IrWalkResult {
		for (type in roots.types)
			create(type);
		for (name in roots.functions)
			reachNamed(name, true);
		while (true) {
			drain();
			expand();
			if (pending.length == 0)
				break;
		}
		return {
			reached: reached,
			created: created,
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
		if (fn != null && !reachedIds.exists(symbol.id)) {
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
			var id = fn.symbol.id;
			if (reachedIds.exists(id))
				continue;
			reachedIds.set(id, true);
			reached.set(fn.name, true);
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
			var made = nativeResults.get(symbol.name);
			if (made != null)
				createClass(made);
			callTarget(symbol);
		}
		for (symbol in summary.staticClosures)
			callTarget(symbol);
		for (symbol in summary.instanceClosures)
			reach(symbol, false);
		for (type in summary.types)
			create(IrTypeIds.type(type));
		for (name in summary.readGlobals) {
			readGlobals.set(name, true);
			var type = staticTypes.get(name);
			if (type != null)
				create(type);
		}
		for (index in 0...summary.siteTypes.length)
			site(summary.siteTypes[index], summary.siteMethods[index], summary.siteInterfaces[index]);
		for (operation in summary.intrinsics) {
			var typed = IrProviders.typedOperation(operation);
			if (typed == null)
				continue;
			var subject = typed.subject.toString(), key = typed.operation + "\n" + subject;
			demanded.set(key, true);
			create(typeOfKey(operation));
			var served = providersOf(typed.operation, subject);
			if (served == null) {
				if (requireProviders && !missingSeen.exists(key)) {
					missingSeen.set(key, true);
					missing.push('${fn.name}: ${typed.operation} of ${typed.subject.toString()} has no provider');
				}
			} else
				for (provider in served)
					reach(provider.symbol, false);
		}
	}

	static function typeOfKey(operation:IrIntrinsic):IrType
		return switch operation {
			case EnumDynamicBox(type), EnumDynamicView(type), EnumTagBox(type), EnumTagUnbox(type), InlineEnumBox(type),
				InlineEnumUnbox(type):
				type;
		};

	function callTarget(target:IrSymbol):Void {
		var id = target.id;
		if (functions.exists(id))
			reach(target, false);
		else {
			// A call to an optional-field method request names the value method the storage pass will specialize.
			var requested = IrOptionalFieldStorage.requestedMethod(target.name);
			if (requested != null)
				reachNamed(requested, false);
			// A native constructs exactly the class its declaration returns (`IrConstructed`); an argument was constructed by the caller, which the
			// walk already sees. A C native's call becomes `CNativeCall` only at the end of assembly, so it is a call by name here, like any native.
			var cNative = cNatives.get(id), native = natives.get(id);
			if (native != null || cNative != null)
				calledNatives.set(target.name, true);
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

	function site(typeName:String, method:String, isInterface:Bool):Void {
		var seen = isInterface ? interfaceSites : classSites, methods = seen.get(typeName);
		if (methods == null) {
			methods = [];
			seen.set(typeName, methods);
		}
		if (!methods.exists(method)) {
			methods.set(method, true);
			sites.push({typeName: typeName, method: method, isInterface: isInterface});
		}
	}

	/** Makes a class created, with the classes it extends and the types its fields hold. */
	function createClass(name:String):Void {
		var current:Null<String> = name;
		while (current != null && !createdClasses.exists(current)) {
			createdClasses.set(current, true);
			created.set(TypeKey.of(Obj(current)).toString(), true);
			var object = index.object(current);
			if (object == null)
				break;
			for (field in object.fields)
				create(IrTypeTools.valueType(field.type));
			if (keepCreatedClassMethods)
				for (method in object.methods)
					reach(method.functionName, false);
			current = object.base;
		}
	}

	/** Makes a type created, with the classes it extends and the types its fields hold. */
	function create(type:IrType):Void
		switch type {
			case Obj(name):
				createClass(name);
			case Enum(name), EnumTag(name):
				if (!createdEnums.exists(name)) {
					createdEnums.set(name, true);
					// The tag form and the full form of one enum are the same enum to its providers.
					created.set(TypeKey.of(Enum(name)).toString(), true);
					created.set(TypeKey.of(EnumTag(name)).toString(), true);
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
				if (declared != null && !reachedIds.exists(declared.id))
					declarationOnly.set(declared.name, true);
			}
			var candidates = site.isInterface ? index.implementorsOf(site.typeName) : index.subtypesOf(site.typeName);
			for (candidate in candidates)
				if (createdClasses.exists(candidate.name)) {
					var method = index.findMethodSymbol(candidate.name, site.method);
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
			for (name in [for (name in calledNatives.keys()) name]) {
				var symbol = IrSymbol.known(name),
					native = symbol == null ? null : natives.get(symbol.id),
					dependencies = classDependencies;
				if (native == null || dependencies == null)
					continue;
				if (dependencySymbolsDone.exists(native.symbol) || dependencies.symbols.indexOf(native.symbol) < 0)
					continue;
				dependencySymbolsDone.set(native.symbol, true);
				for (object in program.objects)
					for (dependency in dependencies.of(object.name, native.symbol))
						reachNamed(dependency, false);
			}
		if (stringUsed)
			for (name in createdClasses.keys()) {
				var method = index.findMethodSymbol(name, "__string");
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
@:nullSafety(Strict)
class IrWalkSummary {
	/** The classes an instruction's output has (made created when they need no construction). */
	public final outputObjects:Array<String> = [];

	public final newObjects:Array<String> = [];

	/** The targets of `Call`s. */
	public final calls:Array<IrSymbol> = [];

	public final staticClosures:Array<IrSymbol> = [];
	public final instanceClosures:Array<IrSymbol> = [];

	/** The ids of the types made, converted to or from `Dyn`: `MakeEnum`, `ToDyn`, `SafeCast`. */
	public final types:Array<Int> = [];

	/** The static fields read. */
	public final readGlobals:Array<String> = [];

	/** The method calls: receiver class or interface, method, whether the receiver is an interface. */
	public final siteTypes:Array<String> = [];

	public final siteMethods:Array<String> = [];
	public final siteInterfaces:Array<Bool> = [];

	/** The typed operations. */
	public final intrinsics:Array<IrIntrinsic> = [];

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

	function clear():Void {
		outputObjects.truncate(0);
		newObjects.truncate(0);
		calls.truncate(0);
		staticClosures.truncate(0);
		instanceClosures.truncate(0);
		types.truncate(0);
		readGlobals.truncate(0);
		siteTypes.truncate(0);
		siteMethods.truncate(0);
		siteInterfaces.truncate(0);
		intrinsics.truncate(0);
	}

	/** Adds what `fn`'s rows give the walk. */
	function fill(fn:IrFunction):Void
		fillBody(fn.encodedBody());

	/** `fill` on a body's rows, in layout order, as the instructions are: the same summary. */
	function fillBody(body:compiler.ir.model.IrBody):Void {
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
							case Obj(name):
								once(outputObjects, name);
							default:
						}
					}
				}
				var op = body.opcode(row);
				switch op {
					case IrOpcode.NewObject:
						once(newObjects, body.symbol(row).name);
					case IrOpcode.Call:
						once(calls, body.symbol(row));
					case IrOpcode.StaticClosure:
						once(staticClosures, body.symbol(row));
					case IrOpcode.InstanceClosure:
						once(instanceClosures, body.symbol(row));
					case IrOpcode.MakeEnum:
						var enumName = body.symbol(row).name;
						if (output.exists())
							switch body.valueType(output) {
								case Enum(name) if (name == enumName):
									types.push(body.valueTypeId(output));
								default:
									types.push(IrTypeIds.id(Enum(enumName)));
							}
								else
								types.push(IrTypeIds.id(Enum(enumName)));
					case IrOpcode.ToDyn:
						types.push(body.valueTypeId(body.operand(row, 0)));
					case IrOpcode.SafeCast:
						types.push(body.valueTypeId(output));
					// What `IrStructureAccess` expands it to after the walk: the object to `Dynamic` and the by-name reader or writer for
					// any other object, which casts the field's value from `Dynamic` or boxes it, and a split field's helper.
					case IrOpcode.StructureGet, IrOpcode.StructureSet:
						compiler.ir.passes.objects.IrStructureAccess.eachRequiredHelper(body, row,
							name -> once(calls, IrSymbol.of(name)));
						types.push(body.valueTypeId(body.operand(row, 0)));
						types.push(op == IrOpcode.StructureGet
							? body.valueTypeId(output) : body.valueTypeId(body.operand(row,
							1)));
					case IrOpcode.GlobalGet:
						once(readGlobals, body.symbol(row).name);
					case IrOpcode.MethodCall:
						switch body.valueType(body.operand(row, 0)) {
							case Obj(name):
								site(name, body.symbol(row).name, false);
							case Virtual(name):
								site(name, body.symbol(row).name, true);
							default:
						}
					case IrOpcode.EnumDynamicBox:
						intrinsics.push(EnumDynamicBox(body.typeOperand(row)));
					case IrOpcode.EnumDynamicView:
						intrinsics.push(EnumDynamicView(body.typeOperand(row)));
					case IrOpcode.EnumTagBox:
						intrinsics.push(EnumTagBox(body.typeOperand(row)));
					case IrOpcode.EnumTagUnbox:
						intrinsics.push(EnumTagUnbox(body.typeOperand(row)));
					case IrOpcode.InlineEnumBox:
						intrinsics.push(InlineEnumBox(body.typeOperand(row)));
					case IrOpcode.InlineEnumUnbox:
						intrinsics.push(InlineEnumUnbox(body.typeOperand(row)));
					default:
				}
				row = body.nextRow(row);
			}
		}
	}

	/** `name` added to `list` unless a short list has it already: a repeat costs the walk nothing but a no-op. */
	static inline function once<T>(list:Array<T>, name:T):Void
		if (list.length >= 32 || list.indexOf(name) < 0)
			list.push(name);

	function site(typeName:String, method:String, isInterface:Bool):Void {
		var count = siteTypes.length;
		if (count < 32)
			for (index in 0...count)
				if (siteTypes[index] == typeName && siteMethods[index] == method
					&& siteInterfaces[index] == isInterface)
					return;
		siteTypes.push(typeName);
		siteMethods.push(method);
		siteInterfaces.push(isInterface);
	}

	/**
	 * Writes `summary` to a store, types through the segment's identities: a session keeps each function's summary there
	 * (`IrStageMemos.walkSummary`, ADR 0025 decision 9), so a restarted walk reads no body.
	 */
	public static function write(summary:IrWalkSummary, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		inline function names(list:Array<String>):Void {
			output.int(list.length);
			for (name in list)
				output.text(name);
		}
		inline function symbols(list:Array<IrSymbol>):Void {
			output.int(list.length);
			for (symbol in list)
				output.text(symbol.name);
		}
		names(summary.outputObjects);
		names(summary.newObjects);
		symbols(summary.calls);
		symbols(summary.staticClosures);
		symbols(summary.instanceClosures);
		names(summary.readGlobals);
		names(summary.siteTypes);
		names(summary.siteMethods);
		output.int(summary.types.length);
		for (type in summary.types)
			output.int(table.typeIndex(IrTypeIds.type(type)));
		for (isInterface in summary.siteInterfaces)
			output.int(isInterface ? 1 : 0);
		output.int(summary.intrinsics.length);
		for (intrinsic in summary.intrinsics) {
			output.int(Type.enumIndex(intrinsic));
			output.int(table.typeIndex(intrinsicType(intrinsic)));
		}
	}

	public static function readStored(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrWalkSummary {
		var summary = new IrWalkSummary();
		inline function names(list:Array<String>):Void
			for (_ in 0...input.count())
				list.push(input.text());
		inline function symbols(list:Array<IrSymbol>):Void
			for (_ in 0...input.count())
				list.push(IrSymbol.of(input.text()));
		names(summary.outputObjects);
		names(summary.newObjects);
		symbols(summary.calls);
		symbols(summary.staticClosures);
		symbols(summary.instanceClosures);
		names(summary.readGlobals);
		names(summary.siteTypes);
		names(summary.siteMethods);
		for (_ in 0...input.count())
			summary.types.push(IrTypeIds.id(table.typeAt(input.int())));
		for (_ in 0...summary.siteTypes.length)
			summary.siteInterfaces.push(input.int() != 0);
		for (_ in 0...input.count()) {
			var index = input.int(), type = table.typeAt(input.int());
			summary.intrinsics.push(switch index {
				case 0: EnumDynamicBox(type);
				case 1: EnumDynamicView(type);
				case 2: EnumTagBox(type);
				case 3: EnumTagUnbox(type);
				case 4: InlineEnumBox(type);
				case 5: InlineEnumUnbox(type);
				default: throw new compiler.core.InternalError("invalid walk intrinsic in query store");
			});
		}
		return summary;
	}

	/** Whether two summaries name the same edges, for `--check-reuse`. */
	public static function same(left:IrWalkSummary, right:IrWalkSummary):Bool {
		// Name by name: a session compares the summary of every function an edit made again.
		inline function names(a:Array<String>, b:Array<String>):Bool
			return IrObjectTools.sameNames(a, b);
		if (!names(left.outputObjects, right.outputObjects) || !names(left.newObjects, right.newObjects)
			|| !sameSymbols(left.calls, right.calls) || !sameSymbols(left.staticClosures, right.staticClosures)
			|| !sameSymbols(left.instanceClosures, right.instanceClosures)
			|| !names(left.readGlobals, right.readGlobals)
			|| !names(left.siteTypes, right.siteTypes) || !names(left.siteMethods, right.siteMethods)
			|| left.siteInterfaces.length != right.siteInterfaces.length || !IrTypeIds.sameList(left.types, right.types)
			|| left.intrinsics.length != right.intrinsics.length)
			return false;
		for (index in 0...left.siteInterfaces.length)
			if (left.siteInterfaces[index] != right.siteInterfaces[index])
				return false;
		for (index in 0...left.intrinsics.length)
			if (!sameIntrinsic(left.intrinsics[index], right.intrinsics[index]))
				return false;
		return true;
	}

	/** Whether two lists name the same symbols in the same order: an interned name is one symbol, so identity is equality. */
	static function sameSymbols(left:Array<IrSymbol>, right:Array<IrSymbol>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	static function sameIntrinsic(left:IrIntrinsic, right:IrIntrinsic):Bool
		return Type.enumIndex(left) == Type.enumIndex(right)
			&& IrTypeIdentity.same(intrinsicType(left), intrinsicType(right));

	static function intrinsicType(intrinsic:IrIntrinsic):IrType
		return switch intrinsic {
			case EnumDynamicBox(type), EnumDynamicView(type), EnumTagBox(type), EnumTagUnbox(type), InlineEnumBox(type),
				InlineEnumUnbox(type): type;
		};
}
