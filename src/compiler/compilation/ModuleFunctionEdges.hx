package compiler.compilation;

import compiler.semantic.UnitKind;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.ir.IrFunction;
import compiler.ir.reuse.IrFunctionValues;
import compiler.modules.ModuleState;
import compiler.modules.ModuleUnits.ModuleUnit;
import compiler.types.TypedAst.FunctionOriginKind;
import compiler.types.TypedAst.TypedFunction;

/** A function of a module as the prune reads it: whether it is a shared provider helper, and the shared helpers it uses. */
typedef HelperEdge = {
	final shared:Bool;

	/**
	 * The shared helpers its IR calls or its typing asked for, each once, or null for none. A helper asked for need not be called: a
	 * value boxed to `Dynamic` asks for the operations dynamic dispatch reaches by its runtime type.
	 */
	final uses:Null<Array<String>>;
}

/** A function of a module's IR as the retention of generated types reads it (`FrontendCompilation.retainedFromPrevious`). */
typedef RetentionEntry = {
	final name:String;

	/** The generated class whose method it is, or in whose method it is written (a lambda of one). */
	final owner:Null<String>;

	/** The hash of the enum specialization it is a helper of (`EnumRuntimeType.helperHash`). */
	final enumHash:Null<String>;

	/** The generic function specialization it is, or is made inside. */
	final specialization:Null<String>;

	/** The types retention may keep (`generatedTypeName`) that its IR names, or null for none. */
	final mentions:Null<FrontendCompilation.TypeMentions>;
}

/** Precomputed shared-helper edges of one `ModuleState` (`ModuleFunctionEdges.stillCalledCached`). */
typedef ModuleHelperCalls = {
	final state:ModuleState;
	final sharedHelpers:Array<{name:String, uses:Null<Array<String>>}>;
	final callerUses:Array<{caller:String, uses:Array<String>}>;
}

/**
 * What the publication's whole-program questions read of a module's functions: the shared provider helpers
 * (`Provides.ProviderOperations.sharedAcrossModules`) and their callers (`stillCalled`), the generated helpers (`madeHelpers`),
 * and what retention reads (`retention`). Every query reads directly from `ModuleState.units`, `DeclarationFacts` and the
 * persisted `UnitIrFacts` in `QueryDatabase` (ADR 0025 decision 9), so warm servers and restarted builds share one dataflow and
 * read no stored IR body.
 */
@:allow(compiler.compilation.UnitIrFacts)
class ModuleFunctionEdges {
	/** Whether `fn` is a shared provider helper (`Provides.ProviderOperations.sharedAcrossModules`). */
	public static function shared(fn:TypedFunction):Bool
		return switch fn.role {
			case ProviderFunction(_,
				operation): compiler.core.Provides.ProviderOperations.sharedAcrossModules(operation);
			default: false;
		};

	/**
	 * Whether `name` is a generated class or enum that retention may keep (a generic owner or enum specialization, an enum's
	 * interface adapter, a key path cache), by its name: `FrontendCompilation.retainedFromPrevious` checks this of every one it may
	 * retain.
	 */
	public static function generatedTypeName(name:String):Bool
		return compiler.semantic.GeneratedNames.isSpecialization(name)
			|| name.startsWith(compiler.types.typing.enums.EnumInterfaceAdapter.PREFIX)
			|| name.contains(compiler.types.typing.enums.EnumRuntimeType.SEPARATOR)
			|| name.contains(compiler.types.typing.keypaths.KeyPathRuntime.CACHE_SEPARATOR);

