package compiler.backend.hl.incremental;

import std.time.Clock;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.core.SourceAnchor.SourceAnchors;
import compiler.backend.hl.incremental.HlRelocations.HlLoweredTables;
import compiler.ir.IrBuilder;
import compiler.ir.pipeline.IrProgramAssembler;
import compiler.ir.IrFunction;
import compiler.ir.IrProgramIndex;
import compiler.ir.Ir.IrDefault;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.semantic.LambdaName;
import compiler.backend.hl.lower.HlLower;
import compiler.backend.hl.lower.HlDeclarationLower;
import compiler.backend.hl.lower.HlNativeLower;
import compiler.ir.Ir.IrProgram;
import compiler.ir.codec.IrTypeCodec;
import compiler.abi.NameRewrite;
import compiler.abi.RetiredName;
import compiler.ir.IrVerifier;
import compiler.ir.IrVerifier.IrVerifyProgram;
import compiler.abi.PatchPlanner;
import compiler.abi.PatchPlanner.AbiChange;
import compiler.abi.PatchPlanner.PatchDecision;
import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.HlObjectLayout;
import compiler.ir.Ir.IrObject;
import compiler.backend.hl.HlCode;
import compiler.backend.hl.HlFunction;
import compiler.backend.hl.persistence.HlFunctionCacheStateCodec;
import compiler.backend.hl.persistence.HlSymbolStateCodec;
import compiler.ir.Ir.IrNative;
import compiler.core.AllocationMeter.PhaseAllocation;
import runtime.ValueText;

/** Persisted append-only symbol and function baseline for incremental assembly. */
typedef HlAssemblerState = {
	final initialized:Bool;
	final revision:Int;
	final publishedInts:Int;
	final publishedFloats:Int;
	final publishedStrings:Int;
	final publishedTypes:Int;

	/** Globals the published module holds. Absent in older baselines, which published no literal globals. */
	@:optional final publishedGlobals:Int;

	final symbols:std.bytes.Bytes;
	final cache:std.bytes.Bytes;
	@:optional final runtimeNatives:Array<IrNative>;

	/** Names of the C dispatch natives, which follow the runtime natives in the layout. Absent in older baselines. */
	@:optional final dispatchNatives:Array<String>;

	/** `HlModuleAssembler.retiredFields`, as `Class.field` names. Absent in older baselines, which retired none. */
	@:optional final retiredFields:Array<String>;

	/** `HlModuleAssembler.sectionDigests`, as path and digest pairs. */
	final sections:Array<{path:String, digest:String}>;
}

/** What `HlModuleAssembler.planObjects` found: the changes a patch cannot make, or the layout the patch changes (null for none). */
private typedef ObjectPlan = {
	final reasons:Array<AbiChange>;
	final layout:Null<HlObjectLayout>;
}

/** Module plus identity and delta metadata produced by one assembly transaction. */
/** What `HlModuleAssembler.moveChangedSignatures` did: the functions it moved, the retired slots it gave adapters, and those it could not. */
typedef SignatureMoves = {
	final moved:Array<String>;
	final adapted:Array<String>;
	final guards:Array<{name:String, description:String}>;
}

typedef HlAssemblyResult = {
	final module:HlCode;
	final unchanged:Bool;
	final baseRevision:Int;
	/** The functions this build lowered again that the running module has, by name, sorted. */
	final changedFunctions:Array<String>;

	/**
	 * Functions this build drops that closures the running program stored may still reach, with what happened to each: the
	 * patch applies only when no live closure refers to them (`HlSectionPatch`, guards).
	 */
	final guards:Array<{name:String, description:String}>;

	/**
	 * What of the running module this build gives other names, as their names were and are: a lambda its siblings renumbered
	 * (`renameLambdas`) with its environment and the environment's class value, and a function whose signature changed
	 * (`moveChangedSignatures`).
	 */
	final renames:Array<{from:String, to:String}>;

	final functionIndices:Map<String, Int>;
	final requiresReload:Bool;

	/** Why the assembler published a fresh module on its own, beyond the ABI plan's reasons. */
	final layoutReasons:Array<String>;

	/** Object changes the running module cannot take, which made the assembler publish a fresh module. */
	final objectReasons:Array<AbiChange>;

	/** The object fields this build adds to the running module, null without any. */
	final objectLayout:Null<HlObjectLayout>;

	final revision:Int;
	final cachePreparationMs:Float;
	final loweringMs:Float;
	final publicationMs:Float;
	final verificationMs:Float;
	final metadataMs:Float;
	final functionLoweringMs:Float;
	final debugAssemblyMs:Float;
	final lowerFinalizationMs:Float;
	final allocationPhases:Array<PhaseAllocation>;
	@:optional final manifestPlan:Null<compiler.backend.hl.persistence.HlSectionManifest.HlManifestPlan>;
	@:optional final manifestDigests:Null<compiler.backend.hl.persistence.HlSectionManifest.HlManifestDigests>;
}

/**
 * Stateful IR-to-HashLink assembler with append-only published indices.
 * Callers publish or discard a copied instance as one compiler transaction.
 */
class HlModuleAssembler {
	public var symbols(default, null) = new HlSymbolTable();

	/** Releases the assembler's symbol dedup tables after a one-shot plain assembly has copied its tables into `HlCode`. */
	public function releaseAfterPlainAssembly(keepLoweredTables:Bool):Void {
		symbols = new HlSymbolTable();
		if (!keepLoweredTables)
			loweredTables = null;
	}
	public var cache(default, null):HlFunctionCache;

	var initialized:Bool = false;
	var revision:Int = 0;

	/**
	 * Revisions up to this one were handed out already, by this assembler's history or one it replaces, so the next build is
	 * numbered after it. A fresh layout under the same module identity, or a published revision the live host refused and the
	 * compiler took back, must never reuse a number: the host tells builds apart by identity and revision.
	 */
	var revisionFloor:Int = 0;

	var publishedInts = 0;
	var publishedFloats = 0;
	var publishedStrings = 0;
	var publishedTypes = 0;
	var publishedGlobals = 0;

	/**
	 * The functions of the published module, as live patching keeps them: trusted by name, with no requests (see
	 * `HlLower.trustCache`), with the sections the last live build wrote.
	 */
	var published = new HlPublishedFunctions();

	/**
	 * The run of live builds whose tables extend one another's with nothing in them renamed (`HlRelocations.chain`): a fresh
	 * layout and a rename start another, so that a section is kept without collecting it only while what it names reads the same.
	 */
	var liveChain = 0;

	/**
	 * The digest of each section of the module this assembler last published, by path (`HlSectionWriter`): a live patch replaces
	 * the sections whose digests the next build changes. Empty before the first module of sections.
	 */
	public var sectionDigests(default, null):Map<String, String> = [];

	/**
	 * The objects the last plan found the running module holds as they are, by name (`planObjects`): every field in its slot with its
	 * type and every method in the prototype. An object that reads the same (`IrDeclarationEquality`) is planned alike while nothing
	 * is renamed, so it is not planned again.
	 */
	var plannedObjects:SymbolMap<IrObject> = new SymbolMap();

	/** The renames since the last assembly (`HlAssemblyResult.renames`). */
	var pendingRenames:Array<{from:String, to:String}> = [];

	var runtimeNatives:Array<IrNative> = [];

	/** Null when a restored baseline does not record them, so the next build cannot trust their slots. */
	var dispatchNatives:Null<Array<String>> = [];

	/**
	 * Fields of published objects that the last published program no longer has, as `Class.field`. Each keeps its slot, its
	 * name and the values instances had (see `planObjects`), so when the field comes back the running module has it already;
	 * but instances made while it was gone never ran its initializer, and the others hold a stale value. So the field counts
	 * as one the running module lacks (`publishedField`), and its initializer runs on every instance again.
	 */
	var retiredFields = new SymbolMap<Bool>();

	/**
	 * The functions of the program the last build assembled, so the next one knows which it drops (see `dropGuards`); null
	 * when unknown, after a restore, when every function no build has is treated as dropped.
	 */
	var programNames:Null<SymbolMap<Bool>> = null;

