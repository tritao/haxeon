package compiler.compilation;

import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.ir.model.IrFunction;
import compiler.ir.reuse.IrFunctionValues;
import compiler.modules.ModuleState;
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

/**
 * What the publication's whole-program questions read of one module's functions, as each function's contribution, kept with the
 * module (`ModuleState.functionEdges`): the shared provider helpers (`Provides.ProviderOperations.sharedAcrossModules`) and their
 * callers, which retention's estimate before typing reads (`stillCalled`), and what retention reads (`retention`). Each part is made the first time it is
 * asked for; a function changed or removed since is marked (`changed`) and read again the next time its part is asked for, so a
 * kept function is not read at all, and each part reads a changed function in the build that asks, as reading every body did.
 * A function with nothing to contribute has no entry. A module's copy has its own edges, so a build that is not taken leaves those
 * of the state it copied. What a part reads of a function's IR is that function's `UnitIrFacts`, which the session's database keeps,
 * so a part made again (after a restart, every part is) reads no body.
 */
@:allow(compiler.compilation.UnitIrFacts)
class ModuleFunctionEdges {
	var helpers:Null<Map<String, HelperEdge>> = null;
	var helperChanges:Null<Map<String, Bool>> = null;
	var retained:Null<Map<String, RetentionEntry>> = null;
	var retainedChanges:Null<Map<String, Bool>> = null;
	var made:Null<Map<String, Bool>> = null;
	var madeChanges:Null<Map<String, Bool>> = null;

	/**
	 * The module's last prune (`keepPrune`): the session's prune count it ran or held again in, -1 once a function of the module
	 * changed since; the parse it read; and the generated functions it kept, null for none. A build that changed nothing the prune
	 * reads takes it as it is (`keptPrune`).
	 */
	var prunedIn = -1;

	var prunedParse = -1;
	var prunedKept:Null<Array<String>> = null;

	public function new() {}

	public function copy():ModuleFunctionEdges {
		var result = new ModuleFunctionEdges();
		result.helpers = helpers == noHelperEdges ? noHelperEdges : copied(helpers);
		result.helperChanges = copied(helperChanges);
		result.retained = retained == noRetention ? noRetention : copied(retained);
		result.retainedChanges = copied(retainedChanges);
		result.made = made == noHelpers ? noHelpers : copied(made);
		result.madeChanges = copied(madeChanges);
		result.prunedIn = prunedIn;
		result.prunedParse = prunedParse;
		result.prunedKept = prunedKept;
		return result;
	}

	static function copied<T>(source:Null<Map<String, T>>):Null<Map<String, T>>
		return source == null ? null : [for (name => value in source) name => value];

	/** Marks the function `name` of `state` as changed or removed. */
	public static function changed(state:ModuleState, name:String):Void {
		var edges = state.functionEdges;
		if (edges == null)
			return;
		edges.prunedIn = -1;
		if (edges.helpers != null)
			edges.helperChanges = marked(edges.helperChanges, name);
		if (edges.retained != null)
			edges.retainedChanges = marked(edges.retainedChanges, name);
		if (edges.made != null)
			edges.madeChanges = marked(edges.madeChanges, name);
	}

	static function marked(changes:Null<Map<String, Bool>>, name:String):Map<String, Bool> {
		var result = changes == null ? new Map<String, Bool>():changes;
		result.set(name, true);
		return result;
	}

	static function edgesOf(state:ModuleState):ModuleFunctionEdges {
		var edges = state.functionEdges;
		if (edges == null) {
			edges = new ModuleFunctionEdges();
			state.functionEdges = edges;
		}
		return edges;
	}

	/**
	 * Records the module's prune in prune `count` (`SessionState.prunes`), over its functions as they now are, with the generated
	 * functions it kept (null for none); a prune taken as it is (`keptPrune`) records only that it held again.
	 */
	public static function keepPrune(state:ModuleState, count:Int, kept:Null<Array<String>>, held:Bool):Void {
		var edges = edgesOf(state);
		edges.prunedIn = count;
		if (!held) {
			edges.prunedParse = state.parseVersion;
			edges.prunedKept = kept;
		}
	}