	/**
	 * Retention's view of `state`: one entry per IR function that has one, read from `state.units` and persisted `irFacts`. A
	 * function typed by a build that did not lower it names, until it is lowered, the enum specializations its typing made
	 * (`ModuleUnit.enumSpecializations`) and the classes of the IR it had; one that never had any, as an analysis leaves each body
	 * it types, names what its typed body does (`deferredMentionsOf`).
	 */
	public static function retention(state:ModuleState,
			irFacts:Null<IrFunctionValues<UnitIrFacts>>,
			?genericOwnerAliases:Map<String, String>):compiler.core.ReadOnlyMap<String, RetentionEntry> {
		var made:Null<Map<String, RetentionEntry>> = null;
		for (name => unit in state.units.all) {
			var ir = unit.ir, pendingEnums = (unit.irPending || unit.irDeferred) ? unit.enumSpecializations : null;
			var unlowered = ir == null && (unit.irDeferred || unit.irPending);
			if (ir == null && pendingEnums == null && !unlowered)
				continue;
			// A function written in a method belongs to it: one in a generated class's method names that class as the method does.
			var fn = unit.typed, root = fn;
			while (root != null && root.physicalOwner == null && writtenInOrigin(root)) {
				var origin = root.origin;
				if (origin == null)
					break;
				root = state.units.typed(origin);
			}
			// A generic enum's creator is named after the specialization with `Dynamic` arguments it makes
			// (`EnumEqualityGenerator.creatorType`), but code holding any specialization of the enum asks for it
			// (`requestCreator`), not that specialization: it counts as the other helpers do, and retains the specialization,
			// which often nothing else names.
			var owner = root == null ? null : root.physicalOwner,
				enumHash = name.startsWith(compiler.types.typing.enums.EnumEqualityGenerator.CREATE_PREFIX)
					? null : compiler.types.typing.enums.EnumRuntimeType.helperHash(name),
				specialization = fn == null || fn.physicalOwner != null
					? null : fn.originKind == FunctionOriginKind.Specialization
					? name : fn.origin == null
					? null : FrontendCompilation.functionSpecializationOf(state, fn.origin),
				mentions = unlowered
					? (fn != null && fn.releasedReaches == null
					? deferredMentionsOf(fn, pendingEnums, genericOwnerAliases) : unit.deferredMentions)
					: pendingMentions(ir == null ? null : UnitIrFacts.within(irFacts, ir).mentions, unit.irPending,
					pendingEnums);
			if (owner == null && enumHash == null && specialization == null && mentions == null)
				continue;
			if (made == null)
				made = [];
			made.set(name, {
				name: name,
				owner: owner,
				enumHash: enumHash,
				specialization: specialization,
				mentions: mentions
			});
		}
		return made == null ? noRetention : made;
	}

	/** What a function names (`retention`): `held`, its IR's; for one waiting for its IR, its typing's enum specializations instead. */
	static function pendingMentions(held:Null<FrontendCompilation.TypeMentions>, pending:Bool,
			enums:Null<Map<String, Bool>>):Null<FrontendCompilation.TypeMentions> {
		if (!pending)
			return held;
		var named = enums == null ? [] : [for (name in enums.keys()) name];
		std.Comparison.sort(named);
		return held == null && named.length == 0 ? null : {classes: held == null ? [] : held.classes, enums: named};
	}