	/**
	 * The functions whose code in the module is a declaration stub (`IrProgram.stubbedFunctions`): a method no build reached
	 * since it took its slot. Not kept across a restore, after which every slot counts as holding real code, which keeps what a
	 * stub would replace and so is never wrong.
	 */
	var stubs = new SymbolMap<Bool>();

	/**
	 * Reserved slots each object gets when this assembler lays out a fresh module (see `HlDeclarationLower.reservedSlots`): the
	 * fields live patches can add to it. Zero without live patching.
	 */
	public var fieldReserve:Int = 0;

	public var developmentMetadata:Bool = true;

	/**
	 * The build's sources, which place the module's debug locations (`HlCode.sources`); a build sets them for each assembly, as they
	 * remember what they placed. Without them an assembly places anchors where they were last declared.
	 */
	public var sources:Null<SourceAnchors> = null;

	/** Lower what the lowering cache would reuse again and compare (`CompileOptions.checkReuse`). */
	public var checkReuse:Bool = false;

	/**
	 * The tables the last plain build relocated its functions into, which this one extends when they fit (`HlLoweredTables`); after
	 * `assemble`, this build's.
	 */
	public var loweredTables:Null<HlLoweredTables> = null;

	/**
	 * The build patches a running module: functions are kept by name (`published`). Otherwise they are kept as the session's
	 * memos of the last plain builds' lowering (`HlFunctionQueries.lowered`).
	 */
	public var livePatching = false;

	/**
	 * What the steps around lowering work out from each function, kept in the session's database, with what lowering made of each
	 * (`HlFunctionQueries.lowered`); null for a compile without one, which keeps nothing for a next build.
	 */
	public var queries:Null<HlFunctionQueries> = null;

	/** Optional manifest inputs for O(changed) dirty-section skipping on plain builds. */
	public var manifestInputs:Null<compiler.backend.hl.persistence.HlSectionManifest.HlManifestInputs> = null;

	/**
	 * The IR given to `assemble` was verified already (a build verifies its final IR before any backend): only the adapters the
	 * assembler makes for retired slots are verified, as they are made (`moveChangedSignatures`).
	 */
	public var irVerified = false;

	/** Keep the program the last assembly lowered (`lastProgram`), for a backend that lowers it again (the C backend). */
	public var keepsProgram = false;

	/**
	 * Lower only declarations, types, globals, natives, and function-slot skeletons (skipping HL bytecode lowering, register
	 * allocation, debug sections, and relocations). Used by the C backend (`CBackendSession`), which lowers directly from IR.
	 */
	public var layoutOnly = false;

	/**
	 * Nothing reads the program given to `assemble` again (`CompileOptions.keepIr` off, no session): its bodies are edited in place
	 * and let go once lowered (`IrBody.release`), so their blocks hold the code lowering makes.
	 */
	public var consumesProgram = false;

	/** The program the last assembly lowered, after the shared runtime calls; null unless `keepsProgram`. */
	public var lastProgram(default, null):Null<IrProgram> = null;

	/** How many functions the last `assemble` kept from the last plain builds' lowering. */
	public var reusedFunctions = 0;

	/** How many of those got other indices than they were lowered with. */
	public var movedFunctions = 0;

	/** Methods HashLink's runtime finds by name in the prototype, which a direct call cannot stand in for. */
	static final runtimeMethods:Array<String> = ["__string", "__compare", "__cast", "__get_field"];

	public function new()
		cache = new HlFunctionCache();

	public function copy():HlModuleAssembler {
		var result = new HlModuleAssembler();
		result.symbols = symbols.fork();
		result.cache = cache.copy();
		result.initialized = initialized;
		result.revision = revision;
		result.revisionFloor = revisionFloor;
		result.publishedInts = publishedInts;
		result.publishedFloats = publishedFloats;
		result.publishedStrings = publishedStrings;
		result.publishedTypes = publishedTypes;
		result.publishedGlobals = publishedGlobals;
		result.published = published.copy();
		result.liveChain = liveChain;
		result.sectionDigests = sectionDigests;
		result.pendingRenames = pendingRenames;
		result.livePatching = livePatching;
		result.layoutOnly = layoutOnly;
		result.runtimeNatives = runtimeNatives;
		result.dispatchNatives = dispatchNatives;
		result.fieldReserve = fieldReserve;
		result.developmentMetadata = developmentMetadata;
		result.loweredTables = loweredTables;
		result.queries = queries;
		result.irVerified = irVerified;
		result.retiredFields = retiredFields.isEmpty() ? new SymbolMap() : retiredFields.copy();
		result.renamed = renamed.isEmpty() ? new SymbolMap() : renamed.copy();
		result.programNames = programNames;
		result.plannedObjects = plannedObjects;
		result.stubs = stubs.isEmpty() ? new SymbolMap() : stubs.copy();
		return result;
	}

	/**
	 * Releases rebuildable bytecode/table caches on an archived retractable snapshot (`CompilerPublication.acknowledge`)
	 * while keeping the published function entries, symbol table, and revision state needed if a live host retracts to it.
	 */
	public function clearArchivedCaches():Void {
		published.sections = null;
		published.declarations = null;
		loweredTables = null;
		programNames = null;
		plannedObjects = new SymbolMap();
	}

	/** The sections the last live build wrote, which the next keeps those it writes alike from; null after a fresh layout. */
	public function liveSections():Null<compiler.backend.hl.HlSectionWriter.HlSectionCache>
		return livePatching ? published.sections : null;

	/**
	 * Records the sections the module this assembler assembled was written as (`sectionDigests`, `liveSections`). An `unchanged`
	 * live build is the running module's revision again and sends it nothing, so the running module still has the sections it had: the
	 * next patch brings those the build wrote otherwise, whose declarations moved.
	 */
	public function wroteSections(unchanged:Bool, cache:compiler.backend.hl.HlSectionWriter.HlSectionCache,
			written:Array<compiler.backend.hl.HlSectionWriter.HlWrittenSection>):Void {
		if (livePatching) {
			published.sections = cache;
			var scratch:Null<compiler.core.Lz4Scratch> = null;
			for (entry in published.entries)
				if (entry.fn.bodyDecoded()) {
					if (scratch == null)
						scratch = new compiler.core.Lz4Scratch();
					entry.fn.pack(scratch, true);
				}
		}
		if (!unchanged || !livePatching)
			sectionDigests = [for (section in written) section.path => section.digest];
	}

	/** Whether this assembler has published a module, so an object it published can take added fields. */
	public function isPublished():Bool
		return initialized;

	/**
	 * Whether object `objectName` has a field `fieldName` in the module this assembler published. False for an object it
	 * has not published: the object is new, and nothing needs its fields initialized.
	 */
	public function publishedField(objectName:String, fieldName:String):Bool {
		if (!initialized || symbols.objectFieldIndex(objectName, fieldName) == null)
			return false;
		var retiredId = SymbolTable.known(objectName + "." + fieldName);
		return retiredId.isNone() || !retiredFields.exists(retiredId);
	}

	public function publishedObject(objectName:String):Bool
		return initialized && symbols.objectDefinition(objectName) != null;

	public function exportState():HlAssemblerState {
		var retiredList = [for (sym in retiredFields.keys()) sym.name()];
		std.Comparison.sort(retiredList);
		return {
			initialized: initialized,
			revision: revision,
			publishedInts: publishedInts,
			publishedFloats: publishedFloats,
			publishedStrings: publishedStrings,
			publishedTypes: publishedTypes,
			publishedGlobals: publishedGlobals,
			symbols: HlSymbolStateCodec.encode(symbols.exportState()),
			cache: HlFunctionCacheStateCodec.encode(cache.exportState()),
			runtimeNatives: runtimeNatives.copy(),
			dispatchNatives: dispatchNatives == null ? null : dispatchNatives.copy(),
			retiredFields: retiredList,
			sections: [for (path => digest in sectionDigests) {path: path, digest: digest}]
		};
	}