	/**
	 * The generated functions the module's last prune kept, if it was the previous one (count `count` less one), over the module's
	 * functions and parse as they are: what it found then is what it finds now unless something it read of the build changed, which
	 * the caller checks. Null when the prune is not the previous one; `noneKept` when it kept none.
	 */
	public static function keptPrune(state:ModuleState, count:Int):Null<haxe.ds.ReadOnlyArray<String>> {
		var edges = state.functionEdges;
		if (edges == null || edges.prunedIn != count - 1 || edges.prunedParse != state.parseVersion)
			return null;
		var kept = edges.prunedKept;
		if (kept == null)
			return [];
		return kept;
	}

	/**
	 * The names shared helpers are made under, one per generator. A call is recorded by its callee's name, as the callee may be in
	 * a module not read yet; `check` holds every shared helper to one of these.
	 */
	static final sharedPrefixes = [
		compiler.types.typing.ValueEqualityGenerator.PREFIX,
		compiler.types.typing.EnumEqualityGenerator.EQUALS_PREFIX,
		compiler.types.typing.EnumEqualityGenerator.REFLECTIVE_PREFIX,
		compiler.types.typing.EnumEqualityGenerator.PARAMETERS_PREFIX,
		compiler.types.typing.EnumTextGenerator.PREFIX,
		compiler.types.typing.HashGenerator.HASH_PREFIX,
		compiler.types.typing.CompareGenerator.COMPARE_PREFIX,
		compiler.types.typing.EnumConformanceMethods.PREFIX,
		compiler.types.typing.FlagsGenerator.PREFIX,
		compiler.types.typing.RawEnumGenerator.PREFIX,
		compiler.types.typing.WireCodecGenerator.WIRE_PREFIX,
		compiler.types.typing.WireCodecGenerator.JSON_PREFIX
	];

	static function sharedName(name:String):Bool {
		if (StringTools.fastCodeAt(name, 0) != "$".code)
			return false;
		for (prefix in sharedPrefixes)
			if (StringTools.startsWith(name, prefix))
				return true;
		return false;
	}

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
			|| StringTools.startsWith(name, compiler.types.typing.EnumInterfaceAdapter.PREFIX)
			|| name.indexOf(compiler.types.typing.EnumRuntimeType.SEPARATOR) >= 0
			|| name.indexOf(compiler.types.typing.KeyPathRuntime.CACHE_SEPARATOR) >= 0;

	/** The prune's part of the module's edges, brought up to date with its functions. */
	public static function helperEdges(state:ModuleState, facts:compiler.semantic.DeclarationFacts,
			irFacts:IrFunctionValues<UnitIrFacts>):compiler.core.ReadOnlyMap<String, HelperEdge> {
		var edges = edgesOf(state), part = edges.helpers;
		if (part == null) {
			var made:Map<String, HelperEdge> = [];
			for (name in state.units.typedNames())
				if (!state.units.hasIr(name))
					update(made, name, helperEdge(state, name, facts, irFacts));
			for (name in state.units.irNames())
				update(made, name, helperEdge(state, name, facts, irFacts));
			part = !Maps.isEmpty(made) ? made : noHelperEdges;
			edges.helpers = part;
			return part;
		}
		var changes = edges.helperChanges;
		if (changes != null) {
			edges.helperChanges = null;
			for (name in changes.keys()) {
				var edge = helperEdge(state, name, facts, irFacts);
				if (part == noHelperEdges) {
					if (edge == null)
						continue;
					part = [];
					edges.helpers = part;
				}
				update(part, name, edge);
			}
		}
		return part;
	}