	/** What a deferred typed function (not yet lowered to IR) names of generated classes and enum specializations. */
	public static function deferredMentionsOf(fn:TypedFunction, enums:Null<Map<String, Bool>>,
			genericOwnerAliases:Null<Map<String, String>>):Null<FrontendCompilation.TypeMentions> {
		var classSet:Map<String, Bool> = [],
			enumSet:Map<String, Bool> = [],
			seenAnon:Map<String, Bool> = [];
		if (enums != null)
			for (name in enums.keys())
				enumSet.set(name, true);
		inline function addGenerated(name:String):Void {
			if (generatedTypeName(name)) {
				if (name.contains(compiler.types.typing.enums.EnumRuntimeType.SEPARATOR))
					enumSet.set(name, true);
				else
					classSet.set(name, true);
			}
		}
		inline function checkAlias(type:compiler.types.Type.CompilerType):Void {
			if (genericOwnerAliases != null) {
				var alias = genericOwnerAliases.get(compiler.semantic.SemanticSignature.type(type));
				if (alias != null)
					addGenerated(alias);
			}
		}
		function visitType(type:compiler.types.Type.CompilerType):Void
			switch type {
				case TInstance(kind, name, args):
					if (kind == Class && generatedTypeName(name.name))
						classSet.set(name.name, true);
					else if (kind == Enum && generatedTypeName(name.name))
						enumSet.set(name.name, true);
					if (args.length > 0) {
						checkAlias(type);
						for (a in args)
							visitType(a);
					}
				case TAbstract(_, args, representation):
					checkAlias(type);
					visitType(representation);
					for (a in args)
						visitType(a);
				case TMap(key, value):
					checkAlias(type);
					visitType(key);
					visitType(value);
				case TArray(el), TNullable(el), TIterator(el):
					visitType(el);
				case TKeyPath(root, value, _):
					visitType(root);
					visitType(value);
				case TFunction(args, res, _):
					for (a in args)
						visitType(a);
					visitType(res);
				case TAnonymous(name, fields):
					if (!seenAnon.exists(name)) {
						seenAnon.set(name, true);
						for (field in fields)
							visitType(field.type);
					}
				case TMonomorph(cell):
					if (cell.bound != null)
						visitType(cell.bound);
				default:
			}
		for (arg in fn.arguments)
			visitType(arg.type);
		visitType(fn.result);
		var body = fn.body;
		if (body != null) {
			for (t in body.types)
				visitType(t);
			for (s in body.strings) {
				addGenerated(s);
				var owner = compiler.core.QualifiedName.parent(s);
				if (owner != null && !owner.isEmpty())
					addGenerated(owner);
			}
		}
		var classes = [for (c in classSet.keys()) c], enumList = [for (e in enumSet.keys()) e];
		if (classes.length == 0 && enumList.length == 0)
			return null;
		std.Comparison.sort(classes);
		std.Comparison.sort(enumList);
		return {classes: classes, enums: enumList};
	}

	/**
	 * Whether `fn` is written in its origin's body and goes with it: a lambda, or an adapter the body makes for one of its values
	 * (an iteration or function adapter). A helper that serves every function asking for it belongs to none: a provider's origin is
	 * its subject (`HelperRequests.subjectOrigin`), and a method of an enum's interface adapter is made with the adapter's
	 * constructor, which is such a provider.
	 */
	static function writtenInOrigin(fn:TypedFunction):Bool
		return fn.origin != null && switch fn.originKind {
			case FunctionOriginKind.Lambda: true;
			case FunctionOriginKind.Helper: switch fn.role {
					case ProviderFunction(_, _): false;
					default: fn.owner == null
						|| !fn.owner.startsWith(compiler.types.typing.enums.EnumInterfaceAdapter.PREFIX);
				}
			default: false;
		};

	/**
	 * The generated helpers the module holds (`FunctionOriginKind.Helper`): those a build may keep as the last one made them
	 * (`FrontendCompilation.retainedFromPrevious`).
	 */
	public static function madeHelpers(state:ModuleState):compiler.core.ReadOnlyMap<String, Bool> {
		if (!state.units.anyHelpers())
			return noHelpers;
		var part:Map<String, Bool> = [];
		for (name => unit in state.units.all) {
			var fn = unit.typed;
			if (fn != null && fn.originKind == FunctionOriginKind.Helper)
				part.set(name, true);
		}
		return Maps.isEmpty(part) ? noHelpers : part;
	}

	/** Retention's part of a module none of whose functions retention reads: shared, never written. */
	@:processWide("an identity marker for an empty part, replaced before any write")
	static final noRetention:Map<String, RetentionEntry> = [];

	/** The part of a module without generated helpers, which most modules are: shared, never written. */
	@:processWide("an identity marker for an empty part, replaced before any write")
	static final noHelpers:Map<String, Bool> = [];

	/** The prune's part of function `name`; with no `irFacts`, its IR's facts are made afresh. */
	public static function helperEdge(state:ModuleState, name:String, facts:compiler.semantic.DeclarationFacts,
			irFacts:Null<IrFunctionValues<UnitIrFacts>>):Null<HelperEdge> {
		var unit = state.units.get(name);
		if (unit == null)
			return null;
		var fn = unit.typed, isShared = fn != null && shared(fn), uses = helperUses(name, unit, facts, irFacts);
		return !isShared && uses == null ? null : {shared: isShared, uses: uses};
	}