	public static function fromState(state:HlAssemblerState):HlModuleAssembler {
		var result = new HlModuleAssembler();
		result.symbols = HlSymbolStateCodec.restore(state.symbols);
		result.cache = HlFunctionCacheStateCodec.restore(state.cache);
		if (state.runtimeNatives != null)
			result.runtimeNatives = state.runtimeNatives.copy();
		else if (state.initialized)
			// Import indices are part of the published layout; guessing can patch the wrong slots.
			throw new InternalError("Legacy assembler state lacks native-import ordering; rebuild the baseline");
		result.dispatchNatives = state.dispatchNatives == null ? null : state.dispatchNatives.copy();
		if (state.retiredFields != null)
			for (name in state.retiredFields)
				result.retiredFields.set(SymbolTable.intern(name), true);
		for (section in state.sections)
			result.sectionDigests.set(section.path, section.digest);
		if (state.revision < 0
			|| state.publishedInts < 0
			|| state.publishedFloats < 0
			|| state.publishedStrings < 0
			|| state.publishedTypes < 0
			|| (state.publishedGlobals != null
			&& state.publishedGlobals < 0)
			|| state.publishedInts > result.symbols.ints.length
			|| state.publishedFloats > result.symbols.floats.length
			|| state.publishedStrings > result.symbols.stringCount
			|| state.publishedTypes > result.symbols.types.length
			|| (state.publishedGlobals != null
			&& state.publishedGlobals > result.symbols.globalCount)
			|| (!state.initialized && state.revision != 0)
			|| (state.initialized && state.revision == 0))
			throw new InternalError("Invalid HashLink assembler baseline");
		result.initialized = state.initialized;
		result.revision = state.revision;
		result.publishedInts = state.publishedInts;
		result.publishedFloats = state.publishedFloats;
		result.publishedStrings = state.publishedStrings;
		result.publishedTypes = state.publishedTypes;
		// A baseline from before literals became globals published every global it had.
		result.publishedGlobals = state.publishedGlobals == null
			? result.symbols.globalCount : state.publishedGlobals;
		return result;
	}

	/** The last revision handed out, by this history or one it continues. */
	public function lastRevision():Int
		return revision > revisionFloor ? revision : revisionFloor;

	/** Numbers this assembler's next build after `revision`, which another history of the same module already used. */
	public function continueRevisions(revision:Int):Void
		if (revision > revisionFloor)
			revisionFloor = revision;

	/**
	 * Renames the running module's lambdas, with their environments, cells and nested lambdas, as `steps` say (see
	 * `LambdaAlignment`): each keeps its slot, stable ID, lowered code and types under its new name, so the build that uses the
	 * new names patches them in place and appends what the names it frees now stand for.
	 */
	public function renameLambdas(steps:Array<NameRewrite>):Void
		for (step in steps) {
			var names = new SymbolMap<String>(), renames:Array<{from:String, to:String}> = [];
			for (name in cache.slots) {
				var next = step.apply(name);
				names.set(SymbolTable.intern(name), next);
				if (name != next) {
					renamed.set(SymbolTable.intern(next), true);
					renames.push({from: name, to: next});
				}
			}
			cache.rename(names);
			published.rename(names);
			recordRenames(renames.concat(symbols.renameTypes(step)));
			plannedObjects = new SymbolMap();
			liveChain++;
			var prevProgramNames = programNames;
			if (prevProgramNames != null) {
				var nextProgramNames = new SymbolMap<Bool>();
				for (sym in prevProgramNames.keys())
					nextProgramNames.set(SymbolTable.intern(step.apply(sym.name())), true);
				programNames = nextProgramNames;
			}
		}

	/**
	 * Records renames made together, as the running module will know them: renames since the last assembly compose, so a
	 * patch, which applies its renames all at once to the running module's names, renames each once.
	 */
	function recordRenames(renames:Array<{from:String, to:String}>):Void {
		var earlier = pendingRenames, composed = [for (rename in earlier) rename], byTarget = new SymbolMap<Int>();
		for (index in 0...earlier.length)
			byTarget.set(SymbolTable.intern(earlier[index].to), index);
		for (rename in renames) {
			var fromId = SymbolTable.known(rename.from);
			var index = fromId.isNone() ? null : byTarget.get(fromId);
			if (index == null)
				composed.push(rename);
			else
				composed[index] = {from: earlier[index].from, to: rename.to};
		}
		pendingRenames = [for (rename in composed) if (rename.from != rename.to) rename];
	}

	/**
	 * The functions a rename (`renameLambdas`) gave other names since the last assembly. Their code, and the code that calls
	 * or makes closures of their slots, was lowered against the old names: the next assembly lowers it again, from the IR the
	 * names have now, without patching it into the running module, which keeps its functions in their slots.
	 */
	var renamed = new SymbolMap<Bool>();

	/** The functions to lower again after a rename (`renamed`): the renamed ones and those whose code reaches their slots. */
	function afterRenames(present:SymbolMap<Bool>):Array<String> {
		if (renamed.isEmpty())
			return [];
		var slots:Map<Int, Bool> = [], result:Array<String> = [];
		for (sym in renamed.keys()) {
			var lowered = published.entries.get(sym.name());
			if (lowered != null)
				slots.set(lowered.fn.functionIndex, true);
		}
		for (name => entry in published.entries) {
			var nameId = SymbolTable.known(name);
			if (!nameId.isNone() && present.exists(nameId) && !RetiredName.is(name)
				&& (renamed.exists(nameId) || referencesAny(entry.fn, slots)))
				result.push(name);
		}
		std.Comparison.sort(result);
		renamed = new SymbolMap();
		return result;
	}

	/**
	 * A function whose signature changed cannot take its slot's new code: closures, and callers this build does not lower
	 * again, call the slot with the old arguments. So it leaves the slot under a retired name, keeping its code for them, and
	 * the function takes a new slot (`RetiredName.movedFunction`). Prototype entries name slots too, so a method an object
	 * dispatches to (`movesSlot`, see `PatchPlanner.movesOnSignatureChange`) keeps its slot; the plan reloads for those
	 * (`PatchPlanner.plan`). `verified`: see `assemble`. Returns the moved names.
	 */
	function moveChangedSignatures(program:IrProgram, tag:String, movesSlot:(name:String) -> Bool,
			verified:Null<IrVerifyProgram>):SignatureMoves {
		var renames = new SymbolMap<String>(),
			moved:Array<String> = [],
			movedPairs:Array<{from:String, to:String}> = [];
		for (fn in program.functions) {
			// The function the cache holds has its own signature.
			var held = cache.functions.get(fn.symbol.symbolId());
			if (held == null || held == fn || !cache.userSlots.exists(fn.name))
				continue;
			// A lambda renamed for this build (`renameLambdas`) still has the signature it was cached with, which names its
			// environment by its old ordinal; the renamed environment keeps its type, so ordinals do not count.
			if (IrTypeCodec.withoutOrdinals(HlFunctionCache.signature(held))
				== IrTypeCodec.withoutOrdinals(HlFunctionCache.signature(fn)))
				continue;
			if (!movesSlot(fn.name))
				continue;
			var target = RetiredName.movedFunction(fn.name, tag);
			renames.set(fn.symbol.symbolId(), target);
			moved.push(fn.name);
			movedPairs.push({from: fn.name, to: target});
		}
		var adapted:Array<String> = [],
			guards:Array<{name:String, description:String}> = [];
		if (moved.length == 0)
			return {moved: moved, adapted: adapted, guards: guards};
		cache.rename(renames);
		published.rename(renames);
		recordRenames(movedPairs);
		// The old slot, and the slots earlier moves left, keep closures the running program made. Each takes an adapter that
		// calls the function's new code with the old arguments (`signatureAdapter`), so they all reach the latest code in one
		// step. A slot no adapter can bridge keeps its old code, and the patch applies only when no stored closure is left to
		// call it.
		var byId = new SymbolMap<IrFunction>();
		for (fn in program.functions)
			byId.set(fn.symbol.symbolId(), fn);
		for (name in cache.slots) {
			var from = RetiredName.movedFrom(name);
			if (from == null)
				continue;
			var fromId = SymbolTable.known(from);
			if (fromId.isNone() || !renames.exists(fromId))
				continue;
			var old = cache.functionOf(name),
				target = byId.get(fromId);
			var adapter = (old == null
				|| target == null) ? null : signatureAdapter(name, old, target, program.parameterDefaults(from));
			if (adapter != null) {
				// All an adapter names of the program is the function it calls. Without `irVerified`, lowering verifies it.
				if (irVerified) {
					var declared = verified ?? IrVerifier.prepare(program, false);
					verified = declared;
					declared.verify(adapter);
				}
				cache.replaceBody(name, adapter);
				adapted.push(name);
			} else
				guards.push({name: name, description: '$from changed signature incompatibly'});
		}
		return {moved: moved, adapted: adapted, guards: guards};
	}