	/** Retention's part of the module's edges, brought up to date with its functions: one entry per IR function that has one. */
	public static function retention(state:ModuleState,
			irFacts:IrFunctionValues<UnitIrFacts>):compiler.core.ReadOnlyMap<String, RetentionEntry> {
		var edges = edgesOf(state), part = edges.retained;
		if (part == null) {
			var made:Map<String, RetentionEntry> = [];
			for (name in state.units.irNames())
				update(made, name, retentionEntry(state, name, irFacts));
			part = !Maps.isEmpty(made) ? made : noRetention;
			edges.retained = part;
			return part;
		}
		var changes = edges.retainedChanges;
		if (changes != null) {
			edges.retainedChanges = null;
			for (name in changes.keys()) {
				var entry = retentionEntry(state, name, irFacts);
				if (part == noRetention) {
					if (entry == null)
						continue;
					part = [];
					edges.retained = part;
				}
				update(part, name, entry);
			}
		}
		return part;
	}

	/**
	 * The generated helpers the module holds (`FunctionOriginKind.Helper`), brought up to date with its functions: those a build may
	 * keep as the last one made them (`FrontendCompilation.retainedFromPrevious`).
	 */
	public static function madeHelpers(state:ModuleState):compiler.core.ReadOnlyMap<String, Bool> {
		var edges = edgesOf(state), part = edges.made;
		if (part == null) {
			part = [];
			for (name => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null)
					continue;
				if (fn.originKind == FunctionOriginKind.Helper)
					part.set(name, true);
			}
			part = !Maps.isEmpty(part) ? part : noHelpers;
			edges.made = part;
			return part;
		}
		var changes = edges.madeChanges;
		if (changes != null) {
			edges.madeChanges = null;
			for (name in changes.keys()) {
				var helper = madeHelper(state, name);
				if (part == noHelpers) {
					if (helper == null)
						continue;
					part = [];
					edges.made = part;
				}
				update(part, name, helper);
			}
		}
		return part;
	}

	/** The prune's part of a module none of whose functions is or calls a shared helper: shared, never written. */
	@:processWide("an identity marker for an empty part, replaced before any write")
	static final noHelperEdges:Map<String, HelperEdge> = [];

	/** Retention's part of a module none of whose functions retention reads: shared, never written. */
	@:processWide("an identity marker for an empty part, replaced before any write")
	static final noRetention:Map<String, RetentionEntry> = [];

	/** The part of a module without generated helpers, which most modules are: shared, never written. */
	@:processWide("an identity marker for an empty part, replaced before any write")
	static final noHelpers:Map<String, Bool> = [];

	static function madeHelper(state:ModuleState, name:String):Null<Bool> {
		var fn = state.units.typed(name);
		return fn != null && fn.originKind == FunctionOriginKind.Helper ? true : null;
	}

	static function update<T>(part:Map<String, T>, name:String, value:Null<T>):Void
		if (value != null)
			part.set(name, value);
		else
			part.remove(name);

	/** The prune's part of function `name`; with no `irFacts`, its IR's facts are made afresh (`check`). */
	static function helperEdge(state:ModuleState, name:String, facts:compiler.semantic.DeclarationFacts,
			irFacts:Null<IrFunctionValues<UnitIrFacts>>):Null<HelperEdge> {
		var fn = state.units.typed(name), ir = state.units.ir(name);
		var isShared = fn != null && shared(fn), uses:Null<Array<String>> = null;
		if (ir != null) {
			var calls = UnitIrFacts.within(irFacts, ir).sharedCalls;
			if (calls != null)
				uses = calls.copy();
		}
		var record = fn == null
			? null : facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit,
			name));
		if (record != null)
			for (fact in record.reads)
				if (facts.aspect(fact) == compiler.semantic.DeclarationFacts.FactAspect.Unit) {
					var helper = facts.name(fact);
					if (sharedName(helper) && (uses == null || uses.indexOf(helper) < 0)) {
						if (uses == null)
							uses = [];
						uses.push(helper);
					}
				}
		return !isShared && uses == null ? null : {shared: isShared, uses: uses};
	}

	/** Retention's part of function `name`; with no `irFacts`, its IR's facts are made afresh (`check`). */
	static function retentionEntry(state:ModuleState, name:String,
			irFacts:Null<IrFunctionValues<UnitIrFacts>>):Null<RetentionEntry> {
		var ir = state.units.ir(name);
		if (ir == null)
			return null;
		// A lambda belongs to the method it is written in: one in a generated class's method names that class as the method does.
		var root = state.units.typed(name);
		while (root != null && root.physicalOwner == null && root.originKind == FunctionOriginKind.Lambda
			&& root.origin != null)
			root = state.units.typed(root.origin);
		var owner = root == null ? null : root.physicalOwner,
			enumHash = compiler.types.typing.EnumRuntimeType.helperHash(name),
			specialization = FrontendCompilation.functionSpecializationOf(state, name),
			mentions = UnitIrFacts.within(irFacts, ir).mentions;
		if (owner == null && enumHash == null && specialization == null && mentions == null)
			return null;
		return {
			name: name,
			owner: owner,
			enumHash: enumHash,
			specialization: specialization,
			mentions: mentions
		};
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

	/**
	 * The shared helpers still used (`HelperEdge.uses`), directly or through other helpers, by a function of `names`' modules that stays and is not
	 * typed again (`typedAgain`), or by a helper that stays on its own (typed again, or made for an origin that stays and is not
	 * invalidated). A shared helper has one recorded origin: when that origin is edited or stops asking for it, pruning by origin
	 * alone would drop a dependency of another caller that stays. The modules holding such helpers join `names`, which is sorted.
	 */
	public static function stillCalled(modules:Map<String, ModuleState>, names:Array<String>,
			typedAgain:(ModuleState, String) -> Bool, owners:Map<String, String>,
			invalidated:Map<String, Bool>, facts:compiler.semantic.DeclarationFacts,
			irFacts:IrFunctionValues<UnitIrFacts>):Map<String, Bool> {
		var reachable = [for (name in names) name => true];
		var holders:Map<String, ModuleState> = [],
			kept:Map<String, Bool> = [],
			pending:Array<String> = [];
		for (name => state in modules) {
			var inProgram = reachable.exists(name);
			for (helper => edge in helperEdges(state, facts, irFacts)) {
				if (!edge.shared)
					continue;
				if (!holders.exists(helper) || inProgram)
					holders.set(helper, state);
				if (!inProgram)
					continue;
				var fn = state.units.typed(helper), origin = fn == null ? null : fn.origin;
				if (typedAgain(state, helper) || origin != null && owners.exists(origin)
					&& !invalidated.exists(origin)) {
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
			if (state != null)
				for (caller => edge in helperEdges(state, facts, irFacts)) {
					var called = edge.uses;
					if (called != null && owners.exists(caller) && !typedAgain(state, caller))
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
				edge = holder == null ? null : helperEdges(holder, facts, irFacts).get(helper),
				called = edge == null ? null : edge.uses;
			if (called != null)
				for (callee in called) {
					var calleeHolder = holders.get(callee);
					if (calleeHolder != null)
						call(callee, calleeHolder);
				}
		}
		names.sort(Reflect.compare);
		return result;
	}

	/**
	 * Check mode: every module of `names` keeps the edges its functions give afresh, and every shared helper is named as
	 * `sharedPrefixes` say, so no call of one goes unrecorded.
	 */
	public static function check(session:SessionState, names:Array<String>):Void
		for (name in names) {
			var state = session.modules.get(name);
			if (state == null)
				continue;
			for (helper => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null)
					continue;
				if (shared(fn) && !sharedName(helper))
					throw new InternalError('shared helper "$helper" is not named as a shared helper');
			}
			var facts = session.declarationFacts,
				irFacts = session.unitIrFacts,
				kept = helperEdges(state, facts, irFacts);
			for (fnName in state.units.irNames()) {
				var ir = state.units.ir(fnName), stored = ir == null ? null : irFacts.of(ir);
				if (ir != null && stored != null && !UnitIrFacts.same(stored, UnitIrFacts.of(ir)))
					throw new InternalError('--check-reuse: the IR facts kept for "$fnName" differ from its IR');
			}
			for (fnName in state.units.typedNames())
				if (!sameHelper(helperEdge(state, fnName, facts, null), kept.get(fnName)))
					throw new InternalError('module "$name" keeps another helper edge of "$fnName" than the function gives');
			for (fnName in state.units.irNames())
				if (!sameHelper(helperEdge(state, fnName, facts, null), kept.get(fnName)))
					throw new InternalError('module "$name" keeps another helper edge of "$fnName" than the function gives');
			for (fnName in kept.keys())
				if (!state.units.hasTyped(fnName) && !state.units.hasIr(fnName))
					throw new InternalError('module "$name" keeps a helper edge of "$fnName", which it does not hold');
			var retained = retention(state, irFacts);
			for (fnName in state.units.irNames())
				if (!sameEntry(retentionEntry(state, fnName, null), retained.get(fnName)))
					throw new InternalError('module "$name" keeps another retention entry of "$fnName" than the function gives');
			for (fnName in retained.keys())
				if (!state.units.hasIr(fnName))
					throw new InternalError('module "$name" keeps a retention entry of "$fnName", which it does not hold');
			var made = madeHelpers(state);
			for (fnName in state.units.typedNames())
				if (madeHelper(state, fnName) != made.get(fnName))
					throw new InternalError('module "$name" keeps another list of its generated helpers than its functions give');
			for (fnName in made.keys())
				if (!state.units.hasTyped(fnName))
					throw new InternalError('module "$name" lists generated helper "$fnName", which it does not hold');
		}

	static function sameHelper(left:Null<HelperEdge>, right:Null<HelperEdge>):Bool
		return left == null ? right == null : right != null && left.shared == right.shared
			&& sameNames(left.uses, right.uses);

	static function sameEntry(left:Null<RetentionEntry>, right:Null<RetentionEntry>):Bool {
		if (left == null || right == null)
			return left == right;
		var leftMentions = left.mentions, rightMentions = right.mentions;
		return left.owner == right.owner && left.enumHash == right.enumHash
			&& left.specialization == right.specialization
			&& (leftMentions == null ? rightMentions == null : rightMentions != null
			&& FrontendCompilation.sameTypeMentions(leftMentions, rightMentions));
	}

	static function sameNames(left:Null<Array<String>>, right:Null<Array<String>>):Bool
		return left == null ? right == null : right != null
			&& compiler.ir.model.Ir.IrObjectTools.sameNames(left, right);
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

	/** The facts of `ir`, read from its body. */
	public static function of(ir:IrFunction):UnitIrFacts {
		var calls:Null<Array<String>> = null;
		for (callee in FrontendCompilation.callsIn(ir))
			if (ModuleFunctionEdges.sharedName(callee)) {
				if (calls == null)
					calls = [];
				calls.push(callee);
			}
		var named = FrontendCompilation.typeMentions(ir);
		return new UnitIrFacts(calls, ModuleFunctionEdges.namesGenerated(named) ? named : null);
	}

	/** The facts of `ir` as `kind` keeps them, made and kept when it has none; made afresh with no kind. */
	public static function within(kind:Null<IrFunctionValues<UnitIrFacts>>, ir:IrFunction):UnitIrFacts {
		if (kind == null)
			return of(ir);
		var known = kind.of(ir);
		return known != null ? known : kind.keep(ir, of(ir));
	}

	/**
	 * Makes the facts of every unit's IR the session does not have yet, before its store is written: a unit's contribution is written
	 * with it, so a restart reads it rather than the body, though the build that made the unit never asked for it (a cold build
	 * retains nothing). The IR is still the one the build made then, so this reads no stored body.
	 */
	public static function complete(session:SessionState):Void {
		var kind = session.unitIrFacts;
		for (state in session.modules)
			for (name in state.units.irNames()) {
				var ir = state.units.ir(name);
				if (ir != null)
					within(kind, ir);
			}
	}

	/** The session's kind of them, written to its store with the functions of `table`. */
	public static function kind(database:compiler.query.QueryDatabase,
			table:compiler.ir.codec.IrFunctionTable):IrFunctionValues<UnitIrFacts>
		return new IrFunctionValues<UnitIrFacts>(database, KIND, same)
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