	static function helperUses(name:String, unit:Null<ModuleUnit>, facts:compiler.semantic.DeclarationFacts,
			irFacts:Null<IrFunctionValues<UnitIrFacts>>):Null<Array<String>> {
		if (unit == null)
			return null;
		var ir = unit.ir, uses:Null<Array<String>> = null;
		if (ir != null) {
			var calls = UnitIrFacts.within(irFacts, ir).sharedCalls;
			if (calls != null)
				uses = calls.copy();
		} else if (unit.irDeferred && unit.typed != null && unit.typed.body != null) {
			for (s in unit.typed.body.strings)
				if (UnitKind.sharedHelper(s) && (uses == null || uses.indexOf(s) < 0)) {
					if (uses == null)
						uses = [];
					uses.push(s);
				}
		}
		var record = unit.typed == null
			? null : facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, name));
		if (record != null)
			for (i in 0...record.readCount) {
				var fact = record.readAt(i);
				if (facts.aspect(fact) == compiler.semantic.DeclarationFacts.FactAspect.Unit) {
					var helper = facts.name(fact);
					if (UnitKind.sharedHelper(helper) && (uses == null || uses.indexOf(helper) < 0)) {
						if (uses == null)
							uses = [];
						uses.push(helper);
					}
				}
			}
		return uses;
	}

	static function namesGenerated(named:FrontendCompilation.TypeMentions):Bool {
		for (name in named.classes)
			if (generatedTypeName(name))
				return true;
		for (name in named.enums)
			if (generatedTypeName(name))
				return true;
		return false;
	}

	/** Computes the shared helpers and non-empty shared-helper callers of `state` once for cached `stillCalled` walks. */
	public static function collectModuleHelperCalls(state:ModuleState, facts:compiler.semantic.DeclarationFacts,
			irFacts:Null<IrFunctionValues<UnitIrFacts>>):ModuleHelperCalls {
		var sharedHelpers:Array<{name:String, uses:Null<Array<String>>}> = [],
			callerUses:Array<{caller:String, uses:Array<String>}> = [];
		var hasShared = state.units.anySharedHelpers();
		for (name => unit in state.units.all) {
			var typed = unit.typed, ir = unit.ir;
			if (typed == null && ir == null)
				continue;
			var uses = helperUses(name, unit, facts, irFacts);
			if (hasShared && typed != null && shared(typed))
				sharedHelpers.push({name: name, uses: uses});
			if (uses != null)
				callerUses.push({caller: name, uses: uses});
		}
		return {state: state, sharedHelpers: sharedHelpers, callerUses: callerUses};
	}

	/** Cached equivalent of `stillCalled`, reusing `cache` for every module whose `ModuleState` has not changed. */
	public static function stillCalledCached(modules:Map<String, ModuleState>, names:Array<String>,
			typedAgain:(ModuleState, String) -> Bool, owners:Map<String, String>,
			invalidated:Map<String, Bool>, facts:compiler.semantic.DeclarationFacts,
			irFacts:Null<IrFunctionValues<UnitIrFacts>>, cache:Map<String, ModuleHelperCalls>,
			?forceRefresh:Map<String, Bool>):Map<String, Bool> {
		inline function entryFor(name:String, state:ModuleState):ModuleHelperCalls {
			var known = cache.get(name);
			if (known == null || known.state != state || (forceRefresh != null && forceRefresh.exists(name))) {
				known = collectModuleHelperCalls(state, facts, irFacts);
				cache.set(name, known);
			}
			return known;
		}
		var reachable = [for (name in names) name => true];
		var holders:Map<String, ModuleState> = [],
			holderEntries:Map<String, {name:String, uses:Null<Array<String>>}> = [],
			kept:Map<String, Bool> = [],
			pending:Array<String> = [];
		for (name => state in modules) {
			if (!state.units.anySharedHelpers())
				continue;
			var inProgram = reachable.exists(name),
				helpers = entryFor(name, state).sharedHelpers;
			for (entry in helpers) {
				var helper = entry.name;
				if (!holders.exists(helper) || inProgram) {
					holders.set(helper, state);
					holderEntries.set(helper, entry);
				}
				if (inProgram && typedAgain(state, helper)) {
					kept.set(helper, true);
					pending.push(helper);
				}
			}
		}
		var result:Map<String, Bool> = [];
		function call(callee:String, holder:ModuleState):Void {
			result.set(callee, true);
			if (!reachable.exists(holder.name)) {
				reachable.set(holder.name, true);
				names.push(holder.name);
			}
			if (!kept.exists(callee)) {
				kept.set(callee, true);
				pending.push(callee);
			}
		}
		for (name in names.copy()) {
			var state = modules.get(name);
			if (state == null)
				continue;
			for (item in entryFor(name, state).callerUses) {
				var caller = item.caller;
				if (!owners.exists(caller) || typedAgain(state, caller))
					continue;
				for (callee in item.uses) {
					var holder = holders.get(callee);
					if (holder != null && !invalidated.exists(callee))
						call(callee, holder);
				}
			}
		}
		while (true) {
			var helper = pending.pop();
			if (helper == null)
				break;
			var entry = holderEntries.get(helper), called = entry == null ? null : entry.uses;
			if (called != null)
				for (callee in called) {
					var calleeHolder = holders.get(callee);
					if (calleeHolder != null)
						call(callee, calleeHolder);
				}
		}
		std.Comparison.sort(names);
		return result;
	}

	/**
	 * The shared helpers still used (`HelperEdge.uses`), directly or through other helpers, by a function of `names`' modules that
	 * stays and is not typed again (`typedAgain`), or by a helper typed again. A shared helper is no function's (its origin is its
	 * subject, `HelperRequests.subjectOrigin`), so it stays exactly while something that stays uses it, whichever code asked for it
	 * first. The modules holding such helpers join `names`, which is sorted. `setUp` are helpers the program's set-up asks for,
	 * which no function's use names.
	 */
	public static function stillCalled(modules:Map<String, ModuleState>, names:Array<String>,
			typedAgain:(ModuleState, String) -> Bool, owners:Map<String, String>,
			invalidated:Map<String, Bool>, facts:compiler.semantic.DeclarationFacts,
			irFacts:Null<IrFunctionValues<UnitIrFacts>>, ?setUp:Map<String, Bool>):Map<String, Bool> {
		var reachable = [for (name in names) name => true];
		var holders:Map<String, ModuleState> = [],
			kept:Map<String, Bool> = [],
			pending:Array<String> = [];
		for (name => state in modules) {
			if (!state.units.anySharedHelpers())
				continue;
			var inProgram = reachable.exists(name);
			for (helper => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null || !shared(fn))
					continue;
				if (!holders.exists(helper) || inProgram)
					holders.set(helper, state);
				if (inProgram && typedAgain(state, helper)) {
					kept.set(helper, true);
					pending.push(helper);
				}
			}
		}
		var result:Map<String, Bool> = [];
		function call(callee:String, holder:ModuleState):Void {
			result.set(callee, true);
			if (!reachable.exists(holder.name)) {
				reachable.set(holder.name, true);
				names.push(holder.name);
			}
			if (!kept.exists(callee)) {
				kept.set(callee, true);
				pending.push(callee);
			}
		}
		if (setUp != null)
			for (callee in setUp.keys()) {
				var holder = holders.get(callee);
				if (holder != null && !invalidated.exists(callee))
					call(callee, holder);
			}
		for (name in names.copy()) {
			var state = modules.get(name);
			if (state != null)
				for (caller => unit in state.units.all) {
					if ((unit.typed == null && unit.ir == null) || !owners.exists(caller) || typedAgain(state, caller))
						continue;
					var called = helperUses(caller, unit, facts, irFacts);
					if (called != null)
						for (callee in called) {
							var holder = holders.get(callee);
							if (holder != null && !invalidated.exists(callee))
								call(callee, holder);
						}
				}
		}
		while (true) {
			var helper = pending.pop();
			if (helper == null)
				break;
			var holder = holders.get(helper),
				called = holder == null ? null : helperUses(helper, holder.units.get(helper), facts, irFacts);
			if (called != null)
				for (callee in called) {
					var calleeHolder = holders.get(callee);
					if (calleeHolder != null)
						call(callee, calleeHolder);
				}
		}
		std.Comparison.sort(names);
		return result;
	}

	/**
	 * The shared helpers that functions of `names`' modules typed again (`typedAgain`) used, directly or through other shared helpers,
	 * as the last build recorded them (`HelperEdge.uses`), each with the module holding it: typing those functions again asks again
	 * for what they still use, so until then such a helper counts only where something that stays still uses it (`stillCalled`).
	 */
	public static function usedByTypedAgain(modules:Map<String, ModuleState>, names:Iterator<String>,
			typedAgain:(ModuleState, String) -> Bool, facts:compiler.semantic.DeclarationFacts,
			irFacts:Null<IrFunctionValues<UnitIrFacts>>):Map<String, String> {
		var used:Array<String> = [];
		for (name in names) {
			var state = modules.get(name);
			if (state != null)
				for (caller => unit in state.units.all)
					if ((unit.typed != null || unit.ir != null) && typedAgain(state, caller)) {
						var helpers = helperUses(caller, unit, facts, irFacts);
						if (helpers != null)
							for (helper in helpers)
								used.push(helper);
					}
		}
		var result:Map<String, String> = [];
		if (used.length == 0)
			return result;
		var holders:Map<String, ModuleState> = [];
		for (state in modules)
			if (state.units.anySharedHelpers())
				for (helper => unit in state.units.all)
					if (unit.typed != null && shared(unit.typed))
						holders.set(helper, state);
		while (used.length > 0) {
			var helper = used.pop();
			if (helper == null)
				continue;
			var holder = holders.get(helper);
			if (holder == null || result.exists(helper))
				continue;
			result.set(helper, holder.name);
			var helpers = helperUses(helper, holder.units.get(helper), facts, irFacts);
			if (helpers != null)
				for (next in helpers)
					used.push(next);
		}
		return result;
	}

	/**
	 * Check mode: every shared helper is named as `UnitKind.sharedHelper` tells it, so no call of one goes unrecorded, has its subject as its
	 * origin (`HelperRequests.subjectOrigin`), so no requester decides its module, and is held by the module `subjectModule` gives
	 * that origin, so no entry does; and every kept `UnitIrFacts` entry agrees with the function's IR. A helper whose role names no
	 * subject (`ProviderOperations.namesSubject`) has some subject's origin, which its module is checked against.
	 */
	public static function check(session:SessionState, names:Array<String>, subjectModule:(String) -> Null<String>,
			irFacts:Null<IrFunctionValues<UnitIrFacts>>):Void {
		for (name in names) {
			var state = session.modules.get(name);
			if (state == null)
				continue;
			for (fnName => unit in state.units.all) {
				var fn = unit.typed;
				if (fn != null && shared(fn)) {
					if (!UnitKind.sharedHelper(fnName))
						throw new InternalError('shared helper "$fnName" is not named as a shared helper');
					var subject = switch fn.role {
						case ProviderFunction(type, operation):
							if (compiler.core.Provides.ProviderOperations.namesSubject(operation))
								compiler.types.typing.HelperRequests.subjectOrigin(type);
							else
								compiler.types.typing.HelperRequests.declarationOrigin(compiler.types
									.typing.HelperRequests.originSubject(fn.origin) ?? "");
						default: null;
					};
					if (fn.origin != subject)
						throw new InternalError('shared helper "$fnName" is made for "${fn.origin}", not its subject "$subject"');
					var owner = subject == null ? null : subjectModule(subject);
					if (owner != null && owner != name)
						throw new InternalError('shared helper "$fnName" is held by "$name", not its subject\'s module "$owner"');
				}
				var ir = unit.ir, stored = ir == null || irFacts == null ? null : irFacts.of(ir);
				if (ir != null && stored != null && !UnitIrFacts.same(stored, UnitIrFacts.of(ir)))
					throw new InternalError('--check-reuse: the IR facts kept for "$fnName" differ from its IR');
			}
		}
	}

	static function sameNames(left:Null<Array<String>>, right:Null<Array<String>>):Bool
		return left == null ? right == null : right != null
			&& compiler.ir.Ir.IrObjectTools.sameNames(left, right);
}