	/**
	 * A function named `name` with the arguments and result of `old` that calls `target`: an argument `target` still takes,
	 * matched by name, is passed on, converted when its type widened (`T` to `Null<T>` or Dynamic); a parameter `target`
	 * added is given its literal default (`defaults`); one it removed is dropped. Null when some argument has no safe value,
	 * a parameter whose type narrowed or that has no literal default, or when the result cannot be converted back.
	 */
	static function signatureAdapter(name:String, old:IrFunction, target:IrFunction,
			defaults:Null<Map<String, IrDefault>>):Null<IrFunction> {
		var builder = new IrBuilder(), given = new SymbolMap<IrValue>();
		for (argument in old.arguments)
			given.set(SymbolTable.intern(parameterName(argument)), builder.argument(argument.name, argument.type));
		var passed:Array<IrValue> = [];
		for (parameter in target.arguments) {
			var name = parameterName(parameter),
				paramId = SymbolTable.known(name),
				value = paramId.isNone() ? null : given.get(paramId),
				literal = defaults == null ? null : defaults.get(name);
			var converted = value != null ? widen(builder, value, parameter.type) : literal == null
				? null : defaultValue(builder, literal, parameter.type);
			if (converted == null)
				return null;
			passed.push(converted);
		}
		var result = builder.call(target.name, passed, target.result);
		var returned = sameType(old.result, Void) ? builder.constVoid() : widen(builder, result, old.result);
		if (returned == null)
			return null;
		builder.returnValue(returned);
		return builder.finish(name, old.result, Ordinary, null, false, old.retention);
	}

	/** The source name of a function's argument: IR names locals `$l<number>:<name>`. */
	static inline function parameterName(argument:IrValue):String
		return compiler.ir.gen.DebugNames.stripLocalPrefix(argument.name);

	static function sameType(a:IrType, b:IrType):Bool
		return IrTypeCodec.withoutOrdinals(compiler.ir.IrTypeIdentity.text(a))
			== IrTypeCodec.withoutOrdinals(compiler.ir.IrTypeIdentity.text(b));

	/** `value` as a `type` that holds every value of its own, or null when `type` does not. */
	static function widen(builder:IrBuilder, value:IrValue, type:IrType):Null<IrValue> {
		if (sameType(value.type, type))
			return value;
		return switch type {
			case Nullable(element) if (sameType(element, value.type)): builder.toDyn(value, type);
			case Dyn if (!sameType(value.type, Void)): builder.toDyn(value);
			default: null;
		};
	}

	/** The literal `value` as a `type` argument, or null when it is not one. */
	static function defaultValue(builder:IrBuilder, value:IrDefault, type:IrType):Null<IrValue> {
		var plain = switch type {
			case Nullable(element): element;
			default: type;
		};
		var made:Null<IrValue> = switch value {
			case NullDefault: switch type {
					case Nullable(_), Dyn, SharedRef, Obj(_): return builder.constNull(type);
					default: null;
				};
			case IntDefault(number): sameType(plain, I32) ? builder.constInt(number) : sameType(plain, F64)
				? builder.constFloat(number) : null;
			case FloatDefault(number): sameType(plain, F64) ? builder.constFloat(number) : null;
			case BoolDefault(flag): sameType(plain, Bool) ? builder.constBool(flag) : null;
		};
		return made == null ? null : widen(builder, made, type);
	}

	/**
	 * The functions the running module has that this build drops, which closures it stored may still call: those the last
	 * program had and this one (`present`, by name) lacks, lambdas retired by a rename among them. Retired functions an adapter
	 * now serves, functions moved for a changed signature (`moveChangedSignatures` guards those), and functions still `declared`
	 * that the build only does not reach, whose slots keep their code, are left out.
	 */
	function dropGuards(present:SymbolMap<Bool>, skip:SymbolMap<Bool>, declared:SymbolMap<Bool>,
			sources:SourceAnchors):Array<{
				name:String,
				description:String
			}> {
		var guards:Array<{name:String, description:String}> = [];
		for (name in cache.slots) {
			var nameId = SymbolTable.known(name);
			if ((!nameId.isNone() && (present.exists(nameId) || skip.exists(nameId) || declared.exists(nameId)))
				|| RetiredName.movedFrom(name) != null
				|| name == "__init"
				|| name.endsWith("." + IrProgramAssembler.LIVE_INITIALIZER))
				continue;
			// After a restore nothing says what the last program had, so every function no build has counts as dropped.
			var prevProgramNames = programNames;
			if (prevProgramNames != null && (nameId.isNone() || !prevProgramNames.exists(nameId)))
				continue;
			guards.push({name: name, description: describeDropped(name, cache.functionOf(name), sources)});
		}
		return guards;
	}

	static function describeDropped(name:String, fn:Null<IrFunction>, sources:SourceAnchors):String {
		if (!LambdaName.is(name))
			return '$name was deleted';
		var location = fn == null ? null : firstLocation(fn);
		if (location != null && sources.places(location.anchor))
			return 'a deleted lambda at ${sources.path(location.anchor)}:${sources.line(location.anchor) + location.line}';
		return 'a deleted lambda in ${LambdaName.outermost(name)}';
	}

	/**
	 * Lets the IR of function `name` go, keeping its signature (`HlFunctionCache.vacate`); its lowered code stays, since the
	 * module this assembler writes has it in the slot.
	 */
	function vacate(name:String):Void {
		var vacant = cache.vacate(name), lowered = published.entries.get(name);
		if (vacant != null && lowered != null)
			published.setEntry(name, lowered.from(vacant));
	}

	/** Where `fn`'s code starts. */
	static function firstLocation(fn:IrFunction):Null<compiler.ir.SourceProvenance.SourceLocation> {
		return fn.encodedBody().firstLocation();
	}

	/**
	 * The functions whose lowered code calls, or makes a closure of, the slot a function in `moved` left (see
	 * `moveChangedSignatures`), retired functions aside. Each is lowered again in the same build, wherever its source is, so
	 * it calls the function's new slot: a caller the edit did not touch, in another file say, would otherwise keep reaching
	 * the code left in the old slot. Removed callers keep their cached code and its old slot, whose adapter preserves
	 * the call for any closures that are still alive; their stale IR cannot be lowered against the new signature.
	 */
	function callersOfMoved(moved:Array<String>, tag:String, present:SymbolMap<Bool>):Array<String> {
		var oldSlots:Map<Int, Bool> = [];
		for (name in moved) {
			var lowered = published.entries.get(RetiredName.movedFunction(name, tag));
			if (lowered != null)
				oldSlots.set(lowered.fn.functionIndex, true);
		}
		var callers:Array<String> = [];
		for (name => entry in published.entries) {
			var nameId = SymbolTable.known(name);
			if (!nameId.isNone() && present.exists(nameId) && !RetiredName.is(name)
				&& referencesAny(entry.fn, oldSlots))
				callers.push(name);
		}
		std.Comparison.sort(callers);
		return callers;
	}

	static function referencesAny(fn:HlFunction, slots:Map<Int, Bool>):Bool {
		for (slot in fn.referencedSlots())
			if (slots.exists(slot))
				return true;
		return false;
	}

	/**
	 * Forgets every published symbol index. Interned object types record the slot of each method, so once
	 * the slot layout has moved they would point every method table at a neighbouring function; a module
	 * that cannot be patched must intern its types afresh against the new layout.
	 */
	function discardPublishedSymbols():Void {
		symbols = new HlSymbolTable();
		published = new HlPublishedFunctions();
		plannedObjects = new SymbolMap();
		liveChain++;
		publishedInts = 0;
		publishedFloats = 0;
		publishedStrings = 0;
		publishedTypes = 0;
		publishedGlobals = 0;
		retiredFields = new SymbolMap();
	}

	/**
	 * Whether every global `module` has past the published ones is a String constant or the value slot of an object type the
	 * build adds, which are the globals a patch can carry.
	 */
	function addsOnlyPatchableGlobals(module:HlCode):Bool {
		var constants:Map<Int, Bool> = [];
		for (constant in symbols.stringConstantGlobals())
			if (constant.global >= publishedGlobals)
				constants.set(constant.global, true);
		for (global in publishedGlobals...module.globals.length)
			if (!constants.exists(global)
				&& !(module.globals[global] >= publishedTypes && isObjectValueGlobal(module, global)))
				return false;
		return true;
	}

	/** Whether `global` is the value slot of the object or struct type it holds (`HlSymbolTable.internObject`). */
	static function isObjectValueGlobal(code:HlCode, global:Int):Bool
		return switch code.types[code.globals[global]] {
			case Object(_, _, value, _, _, _, _, _), Structure(_, value, _, _, _, _): value == global + 1;
			default: false;
		};

	static function sameNames(previous:Null<Array<String>>, next:Array<String>):Bool {
		if (previous == null || previous.length != next.length)
			return false;
		for (index in 0...next.length)
			if (previous[index] != next[index])
				return false;
		return true;
	}

	/**
	 * Checks the published objects' fields and methods against `program` for a patch, and gives fields added to an object
	 * the object's reserved slots. A patch keeps every published field where it is: one the program no longer has keeps
	 * its slot and is no longer read (it is retired, see `retiredFields`), and a reordered one keeps its slot, so neither
	 * needs anything. Each reason is a change a patch cannot make, for which the assembler publishes a fresh module:
	 *
	 * - a field whose type changed, or an added field when every reserved slot is taken, or one stored inline (a value
	 *   object) or laid out for natives;
	 * - a method the prototype must dispatch to: an added method that overrides one or is overridden, a removed one that
	 *   overrode one, or one the runtime calls by name (`toString` and its kind). An added method that nothing overrides
	 *   gets no prototype slot; calls reach it directly (`HlCallLower.addedMethodFunction`).
	 *
	 * The ABI plan catches the rest: objects added or removed, changed bases, interfaces or kinds, value objects and
	 * closure environments.
	 *
	 * `program` is this build's IR, not the cache's ordered functions: those keep functions the program no longer has,
	 * such as the initializer of fields an earlier patch added. `slots` is the build's function layout, which places the
	 * migrations.
	 */
	function planObjects(program:IrProgram, functions:SymbolMap<Bool>, slots:Map<String, Int>):ObjectPlan {
		var reasons:Array<AbiChange> = [],
			layout:HlObjectLayout = {fields: [], migrations: []},
			planned = new SymbolMap<IrObject>(),
			prepared = false,
			byId = new SymbolMap<IrObject>(),
			valueObjects = new SymbolMap<Bool>(),
			nativeVisible = new SymbolMap<Bool>();
		for (object in program.objects) {
			var published = symbols.objectDefinition(object.name);
			if (published == null
				|| object.isValue
				|| object.name.startsWith(compiler.semantic.LambdaName.ENVIRONMENT_PREFIX))
				continue;
			var objectId = SymbolTable.intern(object.name);
			var last = plannedObjects.get(objectId);
			if (last != null && compiler.ir.IrDeclarationEquality.sameObject(last, object))
				planned.set(objectId, object);
			else
				switch published.definition {
					case Object(_, _, _, _, methods, _, _, _):
						if (!prepared) {
							byId = new SymbolMap<IrObject>();
							valueObjects = new SymbolMap<Bool>();
							for (entry in program.objects) {
								var entryId = SymbolTable.intern(entry.name);
								byId.set(entryId, entry);
								if (entry.isValue)
									valueObjects.set(entryId, true);
							}
							// Runtime natives only reach standard library objects, so the program's own natives name the user's.
							nativeVisible = HlDeclarationLower.nativeVisibleObjects(program.objects, [program.natives]);
							reserveProgramTypes(program);
							prepared = true;
						}
						var found = reasons.length,
							added = layout.fields.length,
							prototype = [for (method in methods) symbols.string(method.name)];
						planObjectFields(object, published.index, valueObjects, nativeVisible, layout, reasons);
						planObjectMethods(object, prototype, program.objects, byId, reasons);
						if (reasons.length == found && layout.fields.length == added
							&& object.methods.all(method -> prototype.indexOf(method.name) >= 0))
							planned.set(objectId, object);
					default:
						continue;
				}
			var initializer = object.name + "." + IrProgramAssembler.LIVE_INITIALIZER;
			var initializerId = SymbolTable.known(initializer);
			if (!initializerId.isNone() && functions.exists(initializerId) && slots.exists(initializer))
				layout.migrations.push({type: published.index, className: object.name, initializer: initializer});
		}
		plannedObjects = planned;
		// Bases first, so a subclass's initializers see the fields of its base initialized.
		layout.migrations.sort((a, b) -> baseDepth(a.type) - baseDepth(b.type));
		return {reasons: reasons, layout: layout.fields.length > 0 || layout.migrations.length > 0 ? layout : null};
	}

	/**
	 * Reserves the types the program has, as lowering does and in its order: an added field can have a type the same patch
	 * adds (a new class), which needs an index before the type is laid out.
	 */
	function reserveProgramTypes(program:IrProgram):Void {
		for (enumDecl in program.enums)
			symbols.reserveEnum(enumDecl);
		for (interfaceDecl in program.interfaces)
			symbols.reserveInterface(interfaceDecl.name);
		for (object in program.objects)
			symbols.reserveObject(object.name);
	}

	/**
	 * Gives the fields `object` adds a reserved slot of its published type `type`, and records which of its published fields
	 * the program no longer has (`retiredFields`). A field it has again keeps its slot and is no longer retired.
	 */
	function planObjectFields(object:IrObject, type:Int, valueObjects:SymbolMap<Bool>,
			nativeVisible:SymbolMap<Bool>, layout:HlObjectLayout,
			reasons:Array<AbiChange>):Void {
		var objectId = SymbolTable.intern(object.name),
			native = object.nativeLayout != null || nativeVisible.exists(objectId),
			exhausted = false,
			present = new SymbolMap<Bool>();
		for (field in object.fields) {
			present.set(SymbolTable.intern(field.name), true);
			if (field.nativeLayout != null || compiler.ir.IrTypeTools.isIntegerStorage(field.type))
				native = true;
		}
		for (field in ownFields(type))
			if (!symbols.isReservedField(field)) {
				var name = symbols.string(field.name);
				var fieldId = SymbolTable.known(name);
				if (!fieldId.isNone() && present.exists(fieldId))
					retiredFields.remove(SymbolTable.intern(object.name + "." + name));
				else
					retiredFields.set(SymbolTable.intern(object.name + "." + name), true);
			}
		for (field in object.fields) {
			var fieldType = symbols.internObjectFieldType(field.type, valueObjects,
				compiler.ir.IrFieldStorage.scalar(field.type, field.nativeLayout)),
				slot = -1,
				own = ownFields(type);
			for (index in 0...own.length)
				if (symbols.string(own[index].name) == field.name)
					slot = index;
			if (slot >= 0) {
				if (own[slot].type != fieldType)
					reasons.push(ObjectFieldTypeChanged(object.name + "." + field.name));
				continue;
			}
			var stored = switch symbols.types[fieldType] {
				case Parameterized(kind, _): kind == compiler.backend.hl.HlType.Packed;
				default: false;
			};
			if (native || stored) {
				reasons.push(ObjectLayoutChanged(object.name));
				continue;
			}
			if (exhausted)
				continue;
			var assigned = symbols.assignReservedField(object.name, field.name, fieldType);
			if (assigned < 0) {
				exhausted = true;
				reasons.push(ObjectFieldReserveExhausted(object.name));
				continue;
			}
			layout.fields.push(object.name + "." + field.name);
		}
	}