/**
 * What the prune and retention read of a function's IR (`ModuleFunctionEdges`): the shared helpers it calls, each once in the order
 * its body calls them, and the types it names when one of them is a generated type retention may keep. Made from the IR alone and
 * kept in the session's database by the function (`IrFunctionValues`, ADR 0025 decision 9), so a restarted build takes it from the
 * store rather than decoding the body.
 */
class UnitIrFacts {
	public static inline final KIND = "unit-ir-facts";

	public final sharedCalls:Null<Array<String>>;
	public final mentions:Null<FrontendCompilation.TypeMentions>;

	function new(sharedCalls:Null<Array<String>>, mentions:Null<FrontendCompilation.TypeMentions>) {
		this.sharedCalls = sharedCalls;
		this.mentions = mentions;
	}

	/** The facts of `ir`, read from its body in a single fetch. */
	public static function of(ir:IrFunction):UnitIrFacts {
		var body = ir.encodedBody(), calls:Null<Array<String>> = null;
		for (callee in FrontendCompilation.callsInBody(body))
			if (UnitKind.sharedHelper(callee)) {
				if (calls == null)
					calls = [];
				calls.push(callee);
			}
		var named = FrontendCompilation.typeMentionsBody(ir, body);
		return new UnitIrFacts(calls, ModuleFunctionEdges.namesGenerated(named) ? named : null);
	}

	/** The facts of `ir` as `kind` keeps them, made and kept when it has none; made afresh with no kind. */
	public static function within(kind:Null<IrFunctionValues<UnitIrFacts>>, ir:IrFunction):UnitIrFacts {
		if (kind == null)
			return of(ir);
		var known = kind.of(ir);
		return known != null ? known : kind.keep(ir, of(ir));
	}

	/** The session's kind of them, written to its store with the functions of `table`. */
	public static function kind(database:compiler.query.QueryDatabase,
			table:compiler.ir.codec.IrFunctionTable):IrFunctionValues<UnitIrFacts>
		return new IrFunctionValues<UnitIrFacts>(database, KIND, same)
			.keepingLatest()
			.persistAs(table,
			new compiler.query.QueryStore.QueryValueCodec<UnitIrFacts>((facts, _, output) -> write(facts, output),
			(input, _) -> read(input)));

	public static function same(left:UnitIrFacts, right:UnitIrFacts):Bool {
		var leftMentions = left.mentions, rightMentions = right.mentions;
		return ModuleFunctionEdges.sameNames(left.sharedCalls, right.sharedCalls)
			&& (leftMentions == null ? rightMentions == null : rightMentions != null
			&& FrontendCompilation.sameTypeMentions(leftMentions, rightMentions));
	}

	static function write(facts:UnitIrFacts, output:compiler.query.QueryStore.QueryStoreWriter):Void {
		writeNames(facts.sharedCalls, output);
		var mentions = facts.mentions;
		writeNames(mentions == null ? null : mentions.classes, output);
		writeNames(mentions == null ? null : mentions.enums, output);
	}

	static function read(input:compiler.query.QueryStore.QueryStoreReader):UnitIrFacts {
		var calls = readNames(input), classes = readNames(input), enums = readNames(input);
		return new UnitIrFacts(calls, classes == null || enums == null ? null : {classes: classes, enums: enums});
	}

	/** A list of names, or null for none: -1 is null, so an empty list stays one. */
	static function writeNames(names:Null<Array<String>>, output:compiler.query.QueryStore.QueryStoreWriter):Void {
		if (names == null) {
			output.int(-1);
			return;
		}
		output.int(names.length);
		for (name in names)
			output.text(name);
	}

	static function readNames(input:compiler.query.QueryStore.QueryStoreReader):Null<Array<String>> {
		var count = input.int();
		return count < 0 ? null : [for (_ in 0...count) input.text()];
	}
}