	/** The fields the published object type `type` declares itself, as its definition has them now. */
	function ownFields(type:Int):Array<compiler.backend.hl.HlCode.HlObjectField>
		return switch symbols.types[type] {
			case Object(_, _, _, own, _, _, _, _): own;
			default: [];
		};

	/** Checks the methods `object` adds or removes against the ones its published type has (`published`). */
	function planObjectMethods(object:IrObject, published:Array<String>, objects:Array<IrObject>,
			byId:SymbolMap<IrObject>, reasons:Array<AbiChange>):Void {
		var inherited = object.base == null ? null : symbols.objectMethodSlots(ValueText.of(object.base));
		for (method in object.methods) {
			if (published.indexOf(method.name) >= 0)
				continue;
			var methodId = SymbolTable.known(method.name);
			var dispatched = runtimeMethods.indexOf(method.name) >= 0 || (inherited != null
				&& !methodId.isNone() && inherited.exists(methodId));
			if (!dispatched)
				for (other in objects)
					if (other != object && extendsObject(byId, other, object.name))
						for (overriding in other.methods)
							if (overriding.name == method.name)
								dispatched = true;
			if (dispatched)
				reasons.push(ObjectMethodDispatchChanged(object.name + "." + method.name));
		}
		for (name in published) {
			var kept = false;
			for (method in object.methods)
				if (method.name == name)
					kept = true;
			var nameId = SymbolTable.known(name);
			if (!kept && inherited != null && !nameId.isNone() && inherited.exists(nameId))
				reasons.push(ObjectMethodDispatchChanged(object.name + "." + name));
		}
	}

	/** Whether `object` extends the object named `base`, directly or through other bases of `byId`. */
	static function extendsObject(byId:SymbolMap<IrObject>, object:IrObject, base:String):Bool {
		var current:Null<IrObject> = object;
		while (current != null && current.base != null) {
			var parent = ValueText.of(current.base);
			if (parent == base)
				return true;
			var parentId = SymbolTable.known(parent);
			current = parentId.isNone() ? null : byId.get(parentId);
		}
		return false;
	}

	/** How many bases the published object type `type` has. */
	function baseDepth(type:Int):Int {
		var result = 0, current = type, searching = true;
		while (searching) {
			searching = false;
			switch symbols.types[current] {
				case Object(_, base, _, _, _, _, _, _):
					if (base >= 0) {
						result++;
						current = base;
						searching = true;
					}
				default:
			}
		}
		return result;
	}

	/**
	 * The stubs of `program` (`IrProgram.stubbedFunctions`) whose slot holds real code of the same signature: a method the build no
	 * longer reaches keeps the code it last had, as the published set only grows within a module identity, for the instances the
	 * running program made before (docs/design/LIVE_PRUNING.md).
	 */
	function retainedCode(program:IrProgram):Array<IrFunction> {
		var stubbed = program.stubbedFunctions;
		return [
			for (fn in program.functions)
				if (stubbed.exists(fn.symbol.symbolId()) && cache.userSlots.exists(fn.name)
				&& !stubs.exists(fn.symbol.symbolId())
				&& cache.signatureOf(fn.name) == HlFunctionCache.signature(fn)) fn
		];
	}

	/**
	 * The functions of `program` the module has code for that is not theirs: a stub a reached method replaces, or the code of one
	 * the last build did not reach, which edits since may have changed. Lowering trusts the rest.
	 */
	function enteringReach(program:IrProgram):Array<String> {
		var stubbed = program.stubbedFunctions, result:Array<String> = [];
		for (fn in program.functions) {
			if (!cache.userSlots.exists(fn.name) || stubbed.exists(fn.symbol.symbolId()))
				continue;
			if (stubs.exists(fn.symbol.symbolId()))
				result.push(fn.name);
			else if (programNames == null || !programNames.exists(fn.symbol.symbolId())) {
				var held = cache.functions.get(fn.symbol.symbolId());
				if (held == null || (held != fn && !compiler.ir.codec.IrFunctionStateEquality.same(held, fn)))
					result.push(fn.name);
			}
		}
		return result;
	}

	/** Records which of `functions`, now in the cache, are declaration stubs (`stubs`). */
	function noteStubs(functions:Array<IrFunction>, stubbed:compiler.core.Symbol.SymbolMap<Bool>):Void
		for (fn in functions)
			if (stubbed.exists(fn.symbol.symbolId()))
				stubs.set(fn.symbol.symbolId(), true);
			else
				stubs.remove(fn.symbol.symbolId());

	/** Of the regenerated functions, those that differ from their form in the resumed module, or that it does not have. */
	static function changedSinceResumed(regenerated:Array<String>, program:IrProgram,
			resumed:Map<String, std.bytes.Bytes>):Array<String> {
		var current = new SymbolMap<IrFunction>();
		for (fn in program.functions)
			current.set(fn.symbol.symbolId(), fn);
		var changed:Array<String> = [];
		for (name in regenerated) {
			var nameId = SymbolTable.known(name);
			var old = resumed.get(name), next = nameId.isNone() ? null : current.get(nameId);
			if (old == null || next == null)
				changed.push(name);
			else if (old.compare(compiler.ir.codec.IrBodyCodec.encode(next)) != 0)
				changed.push(name);
		}
		return changed;
	}

	/**
	 * Gives every function of `module` that was kept from an earlier build (`HlCode.relocations`) the indices this build's tables
	 * give it. Each one whose indices did not move stays the object it was.
	 */
	static function materialize(module:HlCode):Void {
		var relocations = module.relocations;
		if (relocations == null)
			return;
		var remap = new HlSymbolRequest.HlRemap(), functions = module.functions;
		for (position in 0...functions.length)
			functions[position] = relocations.materialize(position, remap);
		module.relocations = null;
	}

	/**
	 * `movesSlot`: whether a function whose signature changed takes a new slot (`PatchPlanner.movesOnSignatureChange`), told from
	 * `program` alone when not given. `resumed`: the
	 * functions of the module a session resumed from (`SessionState.rehydrationBaseline`), encoded as this assembler's cache held
	 * them; a regenerated function equal to its resumed form is not a change. `verified`: `program` as the build's verification
	 * prepared it, which the adapters made here are checked against; prepared again when one is made without it. It is not kept: the
	 * assemblers of the revisions a session can take back would each hold a program.
	 */
	public function assemble(program:IrProgram, regenerated:Array<String>, decision:PatchDecision,
			?movesSlot:(name:String) -> Bool, ?resumed:Map<String, std.bytes.Bytes>,
			?verified:IrVerifyProgram,
			?programChange:compiler.ir.pipeline.IrFunctionStages.ProgramChange):HlAssemblyResult {
		var startedAt = Clock.unixTime() * 1000.0, sources = this.sources ?? new SourceAnchors([]);
		// An assembly for another backend to lower again keeps what its session's plain builds lowered (`HlSessionProgram`), from the
		// process's second one.
		var forBackend = keepsProgram && !livePatching && !initialized;
		if (forBackend && !layoutOnly && queries == null && program is HlSessionProgram) {
			var held = (cast program:HlSessionProgram).queries;
			if (held.backendAssemblies++ > 0) {
				queries = held;
				checkReuse = held.database.checkReuse;
			}
		}
		// Runtime calls the lowering writes a fast path for go through one helper each (`IrSharedRuntimeCalls`); a helper this module
		// has not published yet is new code, which a patch must carry. A function that is the same object keeps the form the last
		// build gave it, so the states a live session keeps to take back share it instead of each holding its own.
		var consumes = consumesProgram && !keepsProgram && !livePatching && queries == null && !checkReuse,
			isPlain = !livePatching && !initialized,
			shared = compiler.backend.hl.IrSharedRuntimeCalls.apply(program, queries, checkReuse, consumes,
				isPlain ? programChange : null);
		program = shared.program;
		var activeChange = shared.change;
		var reload = switch decision {
			case Patch: false;
			case ReloadDomain(_): true;
			case Reject(diagnostics): throw new InternalError(diagnostics.join("; "));
		};
		var plain = !livePatching && !initialized,
			live = livePatching && initialized && !reload,
			retained = live ? retainedCode(program) : [];
		if (retained.length > 0) {
			var withheld = new SymbolMap<Bool>();
			for (fn in retained)
				withheld.set(fn.symbol.symbolId(), true);
			program = program.copy();
			program.functions = [for (fn in program.functions) if (!withheld.exists(fn.symbol.symbolId())) fn];
		}
		var present:Null<SymbolMap<Bool>> = null;
		if (!plain) {
			var presentMap = new SymbolMap<Bool>();
			for (fn in program.functions)
				presentMap.set(fn.symbol.symbolId(), true);
			present = presentMap;
		}
		// The cache holds each function as this rewrite left it, so a resumed function is compared in that form.
		regenerated = resumed == null ? regenerated.copy() : changedSinceResumed(regenerated, program, resumed);
		if (live && present != null) {
			// A function the build does not reach keeps its slot and its code: it is not lowered again, whatever was regenerated.
			regenerated = [for (name in regenerated)
				if ({var id = SymbolTable.known(name);
			!id.isNone() && present.exists(id);
			}) name];
			var listedRegenerated = new SymbolMap<Bool>();
			for (name in regenerated)
				listedRegenerated.set(SymbolTable.intern(name), true);
			for (name in enteringReach(program)) {
				var nameId = SymbolTable.known(name);
				if (nameId.isNone() || !listedRegenerated.exists(nameId))
					regenerated.push(name);
			}
		}
		for (name in shared.helpers)
			if ((plain || !cache.userSlots.exists(name)) && regenerated.indexOf(name) < 0)
				regenerated.push(name);
		var guards:Array<{name:String, description:String}> = [];
		if (initialized && !reload && present != null) {
			var tag = ValueText.of(lastRevision() + 1);
			var own:Null<compiler.abi.RuntimeAbi.RuntimeAbiDescriptor> = null;
			var moves = moveChangedSignatures(program, tag, movesSlot ?? name -> {
				var abi = own ?? compiler.abi.RuntimeAbi.describe(program);
				own = abi;
				PatchPlanner.movesOnSignatureChange(name, null, abi);
			}, verified);
			var listed = new SymbolMap<Bool>();
			for (name in regenerated)
				listed.set(SymbolTable.intern(name), true);
			function regenerate(name:String):Void {
				var nameId = SymbolTable.intern(name);
				if (!listed.exists(nameId)) {
					listed.set(nameId, true);
					regenerated.push(name);
				}
			}
			regenerated = regenerated.copy();
			for (name in moves.moved)
				regenerate(name);
			for (name in moves.adapted)
				regenerate(name);
			if (moves.moved.length > 0)
				for (name in callersOfMoved(moves.moved, tag, present))
					regenerate(name);
			var declared = program.prunedFunctions.copy();
			for (fn in retained)
				declared.set(fn.symbol.symbolId(), true);
			var adaptedSet = new SymbolMap<Bool>();
			for (name in moves.adapted)
				adaptedSet.set(SymbolTable.intern(name), true);
			guards = moves.guards.concat(dropGuards(present, adaptedSet, declared, sources));
		}
		// Once this patch applies, no closure the running module holds reaches a guard: the runtime refuses the patch while one
		// does, and the new code calls none. So a guard keeps its slot, stable ID, signature and the code the module has in the
		// slot, but not its IR.
		for (guard in guards)
			vacate(guard.name);
		var publishedSlots = cache.slots.length;
		if (!plain) {
			cache.update(program.functions);
			noteStubs(program.functions, program.stubbedFunctions);
		}
		var ordered = new IrProgram(program.entryPoint);
		ordered.natives = program.natives;
		ordered.cNatives = program.cNatives;
		ordered.objects = program.objects;
		ordered.interfaces = program.interfaces;
		ordered.enums = program.enums;
		ordered.staticFields = program.staticFields;
		ordered.classIds = program.classIds;
		ordered.functions = plain ? program.functions : cache.ordered();
		IrProgramIndex.of(ordered).adopt(IrProgramIndex.of(program));
		// A fresh module needs no retired function (see `moveChangedSignatures` and `renameLambdas`), and no function this
		// program dropped (`dropGuards`): only closures of the running module call them. Lowering their stale code again could
		// fail, as it names functions whose signatures changed and objects this program no longer has (a dropped lambda's
		// environment).
		function startFresh():Void {
			discardPublishedSymbols();
			// A fresh module keeps nothing of the running one's code: the stubs withheld for it are the functions' code again.
			var presentMap = present;
			if (retained.length > 0 && presentMap != null) {
				cache.update(retained);
				noteStubs(retained, program.stubbedFunctions);
				for (fn in retained)
					presentMap.set(fn.symbol.symbolId(), true);
				retained = [];
			}
			cache.dropRetired(name -> {
				var p = present;
				RetiredName.is(name) || (p != null && {
					var id = SymbolTable.known(name);
					id.isNone() || !p.exists(id);
				});
			});
			ordered.functions = cache.ordered();
		}
		var reuseLowered = initialized && !reload;
		var layoutReasons:Array<String> = [];
		// A domain reload rediscovers native imports without preserving their old slots.
		// Cached object prototypes contain absolute function indices, just like opcodes.
		if (initialized && reload)
			startFresh();
		var cachePreparedAt = Clock.unixTime() * 1000.0;
		var previousNatives = runtimeNatives;
		// A live build adds to the published natives those of the functions it lowers again, so it keeps no function's.
		var nativeUses = queries == null || livePatching ? null : queries.natives;
		var changedNatives:Array<String> = [];
		var prevTables = plain && !reuseLowered ? loweredTables : null,
			prevDecls = prevTables == null ? null : prevTables.declarations,
			prevFns = prevTables == null ? null : prevTables.programFunctions,
			namesMatchPrev = false;
		var toldChange = (plain && !reuseLowered && activeChange != null && prevTables != null
			&& prevFns != null && prevFns.length == ordered.functions.length
			&& activeChange.previous != 0 && activeChange.previous == prevTables.inputProducer
			&& activeChange.previousPositions == null && activeChange.current != null
			&& activeChange.prefix == ordered.functions.length) ? activeChange : null;
		if (reuseLowered && previousNatives.length > 0) {
			var extended = HlNativeLower.extendRuntimeNatives(previousNatives, ordered, regenerated, nativeUses);
			runtimeNatives = extended.natives;
			changedNatives = extended.changed;
		} else if (prevDecls != null && prevFns != null && prevFns.length == ordered.functions.length) {
			var changedFns:Array<IrFunction> = [],
				fns = ordered.functions,
				sameOrder = true;
			var toldDirty = toldChange == null ? null : toldChange.current;
			if (toldDirty != null) {
				for (i in toldDirty) {
					var fn = fns[i], prev = prevFns[i];
					if (fn == prev)
						continue;
					if (fn.name != prev.name)
						sameOrder = false;
					changedFns.push(fn);
				}
			} else {
				for (i in 0...fns.length) {
					var fn = fns[i], prev = prevFns[i];
					if (fn == prev)
						continue;
					if (fn.name != prev.name)
						sameOrder = false;
					changedFns.push(fn);
				}
			}
			namesMatchPrev = sameOrder;
			if (prevDecls.sameProgramNatives(ordered.natives)
				&& (changedFns.length == 0
				|| (changedFns.length < fns.length
				&& HlNativeLower.carryRuntimeNatives(prevDecls.runtimeNativesByName, changedFns, nativeUses))))
				runtimeNatives = prevDecls.runtimeNatives;
			else
				runtimeNatives = HlNativeLower.discoverRuntimeNatives(ordered, nativeUses);
		} else if (layoutOnly) {
			// The C backend already registered its synthesized runtime natives via CRuntimeNatives.ensure.
			runtimeNatives = ordered.natives.copy();
		} else
			runtimeNatives = HlNativeLower.discoverRuntimeNatives(ordered, nativeUses);
		// New runtime imports shift every function slot, and the published code calls a changed one as it was. Publish a fresh
		// module, never reuse opcodes or patch a live module with the old natives.
		if (reuseLowered && (runtimeNatives.length != previousNatives.length || changedNatives.length > 0)) {
			reload = true;
			var known = new SymbolMap<Bool>();
			for (native in previousNatives)
				known.set(SymbolTable.intern(native.name), true);
			var added = [for (native in runtimeNatives)
				if ({var id = SymbolTable.known(native.name);
			id.isNone() || !known.exists(id);
			}) native.name];
			if (added.length > 0)
				layoutReasons.push('runtime natives added: ' + added.join(", "));
			if (changedNatives.length > 0)
				layoutReasons.push('runtime natives changed: ' + changedNatives.join(", "));
			reuseLowered = false;
			startFresh();
			runtimeNatives = HlNativeLower.discoverRuntimeNatives(ordered, nativeUses);
		}
		// The natives of C calls sit with the runtime natives, before every function slot. When they change, every function slot
		// moves, so publish a fresh module.
		var nextDispatch = [for (native in HlNativeLower.discoverCNatives(ordered)) native.name];
		if (reuseLowered && !sameNames(dispatchNatives, nextDispatch)) {
			reload = true;
			layoutReasons.push("C call natives");
			reuseLowered = false;
			startFresh();
			runtimeNatives = HlNativeLower.discoverRuntimeNatives(ordered, nativeUses);
		}
		dispatchNatives = nextDispatch;
		// The natives come first, then the functions: a plain build goes on from the last one's slots, a live one from its module's.
		var slots:Null<HlFunctionSlots> = null;
		function slotLayout():Map<String, Int> {
			var names = [for (native in runtimeNatives) native.name].concat(nextDispatch);
			if (!plain) {
				var next = 0;
				return [for (name in names.concat(cache.slots)) name => next++];
			}
			for (fn in ordered.functions)
				names.push(fn.name);
			var previous = prevTables, made = HlFunctionSlots.of(names, previous == null ? null : previous.slots);
			slots = made;
			return made.indices;
		}
		var layout:Map<String, Int>;
		if (prevTables != null && prevDecls != null && namesMatchPrev && runtimeNatives == prevDecls.runtimeNatives
			&& sameNames([for (native in prevDecls.dispatchNatives) native.name], nextDispatch)) {
			slots = prevTables.slots;
			layout = prevTables.slots.indices;
		} else
			layout = slotLayout();
		if (reuseLowered)
			for (fn in ordered.functions) {
				var previous = published.entries.get(fn.name);
				if (previous != null && previous.fn.functionIndex != layout.get(fn.name)) {
					reload = true;
					layoutReasons.push('slot of ${fn.name} moved from ${previous.fn.functionIndex} to ${layout.get(fn.name)}');
					reuseLowered = false;
					startFresh();
					layout = slotLayout();
					break;
				}
			}
		var objectReasons:Array<AbiChange> = [],
			objectLayout:Null<HlObjectLayout> = null;
		if (reuseLowered) {
			var presentFunctions = present;
			if (presentFunctions == null)
				throw new InternalError("Expected present function map when reusing lowered functions");
			var planned = planObjects(program, presentFunctions, layout);
			if (planned.reasons.length > 0) {
				reload = true;
				objectReasons = planned.reasons;
				reuseLowered = false;
				startFresh();
				layout = slotLayout();
			} else {
				objectLayout = planned.layout;
				// A reserved slot named redefines its object's type, which the last sections read as it was.
				if (objectLayout != null && objectLayout.fields.length > 0)
					published.serial = 0;
			}
		}
		var changed:Array<String> = [];
		if (initialized)
			for (name in regenerated)
				if (cache.userSlots.exists(name) && layout.exists(name))
					changed.push(name);
		std.Comparison.sort(changed);
		var addsFunctions = initialized && !reload && cache.slots.length > publishedSlots;
		if (keepsProgram)
			lastProgram = ordered;
		if (livePatching && !reuseLowered) {
			published = new HlPublishedFunctions();
			liveChain++;
		}
		var relowered = regenerated.copy();
		if (present != null && pendingRenames.length > 0) {
			var listedForLowering = new SymbolMap<Bool>();
			for (name in regenerated)
				listedForLowering.set(SymbolTable.intern(name), true);
			for (name in afterRenames(present)) {
				var nameId = SymbolTable.known(name);
				if (nameId.isNone() || !listedForLowering.exists(nameId))
					relowered.push(name);
			}
		}
		var isRetired:(String) -> Bool = if (present == null) {
			(_:String) -> false;
		} else {
			var presentNonNull:SymbolMap<Bool> = present;
			name -> {
				var id = SymbolTable.known(name);
				RetiredName.is(name) || id.isNone() || !presentNonNull.exists(id);
			};
		};
		var lowered = HlLower.lowerStableMeasured(ordered, symbols, layout, relowered, runtimeNatives, fieldReserve,
			developmentMetadata,
			livePatching ? published : null, irVerified,
			livePatching,
			isRetired, checkReuse,
			sources, liveChain,
			queries, livePatching ? null : loweredTables,
			consumes ? IrFunction.soleBodies(ordered.functions) : null,
			livePatching ? null : manifestInputs, slots, plain ? activeChange : null, layoutOnly),
			module = lowered.code;
		// A backend that reads the module reads dense functions, with the indices this build's tables give them.
		if (forBackend && !layoutOnly && queries != null)
			materialize(module);
		if (!livePatching && !layoutOnly)
			loweredTables = lowered.tables;
		reusedFunctions = lowered.reusedFunctions;
		movedFunctions = lowered.movedFunctions;
		var loweredAt = Clock.unixTime() * 1000.0;
		// A running module can take new String constants and the value slots of new object types but no other global, so a
		// build that adds any other publishes a fresh module. The ABI plan already asks for that when a static field is added; this guards the rest.
		if (initialized && !reload && !addsOnlyPatchableGlobals(module)) {
			reload = true;
			layoutReasons.push('globals $publishedGlobals -> ${module.globals.length} add more than String constants and new types');
		}
		var baseInts = publishedInts,
			baseFloats = publishedFloats,
			baseStrings = publishedStrings,
			baseTypes = publishedTypes,
			baseGlobals = publishedGlobals;
		publishedInts = module.ints.length;
		publishedFloats = module.floats.length;
		publishedStrings = module.strings.length;
		publishedTypes = module.types.length;
		publishedGlobals = module.globals.length;
		// A build that changes nothing the running module holds (a resumed session warming up, a save that only touched
		// what lowering ignores) is the published revision again: a new revision would carry no patch, and the runtime
		// can only reach a revision without a patch by reloading.
		var baseRevision = revision;
		// Nothing changes `present` from here on, and a later build makes a map of its own.
		if (present != null)
			programNames = present;
		var renames = reload ? [] : pendingRenames;
		pendingRenames = [];
		var unchanged = initialized && !reload && changed.length == 0 && !addsFunctions
			&& objectLayout == null && baseInts == publishedInts
			&& baseFloats == publishedFloats && baseStrings == publishedStrings && baseTypes == publishedTypes
			&& baseGlobals == publishedGlobals;
		if (!unchanged)
			revision = lastRevision() + 1;
		if (!plain)
			initialized = true;
		return {
			module: module,
			unchanged: unchanged,
			baseRevision: baseRevision,
			changedFunctions: changed,
			guards: reload ? [] : guards,
			renames: renames,
			functionIndices: layout,
			requiresReload: reload,
			layoutReasons: layoutReasons,
			objectReasons: objectReasons,
			objectLayout: reload ? null : objectLayout,
			revision: revision,
			cachePreparationMs: cachePreparedAt - startedAt,
			loweringMs: loweredAt - cachePreparedAt,
			publicationMs: Clock.unixTime() * 1000.0 - loweredAt,
			verificationMs: lowered.metrics.verificationMs,
			metadataMs: lowered.metrics.metadataMs,
			functionLoweringMs: lowered.metrics.functionsMs,
			debugAssemblyMs: lowered.metrics.debugMs,
			lowerFinalizationMs: lowered.metrics.finalizationMs,
			allocationPhases: lowered.metrics.allocationPhases,
			manifestPlan: lowered.manifestPlan,
			manifestDigests: lowered.manifestDigests
		};
	}
}
