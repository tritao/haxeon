package compiler.backend.hl.lower;

import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrSymbol;
import compiler.ir.passes.arrays.IrBoundsCheckElimination;
import compiler.ir.passes.objects.IrStructureAccess;
import compiler.ir.passes.scalars.IrScalarClosures;
import compiler.ir.IrTypeTools;
import compiler.core.PeakProbe;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.backend.hl.incremental.HlSymbolRequest.HlRuntimeHeader;
import compiler.backend.hl.lower.HlLoweringDecisions.HlCallKind;
import compiler.backend.hl.lower.HlLoweringDecisions.InlineValueSlot;
import compiler.backend.hl.lower.HlLoweringDecisions.CValueCode;
import compiler.backend.hl.lower.HlLoweringDecisions.DirectCNative;
import compiler.backend.hl.lower.HlLoweringDecisions.ValueArrayAccessSymbols;
import compiler.ir.IrPosition;
import compiler.ir.IrArrayNatives;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeIds;
import compiler.ir.IrValueId;
import compiler.backend.hl.HlCode;
import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.HlBody;
import compiler.backend.hl.HlBody.HlBodyBuilder;
import compiler.backend.hl.HlFunction;
import compiler.backend.hl.HlOp;
import compiler.backend.hl.HlFunction.HlDebugLocation;
import compiler.backend.hl.HlCode.HlDebugSection;
import std.compression.Lz4Block;
import compiler.backend.hl.HlType;
import compiler.backend.hl.HlWriter;
import compiler.backend.hl.incremental.HlSymbolTable;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrCNative;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.IrVerifier;
import compiler.backend.hl.incremental.HlSymbolRequest;
import compiler.backend.hl.incremental.HlSymbolRequest.HlRemap;
import compiler.core.AllocationMeter;
import compiler.core.AllocationMeter.PhaseAllocation;
import compiler.core.Parallel;
import compiler.backend.hl.lower.HlLowerOverlay.HlLowerMerger;
import compiler.backend.hl.lower.HlLowerOverlay.HlWorkerFactLog;
import compiler.backend.hl.lower.HlLowerOverlay.HlWorkerLog;
import compiler.backend.hl.lower.HlLowerOverlay.HlWorkerRequestLog;

typedef HlLowerMetrics = {
	final allocationPhases:Array<PhaseAllocation>;
	final verificationMs:Float;
	final metadataMs:Float;
	final functionsMs:Float;
	final debugMs:Float;
	final finalizationMs:Float;
}

typedef MeasuredHlCode = {
	/** The tables a relocatable lowering relocated its functions into, for the next build to extend; null for any other. */
	final tables:Null<compiler.backend.hl.incremental.HlRelocations.HlLoweredTables>;

	/** How many functions were kept from the cache instead of lowered. */
	final reusedFunctions:Int;

	/** How many of them got other indices than they were lowered with. */
	final movedFunctions:Int;

	final code:HlCode;
	final metrics:HlLowerMetrics;
	final manifestPlan:Null<compiler.backend.hl.persistence.HlSectionManifest.HlManifestPlan>;
	final manifestDigests:Null<compiler.backend.hl.persistence.HlSectionManifest.HlManifestDigests>;
}

/** Lowers verified SSA IR into indexed HashLink types, registers, and opcodes. */
class HlLower {
	@:processWide("the arguments of every function type without any: IR types are values, never changed")
	static final EMPTY_IR_TYPES:Array<IrType> = [];
	static inline final PARALLEL_MIN_FUNCTIONS = 64;
	static inline final PARALLEL_RELOCATABLE_MIN_FUNCTIONS = 512;
	static inline final PARALLEL_RELOCATE_MIN_FUNCTIONS = 64;
	static final SKIPPED_FUNCTION = HlFunction.ofBody(0, 0, [], HlBody.EMPTY, null, []);
	static final SKIPPED_LOWERED = new compiler.backend.hl.incremental.HlLoweredFunction("", null, SKIPPED_FUNCTION,
		compiler.backend.hl.incremental.HlRequestList.EMPTY);

	final code:HlCode;
	final symbols:HlSymbolTable;
	/** Non-null on parallel workers: intercepts `intern*` calls into a per-function overlay over read-only `symbols`. */
	var overlay:Null<HlLowerOverlay> = null;

	/** Non-null on parallel relocatable workers: records `HlSymbolRequest`s into a per-worker log for Phase 3 replay. */
	var requestLog:Null<HlWorkerRequestLog> = null;

	/** Non-null on parallel relocatable workers with memos: records `HlLoweringView` fact reads for Phase 3 replay. */
	var factLog:Null<HlWorkerFactLog> = null;
	/** Every function's index by name: the layout the assembler gave, which lowering extends with the natives it lacks. */
	final functionIndices:Map<String, Int>;

	/** Optional `IrSymbol.id` index over `functionIndices`, built on full lowerings and shared read-only with workers. */
	var functionIndicesBySymbolId:Null<Map<Int, Int>> = null;

	var objectTypeIndices:Map<String, Int> = [];
	var objectTypeIndicesById:Null<SymbolMap<Int>> = null;

	/** Everything lowering a function may learn about an object type; see `HlLoweringView`. */
	final view:HlLoweringView;

	/** The requests the function being lowered makes, when lowering records them. */
	var recordedKeys:Null<Array<Int>>;

	/** The answers of `recordedKeys`, in step. */
	var recordedAnswers:Array<Int> = [];

	/** The numbers requests are recorded under (`HlRequestKeys`): the session's, or this lowering's own. */
	final requestKeys:compiler.backend.hl.incremental.HlRequestKeys;

	/** The next label `freshLabel` gives, past the function's last block id. */
	var nextLabel = 0;

	/** The tables of the function being lowered, their storage kept from one function to the next. */
	final scratch = new HlLowerScratch();

	/** The body of the function being lowered (`lowerFunction`), null before the first; its methods read it through `requireBody`. */
	var body:Null<IrBody> = null;

	/**
	 * The bodies this lowering consumes, those only one function holds (`IrFunction.soleBodies`): each is let go once its function is
	 * lowered (`IrBody.release`). Null when the program is read again.
	 */
	var consumed:Null<runtime.ObjectMap<IrBody, Bool>> = null;

	/** The row `lowerFunction` is lowering, which a lowering error names. */
	var loweringRow = -1;

	/** `allocateTemporary`, made once: the scalar locals of each function take their registers through it. */
	final allocateRegister:(IrType) -> Int;

	/** Reusable register list for `operandRegisters` (always consumed immediately by the caller). */
	final operandRegisterScratch:Array<Int> = [];

	/**
	 * A lowering for an assembly that does not trust its cache records each function's requests and keeps the functions as
	 * lowered (`HlCode.relocations`), for the sections to name what they use by key and a later build to keep them. A live
	 * build, which trusts its cache, and a lowering by itself (`lower`) do neither.
	 */
	final relocatable:Bool;

	/** Whether this lowering builds a sectioned module (`lowerStableMeasured`), which needs identity `HlRelocations`. */
	final sectioned:Bool;

	/**
	 * The run of live builds this one belongs to (`HlRelocations.chain`): a live build's functions keep their slots and indices,
	 * so they have identity relocations, and its sections are kept from the last build of the run.
	 */
	final liveChain:Int;

	/** The requests this build answers otherwise than the build whose tables it extends (`HlRequestAnswers.refresh`). */
	var refreshed:Null<Array<Bool>> = null;

	/** The answers the requests get in this build's tables. */
	var answers:Null<compiler.backend.hl.incremental.HlRequestAnswers> = null;

	/** Where this build's tables hold the indices of the function being relocated. */
	final remap = new HlRemap();

	/** A live build's published functions, kept by name instead of lowered again (`trustCache`); filled with this build's at the end. */
	final published:Null<compiler.backend.hl.incremental.HlPublishedFunctions>;

	/** The tables the last plain build relocated its functions into, which this one extends when they fit (`HlLoweredTables`). */
	final previousTables:Null<compiler.backend.hl.incremental.HlRelocations.HlLoweredTables>;

	/** The slots `functionIndices` are from, in a plain build; a build that has none makes tables no other extends. */
	var slots:Null<compiler.backend.hl.incremental.HlFunctionSlots> = null;

	/** End-to-end `ProgramChange` describing which functions changed since the previous build. */
	var programChange:Null<compiler.ir.pipeline.IrFunctionStages.ProgramChange> = null;

	/** The tables this build relocated its functions into, once lowered; null unless it is relocatable. */
	var loweredTables:Null<compiler.backend.hl.incremental.HlRelocations.HlLoweredTables> = null;

	/** Optional manifest inputs for O(changed) dirty-section skipping on plain builds. */
	final manifestInputs:Null<compiler.backend.hl.persistence.HlSectionManifest.HlManifestInputs>;

	var manifestPlan:Null<compiler.backend.hl.persistence.HlSectionManifest.HlManifestPlan> = null;
	var manifestDigests:Null<compiler.backend.hl.persistence.HlSectionManifest.HlManifestDigests> = null;

	/**
	 * What the steps around lowering work out from each function, kept in the session's database (`HlFunctionQueries`), with what a
	 * plain build's lowering made of each function.
	 */
	final queries:Null<compiler.backend.hl.incremental.HlFunctionQueries>;

	/** How many functions this build took from the cache. */
	public var reusedFunctions = 0;

	/** How many of those got other indices than they were lowered with. */
	public var movedFunctions = 0;

	final checkingLinks:Bool;

	/** `--check-reuse` on a build that trusts its cache: every kept function is lowered again and compared. */
	final checkingTrust:Bool;

	/** Kept functions whose code is frozen on purpose (retired by a signature change, or dropped from the program): check mode leaves them be. */
	final frozen:Null<(String) -> Bool>;

	/** Kept functions check mode could not lower again, with the missing object or field. */
	final skippedKept:Array<String> = [];

	/** Kept functions check mode skipped in this process, and whether it said so yet: a check-mode report, given once a process. */
	@:processWide("a check-mode diagnostic, reported once per process; never part of a module")
	public static var skippedKeptTotal = 0;

	@:processWide("a check-mode diagnostic, reported once per process; never part of a module")
	static var reportedSkips = false;

	/** The owner `Class.field` was found on, by `Class.field`, for the field slot request. */
	var interfaceBases:Map<String, Array<String>> = [];

	var enumTypeIndices:Map<String, Int> = [];
	var enumTypeIndicesById:Null<SymbolMap<Int>> = null;
	final cNatives:Map<Int, IrCNative>;

	/** The runtime natives that are closure receiver queries (`IrScalarClosures.RECEIVER_QUERY`), by name symbol id. */
	final receiverQueries:Map<Int, Bool>;

	/** Runtime natives inlined directly in `lowerCall` (`__string_utf8_length`, `__string_byte_at`, `__bytes_held`), by name symbol id. */
	final inlineRuntimeNatives:Map<Int, String>;

	/**
	 * The names of the fields some class stores in slots of an inline layout (a nullable scalar's flag and payload, ADR 0023): a
	 * class instance has no slot of that name, so only `__reflect_field` reads them, never `ODynGet`.
	 */
	final slotFieldNames:Map<String, Bool>;
	final cCallNatives:Array<IrNative> = [];
	final preparedRuntimeNatives:Null<Array<IrNative>>;

	/** Lowers `program` by itself; its locations are placed in `sources`, which IR made from a compiler's modules needs. */
	public static function lower(program:IrProgram, ?indices:Map<String, Int>,
			?sources:compiler.core.SourceAnchor.SourceAnchors):HlCode {
		IrVerifier.verify(program);
		var lowerer = new HlLower(program, new HlSymbolTable(), null);
		if (sources != null)
			lowerer.code.sources = sources;
		var code = lowerer.lowerProgram(program);
		if (indices != null)
			for (name => index in lowerer.functionIndices)
				indices.set(name, index);
		return code;
	}

	public static function lowerStableMeasured(program:IrProgram, symbols:HlSymbolTable, indices:Map<String, Int>,
			?regenerated:Array<String>, ?runtimeNatives:Array<IrNative>, fieldReserve:Int = 0,
			developmentMetadata:Bool = true,
			?published:compiler.backend.hl.incremental.HlPublishedFunctions, irVerified:Bool = false,
			trustCache:Bool = false, ?frozen:(String) -> Bool, checkReuse:Bool = false,
			?sources:compiler.core.SourceAnchor.SourceAnchors, liveChain:Int = 0,
			?queries:compiler.backend.hl.incremental.HlFunctionQueries,
			?previousTables:compiler.backend.hl.incremental.HlRelocations.HlLoweredTables,
			?consumed:runtime.ObjectMap<IrBody, Bool>,
			?manifestInputs:compiler.backend.hl.persistence.HlSectionManifest.HlManifestInputs,
			?slots:compiler.backend.hl.incremental.HlFunctionSlots,
			?programChange:compiler.ir.pipeline.IrFunctionStages.ProgramChange):MeasuredHlCode {
		var startedAt = Sys.time() * 1000.0;
		var allocationAtStart = AllocationMeter.sample();
		var affected = regenerated;
		var cacheEmpty = published == null || !published.entries.iterator().hasNext();
		// A build's final IR is verified where it is made (`IrPipeline.target`), once, whatever the backend, and so are the adapters
		// the assembler makes for retired slots (`HlModuleAssembler.moveChangedSignatures`).
		if (!irVerified)
			if (!trustCache || regenerated == null || cacheEmpty) {
				// A frozen function (a retired signature, or a lambda the program dropped) is code the running module holds for
				// its closures: the objects it names may be gone from the program, so it is lowered against the published types
				// and not verified against this program.
				if (frozen != null) {
					var selected:Map<String, Bool> = [];
					for (fn in program.functions)
						if (!frozen(fn.name))
							selected.set(fn.name, true);
					IrVerifier.verifyFunctions(program, selected);
				} else
					IrVerifier.verify(program);
			} else {
				// Only regenerated functions are lowered again. Every other function's IR compared equal, provenance included, so its
				// cached lowering is still exact: its locations count from their declarations, which the writer places.
				var selected:Map<String, Bool> = [];
				for (name in regenerated)
					selected.set(name, true);
				IrVerifier.verifyFunctions(program, selected);
			}
		var verifiedAt = Sys.time() * 1000.0,
			allocationAfterVerification = AllocationMeter.sample(),
			relocatable = !trustCache && (queries != null || checkReuse),
			lowerer = new HlLower(program, symbols, indices, affected, runtimeNatives, fieldReserve,
				developmentMetadata, published, trustCache, frozen, checkReuse, sources, relocatable,
				liveChain, queries, previousTables, true, null, manifestInputs);
		lowerer.consumed = consumed;
		lowerer.slots = slots;
		lowerer.programChange = programChange;
		var code = lowerer.lowerProgram(program);
		return {
			code: code,
			tables: lowerer.loweredTables,
			reusedFunctions: lowerer.reusedFunctions,
			movedFunctions: lowerer.movedFunctions,
			manifestPlan: lowerer.manifestPlan,
			manifestDigests: lowerer.manifestDigests,
			metrics: {
				allocationPhases: [
					AllocationMeter.delta("backend-verification", allocationAtStart, allocationAfterVerification)
				].concat(lowerer.allocationPhases),
				verificationMs: verifiedAt - startedAt,
				metadataMs: lowerer.metadataMs,
				functionsMs: lowerer.functionsMs,
				debugMs: lowerer.debugMs,
				finalizationMs: lowerer.finalizationMs
			}
		};
	}

	/** The cache is the caller's word: every entry not named in `regenerated` is kept as it is (live patching), with no IR comparison, and the entries made carry no requests. */
	final trustCache:Bool;

	/** Reserved slots a live build gives each object that can take fields later (see `reservedSlots`). */
	final fieldReserve:Int;

	/** What a lowered function depends on besides the program and the tables: the settings it is lowered with. */
	final settings:String;

	/** HashLink field indices by `object.field`, resolved against the types this build publishes. */
	/** The slot of an object field and the object that declares it, by type name then field name: a lookup makes no key string. */
	final fieldSlots:SymbolMap<Map<Int, {index:Int, owner:String}>> = new SymbolMap();

	/** Objects a native signature reaches, which keep the layout the natives were built against (see `reservedSlots`). */
	var nativeVisible = new SymbolMap<Bool>();

	final regenerated = new SymbolMap<Bool>();
	final developmentMetadata:Bool;

	final typedInterfaces:HlTypedMethodTables;
	final pureNativeCalls:Map<Int, Bool>;
	var metadataMs = 0.0;
	var functionsMs = 0.0;
	var debugMs = 0.0;
	var finalizationMs = 0.0;
	var allocationPhases:Array<PhaseAllocation> = [];

	function new(program:Null<IrProgram>, symbols:HlSymbolTable, indices:Null<Map<String, Int>>,
			?regenerated:Array<String>,
			?runtimeNatives:Array<IrNative>, fieldReserve:Int = 0,
			developmentMetadata:Bool = true, ?published:compiler.backend.hl.incremental.HlPublishedFunctions,
			trustCache:Bool = false,
			?frozen:(String) -> Bool, checkReuse:Bool = false, ?sources:compiler.core.SourceAnchor.SourceAnchors,
			relocatable:Bool = false, liveChain:Int = 0, ?queries:compiler.backend.hl.incremental.HlFunctionQueries,
			?previousTables:compiler.backend.hl.incremental.HlRelocations.HlLoweredTables, sectioned:Bool = false,
			?workerOf:HlLower, ?manifestInputs:compiler.backend.hl.persistence.HlSectionManifest.HlManifestInputs,
			relocatableWorker:Bool = false, recordFacts:Bool = false) {
		var isWorker = workerOf != null;
		var prog = program;
		if (!isWorker && prog == null)
			throw new InternalError("HashLink lowering requires a program");
		this.manifestInputs = isWorker ? null : manifestInputs;
		this.liveChain = isWorker ? 0 : liveChain;
		this.queries = isWorker ? null : queries;
		this.frozen = isWorker ? null : frozen;
		this.relocatable = isWorker ? false : relocatable;
		this.sectioned = isWorker ? false : sectioned;
		this.symbols = workerOf != null ? workerOf.symbols : symbols;
		var pureCalls = workerOf != null ? workerOf.pureNativeCalls
			: compiler.ir.analysis.IrLoopBounds.pureNativeCalls((cast prog:IrProgram).natives);
		this.pureNativeCalls = pureCalls;
		this.arrayBounds = new HlArrayBounds(pureCalls);
		this.checkingLinks = isWorker ? false : !trustCache && checkReuse;
		this.published = isWorker ? null : published;
		this.previousTables = isWorker ? null : previousTables;
		this.checkingTrust = isWorker ? false : trustCache && checkReuse;
		this.requestKeys = workerOf != null ? workerOf.requestKeys
			: (queries != null ? queries.requestKeys : new compiler.backend.hl.incremental.HlRequestKeys());
		this.fieldReserve = workerOf != null ? workerOf.fieldReserve : fieldReserve;
		this.settings = workerOf != null ? workerOf.settings
			: "fieldReserve:" + fieldReserve + ",development:" + developmentMetadata;
		this.trustCache = isWorker ? false : trustCache;
		this.preparedRuntimeNatives = isWorker ? null : runtimeNatives;
		this.developmentMetadata = workerOf != null ? workerOf.developmentMetadata : developmentMetadata;
		if (workerOf != null) {
			this.code = workerOf.code;
			this.functionIndices = workerOf.functionIndices;
			this.functionIndicesBySymbolId = workerOf.functionIndicesBySymbolId;
			this.objectTypeIndices = workerOf.objectTypeIndices;
			this.objectTypeIndicesById = workerOf.objectTypeIndicesById;
			this.enumTypeIndices = workerOf.enumTypeIndices;
			this.enumTypeIndicesById = workerOf.enumTypeIndicesById;
			this.cNatives = workerOf.cNatives;
			this.receiverQueries = workerOf.receiverQueries;
			this.inlineRuntimeNatives = workerOf.inlineRuntimeNatives;
			this.slotFieldNames = workerOf.slotFieldNames;
			this.typedInterfaces = workerOf.typedInterfaces;
			if (recordFacts) {
				var facts = new HlWorkerFactLog();
				this.factLog = facts;
				this.view = workerOf.view.createWorkerView(facts);
			} else
				this.view = workerOf.view;
			this.consumed = workerOf.consumed;
			this.overlay = new HlLowerOverlay(workerOf.symbols);
			if (relocatableWorker)
				this.requestLog = new HlWorkerRequestLog();
		} else {
			var p:IrProgram = cast prog;
			symbols.classIds = p.classIds.ids;
			if (regenerated != null)
				for (name in regenerated)
					this.regenerated.set(SymbolTable.intern(name), true);
			var hlCode = new HlCode();
			if (sources != null)
				hlCode.sources = sources;
			hlCode.ints = symbols.ints;
			hlCode.floats = symbols.floats;
			hlCode.types = symbols.types;
			this.code = hlCode;
			this.functionIndices = indices == null ? [] : indices;
			this.cNatives = [];
			this.receiverQueries = [];
			this.inlineRuntimeNatives = [];
			this.slotFieldNames = [];
			var tables = new HlTypedMethodTables(p);
			this.typedInterfaces = tables;
			var loweringView = new HlLoweringView(tables.keys, null, relocatable ? queries : null, this.settings,
				!trustCache && checkReuse);
			// A live build keeps the code of the functions it does not regenerate without asking whether their facts still hold, so
			// it reads none about fields or arguments, which an edit elsewhere can change.
			if (!trustCache) {
				var fields = compiler.ir.analysis.IrNonNullFields.of(p, queries == null ? null : queries.fieldStores,
					queries == null ? null : queries.fieldKeys, !trustCache && checkReuse,
					queries == null ? null : queries.nonNullFields.value(0));
				if (queries != null)
					queries.nonNullFields.write(0, fields);
				loweringView.useNonNullFields(fields);
			}
			this.view = loweringView;
		}
		// A method of this lowering, so taken once every field has its value.
		allocateRegister = allocateTemporary;
	}

	static function createWorker(parent:HlLower):HlLower
		return new HlLower(null, parent.symbols, null, null, null, 0, parent.developmentMetadata, null, false, null,
			false, null, false, 0, null, null, false, parent);

	static function createRelocatableWorker(parent:HlLower, recordFacts:Bool):HlLower
		return new HlLower(null, parent.symbols, null, null, null, 0, parent.developmentMetadata, null, false, null,
			false, null, false, 0, null, null, false, parent, null, true, recordFacts);

	/** Lowers `program`, the program this lowering was made for. */
	function lowerProgram(program:IrProgram):HlCode {
		var runtimeNatives = preparedRuntimeNatives == null
			? discoverRuntimeNatives(program) : preparedRuntimeNatives.copy();
		for (native in program.cNatives) {
			cNatives.set(IrSymbol.of(native.name).id, native);
			var arity = native.arguments.length;
			if (arity > 16)
				throw new InternalError('Ordinary C calls support at most 16 arguments, got $arity for "${native.name}"');
			if ((HlLoweringDecisions.isNativePointer(native.result) || HlLoweringDecisions.isManagedPointerBytes(native)
				|| HlLoweringDecisions.isUtf8Result(native))
				&& native.pointerOwnership == "unspecified")
				throw new InternalError('Ordinary C pointer result "${native.name}" requires @borrowed or @owned metadata before execution');
		}
		for (native in discoverCNatives(program))
			cCallNatives.push(native);
		lowerProgramWithNatives(program, runtimeNatives);
		return code;
	}

	/**
	 * The natives ordinary C calls need, in first-use order: each function called directly (`HlLoweringDecisions.directCNative`)
	 * as a plain C native, with the native that puts the thread in the GC's blocking mode around the calls of those that are
	 * blocking (`IrCNative.blocking`); and the runtime
	 * natives the others dispatch through, one per call shape. A module's layout places them with the other natives, before
	 * every function, so functions a later build appends never move them.
	 */
	public static function discoverCNatives(program:IrProgram):Array<IrNative> {
		var result:Array<IrNative> = [],
			dispatchArities:Map<Int, Bool> = [];
		for (native in program.cNatives) {
			var direct = HlLoweringDecisions.directCNative(native);
			if (direct != null) {
				if (native.blocking && !dispatchArities.exists(-1)) {
					dispatchArities.set(-1, true);
					result.push({
						name: HlLoweringDecisions.BLOCKING_NATIVE,
						library: "std",
						symbol: "blocking",
						arguments: [IrType.Bool],
						result: IrType.Void
					});
				}
				result.push(HlLoweringDecisions.directCNativeEntry(native, direct));
				continue;
			}
			var arity = native.arguments.length;
			var pointerResult = HlLoweringDecisions.isNativePointer(native.result),
				bytesResult = HlLoweringDecisions.isManagedPointerBytes(native),
				aggregateResult = HlLoweringDecisions.isAggregateResult(native),
				utf8Result = HlLoweringDecisions.isUtf8Result(native),
				dispatchKey = (arity << 4) | (pointerResult ? 1 : 0) | (bytesResult ? 2 : 0)
					| (aggregateResult ? 4 : 0) | (utf8Result ? 8 : 0);
			if (!dispatchArities.exists(dispatchKey)) {
				dispatchArities.set(dispatchKey, true);
				result.push({
					name: pointerResult ? '__c_native_pointer_invoke_$arity' : bytesResult
						? '__c_native_bytes_invoke_$arity' : aggregateResult ? '__c_native_aggregate_invoke_$arity'
						: utf8Result ? '__c_native_utf8_invoke_$arity' : '__c_native_invoke_$arity',
					library: "haxeon_runtime",
					symbol: pointerResult ? 'native_pointer_invoke_$arity' : bytesResult
						? 'native_bytes_invoke_$arity' : aggregateResult ? 'native_aggregate_invoke_$arity' : utf8Result
						? 'native_utf8_invoke_$arity' : 'native_invoke_$arity',
					arguments: ((pointerResult || utf8Result) ? [
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.Bool
					] : bytesResult ? [
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.Bool
					] : [
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.RawPtr
					]).concat([for (_ in 0...arity) IrType.Dyn]),
					result: pointerResult
						? IrType.Abstract(compiler.ir.IrTypeTools.NATIVE_POINTER) : (bytesResult || aggregateResult)
						? IrType.Abstract(compiler.ir.IrTypeTools.HX_BYTES) : utf8Result
						? IrType.Bytes : IrType.Dyn
				});
			}
		}
		return result;
	}

	/**
	 * The runtime natives lowering `program` calls, in the order lowering meets them: the program's own, then those its functions'
	 * rows need. `memo` keeps each function's own list (`functionNatives`) while the function is the same object.
	 */
	public static function discoverRuntimeNatives(program:IrProgram,
			?memo:compiler.ir.reuse.IrFunctionValues<std.collections.ReadonlyArray<IrNative>>):Array<IrNative> {
		var runtimeNatives = program.natives.copy();
		var byId = new SymbolMap<IrNative>();
		for (native in runtimeNatives)
			byId.set(SymbolTable.intern(native.name), native);
		addRuntimeNatives(runtimeNatives, byId, null, program, null, memo);
		return runtimeNatives;
	}

	/**
	 * Whether `byName` (the previous warm build's runtime natives) already covers every runtime native required by `changed`,
	 * the functions whose `IrFunction` identity changed since that build. When true, the caller can carry forward the previous
	 * `runtimeNatives` without scanning the unchanged functions; when false, the caller falls back to `discoverRuntimeNatives`.
	 */
	public static function carryRuntimeNatives(byName:Map<String, IrNative>, changed:Array<IrFunction>,
			?memo:compiler.ir.reuse.IrFunctionValues<std.collections.ReadonlyArray<IrNative>>):Bool {
		var accesses = new ValueArrayAccessSymbols();
		for (fn in changed) {
			if (compiler.ir.passes.objects.IrTypedDispatch.isDispatcher(fn.kind))
				if (!byName.exists(HlTypedMethodTables.SLOT_NATIVE)
					|| !byName.exists(HlTypedMethodTables.ENTRY_NATIVE))
					return false;
			if ((compiler.ir.passes.objects.IrInterfaceDispatch.isEntryKind(fn.kind)
				|| fn.mayContain(IrOpcode.ClassId)) && !byName.exists(HlLoweringDecisions.CLASS_ID))
				return false;
			var own = memo == null ? null : memo.of(fn);
			if (own == null) {
				own = functionNatives(fn, accesses);
				if (memo != null)
					own = memo.keep(fn, own);
			}
			for (native in own) {
				var known = byName.get(native.name);
				if (known == null
					|| (known != native
					&& !sameNative(known, native.arguments, native.result, native.library, native.symbol)))
					return false;
			}
		}
		return true;
	}

	/**
	 * `baseline`, the natives a module was published with, followed by those `program` and its `selected` functions call that it
	 * lacks, as `discoverRuntimeNatives` finds them. `changed` names the baseline's natives the program declares with another
	 * library, symbol or signature: the published module's code calls them as they were, so they cannot be kept.
	 */
	public static function extendRuntimeNatives(baseline:Array<IrNative>, program:IrProgram, selected:Array<String>,
			?memo:compiler.ir.reuse.IrFunctionValues<std.collections.ReadonlyArray<IrNative>>):{
				natives:Array<IrNative>,
				changed:Array<String>
			} {
		var runtimeNatives = baseline.copy(), changed:Array<String> = [];
		var byId = new SymbolMap<IrNative>();
		for (native in runtimeNatives)
			byId.set(SymbolTable.intern(native.name), native);
		for (native in program.natives)
			addNative(runtimeNatives, byId, native, changed);
		addRuntimeNatives(runtimeNatives, byId, changed, program, selected, memo);
		return {natives: runtimeNatives, changed: changed};
	}

	/** The natives the typed interface tables and the rows of `program`'s functions (all, or only `selected`) call, added. */
	static function addRuntimeNatives(runtimeNatives:Array<IrNative>, byName:SymbolMap<IrNative>,
			changed:Null<Array<String>>,
			program:IrProgram, selected:Null<Array<String>>,
			memo:Null<compiler.ir.reuse.IrFunctionValues<std.collections.ReadonlyArray<IrNative>>>):Void {
		if (program.functions.any(fn -> compiler.ir.passes.objects.IrTypedDispatch.isDispatcher(fn.kind))) {
			addNative(runtimeNatives, byName, {
				name: HlTypedMethodTables.SLOT_NATIVE,
				library: "std",
				symbol: "typed_method_slot",
				arguments: [IrType.TypeRef],
				result: IrType.Abstract(SymbolTable.intern(HlTypedMethodTables.SLOT_TYPE))
			}, changed);
			addNative(runtimeNatives, byName, {
				name: HlTypedMethodTables.ENTRY_NATIVE,
				library: "std",
				symbol: "typed_method_entry",
				arguments: [IrType.Dyn, IrType.Abstract(SymbolTable.intern(HlTypedMethodTables.SLOT_TYPE))],
				result: IrType.Abstract(SymbolTable.intern(HlTypedMethodTables.ENTRY_TYPE))
			}, changed);
		}
		// Every interface dispatch entry may read class ids, also one that has a single class to call today: a live edit that adds a
		// second then needs no new native, which would take a reload. So does a function an entry was spliced into, and the type
		// tests' guarded read (`ObjectClassId`).
		if (byName.exists(SymbolTable.intern(compiler.ir.passes.objects.IrClassTypeTests.CLASS_ID))
			|| program.functions.any(fn -> compiler.ir.passes.objects.IrInterfaceDispatch.isEntryKind(fn.kind)
			|| fn.mayContain(IrOpcode.ClassId)))
			addNative(runtimeNatives, byName, {
				name: HlLoweringDecisions.CLASS_ID,
				library: "std",
				symbol: "class_id",
				arguments: [IrType.Dyn],
				result: IrType.I32
			}, changed);
		var selectedNames = new SymbolMap<Bool>();
		if (selected != null)
			for (name in selected)
				selectedNames.set(SymbolTable.intern(name), true);
		// Each function's natives are its own: those the memo has not are read on the IR threads, then added in program order.
		var functions = selected == null ? program.functions : [
			for (fn in program.functions)
				if (selectedNames.exists(fn.symbol.symbolId())) fn
		];
		var found:Array<Null<std.collections.ReadonlyArray<IrNative>>> = [
			for (fn in functions)
				memo == null ? null : memo.of(fn)
		];
		var unread = [
			for (index in 0...functions.length)
				if (found[index] == null) index
		];
		var made:Array<Null<std.collections.ReadonlyArray<IrNative>>> = [];
		made.resize(unread.length);
		var threads = unread.length < PARALLEL_MIN_FUNCTIONS ? 1 : compiler.ir.pipeline.IrFunctionStages.irThreads();
		compiler.core.Parallel.forEachWith(unread.length, threads, () -> new ValueArrayAccessSymbols(),
			(index, accesses) -> made[index] = functionNatives(functions[unread[index]], accesses));
		for (index in 0...unread.length) {
			var position = unread[index], own = made[index];
			if (own != null && memo != null)
				own = memo.keep(functions[position], own);
			found[position] = own;
		}
		for (own in found)
			if (own != null)
				for (native in own)
					addNative(runtimeNatives, byName, native, changed);
	}

	/** The runtime natives lowering the rows of `fn` calls, each once, in the order they come; they depend on nothing else. */
	static function functionNatives(fn:IrFunction,
			accesses:ValueArrayAccessSymbols):std.collections.ReadonlyArray<IrNative> {
		var own:Array<IrNative> = [], body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), terminator = body.terminatorRow(block);
			while (row >= 0 && row != terminator) {
				discoverRowNatives(own, body, row, accesses);
				row = body.nextRow(row);
			}
		}
		if (own.length == 0)
			return [];
		return own;
	}

	/** The runtime natives lowering row `row` of `body` calls, added to `runtimeNatives`. */
	static function discoverRowNatives(runtimeNatives:Array<IrNative>, body:IrBody, row:Int,
			accesses:ValueArrayAccessSymbols):Void
		switch body.opcode(row) {
			case IrOpcode.CallClosure if ((switch (body.valueType(body.operand(row, 0))) {
				case IrType.Dyn: true;
				default: false;
			})): ensureNative(runtimeNatives, "__reflect_is_function", [IrType.Dyn], IrType.Bool);
			case IrOpcode.TypeValue:
				var type = body.typeOperand(row), nested = HlLoweringDecisions.nestedArrayElement(type);
				while (nested != null) {
					ensureNative(runtimeNatives, HlLoweringDecisions.ARRAY_TYPE_OF, [IrType.TypeRef], IrType.TypeRef);
					type = nested;
					nested = HlLoweringDecisions.nestedArrayElement(type);
				}
				var sizedNative = HlLoweringDecisions.sizedElementTypeNative(type);
				if (sizedNative != null)
					ensureNative(runtimeNatives, sizedNative, [], IrType.TypeRef);
			case IrOpcode.IteratorNew:
				ensureNative(runtimeNatives, "__iterator_new", [IrType.Dyn],
					IrType.Abstract(compiler.ir.IrTypeTools.HX_ITERATOR));
			case IrOpcode.IteratorHasNext:
				ensureNative(runtimeNatives, "__iterator_has_next",
					[IrType.Abstract(compiler.ir.IrTypeTools.HX_ITERATOR)],
					IrType.Bool);
			case IrOpcode.Call if (accesses.isInline(body, row)):
				ensureNative(runtimeNatives, HlLoweringDecisions.VALUE_ARRAY_HEADER_TYPE, [], IrType.TypeRef);
				ensureNative(runtimeNatives, HlLoweringDecisions.VALUE_ARRAY_FORWARD_TYPE, [], IrType.TypeRef);
			case IrOpcode.SpanGet:
				var native = spanNative(body, row);
				ensureNative(runtimeNatives, '__hl_${native.symbol}', [IrType.RawPtr, IrType.I32], native.result, "std",
					native.symbol);
			case IrOpcode.IteratorNext:
				var nextNative = HlLoweringDecisions.iteratorNextNative(body.valueType(body.output(row)));
				ensureNative(runtimeNatives, nextNative.name,
					[IrType.Abstract(compiler.ir.IrTypeTools.HX_ITERATOR)],
					nextNative.result);
			default:
		}

	function lowerProgramWithNatives(program:IrProgram, runtimeNatives:Array<IrNative>):Void {
		for (native in runtimeNatives) {
			if (isReceiverQuery(native))
				receiverQueries.set(IrSymbol.of(native.name).id, true);
			if (native.library == "haxeon_runtime"
				&& ((native.symbol == "__string_utf8_length" && native.arguments.length == 1)
				|| (native.symbol == "__string_byte_at" && native.arguments.length == 2)
				|| (native.symbol == "__bytes_held" && native.arguments.length == 2)
				|| (native.symbol == "__array_get_any" && native.arguments.length == 2)
				|| (!trustCache && native.symbol == "__reflect_field" && native.arguments.length == 2)))
				inlineRuntimeNatives.set(IrSymbol.of(native.name).id, native.symbol);
		}
		for (object in program.objects)
			for (field in object.fields) {
				var declared = compiler.ir.passes.values.IrInlineValueLayout.fieldOfSlot(field.name);
				if (declared != "")
					slotFieldNames.set(declared, true);
			}
		var startedAt = Sys.time() * 1000.0;
		var allocationAtStart = AllocationMeter.sample();
		var layoutExtended = false;
		if (!functionIndices.iterator().hasNext()) {
			var nextFunction = 0;
			for (native in runtimeNatives)
				addFunctionName(native.name, nextFunction++);
			for (native in cCallNatives)
				addFunctionName(native.name, nextFunction++);
			for (fn in program.functions)
				addFunctionName(fn.name, nextFunction++);
			layoutExtended = true;
		} else {
			var nextFunction = -1;
			function ensureNext():Int {
				if (nextFunction < 0) {
					nextFunction = 0;
					for (index in functionIndices)
						if (index >= nextFunction)
							nextFunction = index + 1;
				}
				return nextFunction++;
			}
			for (native in runtimeNatives)
				if (!functionIndices.exists(native.name)) {
					addFunctionName(native.name, ensureNext());
					layoutExtended = true;
				}
			for (native in cCallNatives)
				if (!functionIndices.exists(native.name)) {
					addFunctionName(native.name, ensureNext());
					layoutExtended = true;
				}
		}
		var runtimeEnums = developmentMetadata
			? program.enums : compiler.ir.passes.enums.IrEnumRuntimeTypes.declarations(program,
			queries == null ? null : queries.enumUses, queries == null ? null : queries.database,
			checkingLinks || checkingTrust);
		// A build extends the last one's tables when its settings, declarations and function layout are theirs (`HlLoweredTables`):
		// declarations that read the same are not lowered again, but taken with the tables they filled. A live build's tables are
		// the published ones, which hold its declarations as the last build lowered them while nothing was renamed or redefined
		// since (`HlPublishedFunctions.serial`).
		var live = trustCache ? published : null,
			previousTables = relocatable ? this.previousTables : null,
			slots = relocatable && !layoutExtended ? this.slots : null,
			reusedSlotLayout = slots != null && previousTables != null && previousTables.slots == slots,
			memos = relocatable ? queries : null;
		var mInputs = manifestInputs;
		if (relocatable && memos != null && mInputs != null) {
			var digests:compiler.backend.hl.persistence.HlSectionManifest.HlManifestDigests = {
				declarationsDigest: compiler.backend.hl.persistence.HlSectionManifest.computeDeclarationsDigest(program,
					runtimeEnums, runtimeNatives, cCallNatives, typedInterfaces.entries, settings,
					mInputs.lifetimeGroupOf, view.nonNullFieldsTable()),
				homesDigest: compiler.backend.hl.persistence.HlSectionManifest.computeHomesDigest(mInputs.declarations,
					mInputs.modules),
				functionLayoutDigest: compiler.backend.hl.persistence.HlSectionManifest
					.computeFunctionLayoutDigest(program),
				sources: program.functions.copy()
			};
			manifestDigests = digests;
			var stored = mInputs.manifest, prevSections = mInputs.previousSections;
			if (previousTables == null && stored != null && prevSections != null
				&& stored.spans == developmentMetadata
				&& stored.sources.length == program.functions.length
				&& compiler.backend.hl.persistence.HlSectionManifest.sameFingerprint(stored.declarationsDigest,
				digests.declarationsDigest)
				&& compiler.backend.hl.persistence.HlSectionManifest.sameFingerprint(stored.homesDigest,
				digests.homesDigest)
				&& compiler.backend.hl.persistence.HlSectionManifest.sameFingerprint(stored.functionLayoutDigest,
				digests.functionLayoutDigest)) {
				var expectedFormat = (stored.hasDebug ? "debug" : "plain") + (developmentMetadata ? "+spans" : "") + ":"
					+ mInputs.compression;
				var allPresent = stored.format == expectedFormat;
				if (allPresent)
					for (sec in stored.sections)
						if (!prevSections.hasKept(sec.path)) {
							allPresent = false;
							break;
						}
				if (allPresent) {
					// All HlLoweringView facts (OBJECT, TYPED, NON_NULL, SETTINGS, ARGUMENTS) are covered by `declarationsDigest`,
					// so clean sections need neither `hl-lowered` nor `HlLoweredStore` to be loaded.
					var dirtySections = [for (_ in 0...stored.sections.length) false];
					// Lines count from declarations, whose places one section holds: a changed text reaches no other section but
					// through a function it changes. Files of one text share the section placing it.
					if (stored.hasDebug) {
						var sectionIds:Map<String, Int> =
							[for (id in 0...stored.sections.length) stored.sections[id].path => id],
							changedTexts:Map<Int, Bool> = [];
						for (mod => oldHash in stored.moduleHashes) {
							var nowHash = mInputs.modules.get(mod);
							if (nowHash == oldHash)
								continue;
							changedTexts.set(oldHash, true);
							if (nowHash != null)
								changedTexts.set(nowHash, true);
							var home = sectionIds.get(compiler.backend.hl.HlSectionWriter.homeOf(mod,
								mInputs.declarations, mInputs.modules));
							if (home != null)
								dirtySections[home] = true;
						}
						for (id in 0...stored.sections.length)
							for (hash in stored.sections[id].textHashes)
								if (changedTexts.exists(hash))
									dirtySections[id] = true;
					}
					for (position in 0...program.functions.length) {
						var home = stored.functionHomes[position];
						if (dirtySections[home])
							continue;
						var fn = program.functions[position], storedFn = stored.sources[position];
						if (storedFn != fn && !compiler.ir.codec.IrFunctionStateEquality.same(storedFn, fn))
							dirtySections[home] = true;
					}
					var dirtyCount = 0;
					for (d in dirtySections)
						if (d)
							dirtyCount++;
					var dirtyPositions:Array<Int> = [];
					if (dirtyCount > 0)
						for (position in 0...program.functions.length)
							if (dirtySections[stored.functionHomes[position]])
								dirtyPositions.push(position);
					manifestPlan = {
						manifest: stored,
						dirtySections: dirtySections,
						dirtyCount: dirtyCount,
						dirtyPositions: dirtyPositions,
						digests: digests
					};
				}
			}
		}
		var activePlan = manifestPlan;
		if (activePlan != null && activePlan.dirtyCount == 0) {
			// Stored sections already hold the signatures. Linking still needs each library and
			// exported symbol, including aliases whose IR name differs from the native symbol.
			lowerNatives(runtimeNatives, false);
			var metadataDoneAt = Sys.time() * 1000.0;
			var allocationAfterMetadata = AllocationMeter.sample();
			var fnCount = program.functions.length;
			var relocated:Array<compiler.backend.hl.incremental.HlLoweredFunction> =
				[for (_ in 0...fnCount) SKIPPED_LOWERED],
				relocatedTypes:Array<Int> = [for (_ in 0...fnCount) -1],
				relocatedMoves:Array<Bool> = [for (_ in 0...fnCount) false];
			code.functions = [for (_ in 0...fnCount) SKIPPED_FUNCTION];
			reusedFunctions = fnCount;
			movedFunctions = 0;
			var functionsDoneAt = Sys.time() * 1000.0;
			var allocationAfterFunctions = AllocationMeter.sample();
			code.entryPoint = requireFunction(program.entryPoint);
			code.ints = symbols.ints;
			code.floats = symbols.floats;
			code.strings = symbols.stringTable();
			code.types = symbols.types;
			code.globals = symbols.globalTable();
			code.functionNames = [for (fn in program.functions) fn.name];
			code.globalNames = symbols.globalNames();
			code.relocations = new compiler.backend.hl.incremental.HlRelocations(code.functions, relocated,
				[for (fn in program.functions) requireFunction(fn.name)], relocatedTypes, relocatedMoves, null, 0, 0, 0,
				[]);
			var finalizedAt = Sys.time() * 1000.0;
			var allocationAfterFinalize = AllocationMeter.sample();
			allocationPhases = [
				AllocationMeter.delta("backend-metadata", allocationAtStart, allocationAfterMetadata),
				AllocationMeter.delta("backend-functions", allocationAfterMetadata, allocationAfterFunctions),
				AllocationMeter.delta("backend-debug", allocationAfterFunctions, allocationAfterFunctions),
				AllocationMeter.delta("backend-debug-span-groups", allocationAfterFunctions, allocationAfterFunctions),
				AllocationMeter.delta("backend-debug-encode", allocationAfterFunctions, allocationAfterFunctions),
				AllocationMeter.delta("backend-finalize", allocationAfterFunctions, allocationAfterFinalize)
			];
			metadataMs = metadataDoneAt - startedAt;
			functionsMs = functionsDoneAt - metadataDoneAt;
			debugMs = 0.0;
			finalizationMs = finalizedAt - functionsDoneAt;
			return;
		}
		var changes = previousTables == null || slots == null ? null : previousTables.changes(program, runtimeEnums,
			runtimeNatives, cCallNatives, typedInterfaces.entries, slots, settings),
			extended = changes == null ? null : previousTables,
			extendedDeclarations = extended == null ? null : extended.declarations,
			liveDeclarations = live == null || live.serial == 0 ? null : live.declarations,
			declarations:Null<compiler.backend.hl.incremental.HlRelocations.HlLoweredDeclarations> = null,
			redefined:Array<Int> = [];
		if (liveDeclarations != null
			&& !liveDeclarations.holds(program, runtimeEnums, runtimeNatives, cCallNatives,
			typedInterfaces.entries))
			liveDeclarations = null;
		if (liveDeclarations != null && !checkingTrust) {
			takeDeclarations(liveDeclarations);
			code.natives = liveDeclarations.natives.copy();
			declarations = liveDeclarations;
		} else if (extended != null && extendedDeclarations != null && changes != null) {
			symbols.shareFrom(extended.tables);
			symbols.classIds = program.classIds.ids;
			takeDeclarations(extendedDeclarations);
			if (changes.none && !checkingLinks) {
				code.natives = extendedDeclarations.natives.copy();
				declarations = extendedDeclarations;
			} else {
				redefined = extendDeclarations(program, changes, extended.tables, runtimeNatives);
				if (changes.natives)
					lowerNatives(runtimeNatives, true);
				else
					code.natives = extendedDeclarations.natives.copy();
			}
		} else {
			var before = symbols.lengths();
			lowerDeclarations(program, runtimeEnums, runtimeNatives);
			if (liveDeclarations != null
				&& !compiler.backend.hl.incremental.HlSymbolTable.sameLengths(before, symbols.lengths()))
				throw new InternalError('--check-reuse: the declarations read the same as the published ones, but lowering them again added to the tables');
		}
		// Only a session extends these tables in a later build.
		if (declarations == null && queries != null)
			declarations = new compiler.backend.hl.incremental.HlRelocations.HlLoweredDeclarations(program,
				runtimeEnums,
				runtimeNatives, cCallNatives, typedInterfaces.entries, objectTypeIndices, enumTypeIndices,
				interfaceBases, view.defined(), nativeVisible, code.natives);
		// A skipped section still demands its globals, even when their declaring section is being rebuilt.
		var previousUses:Map<String, Bool> = [];
		if (activePlan != null) {
			var sections = activePlan.manifest.sections;
			for (id in 0...sections.length)
				for (name in sections[id].lazyGlobals) {
					previousUses.set(name, true);
					if (!activePlan.dirtySections[id]) {
						var type = HlLoweringDecisions.lazyGlobalType(name);
						if (type != null)
							symbols.internGlobal(name, type);
					}
				}
		}
		var globalsBeforeLowering = symbols.globalCount;
		var metadataDoneAt = Sys.time() * 1000.0;
		PeakProbe.mark("lower-metadata-done");
		var allocationAfterMetadata = AllocationMeter.sample();
		var chain = extended != null ? extended.chain : previousTables == null ? 0 : previousTables.chain + 1;
		var current = new compiler.backend.hl.incremental.HlRequestAnswers(requestKeys, symbols, functionIndices,
			extended == null ? null : extended.answers);
		answers = current;
		// Which requests this build answers otherwise than the one it extends: a function that asked one is relocated again.
		var refreshed:Null<Array<Bool>> = null;
		if (extended != null && changes != null && slots != null && !(changes.none && extended.slots == slots))
			refreshed = current.refresh([for (object in changes.objects) object.name].concat(changes.retired),
				[for (field in changes.staticFields) field.name].concat(changes.retiredFields),
				slots.difference(extended.slots));
		this.refreshed = refreshed;
		// Avoid eagerly loading the entire 22k-entry `hl-lowered` store table on a small restarted edit: re-lowering a
		// handful of functions in the dirty section(s) takes ~1-2 ms vs ~250 ms + 105 MB to load `HlLoweredStore`.
		if (activePlan != null && memos != null && !memos.loweredLoaded && activePlan.dirtyPositions.length <= 64)
			memos = null;
		var entries:Map<String, compiler.backend.hl.incremental.HlLoweredFunction> = [],
			relocated:Array<compiler.backend.hl.incremental.HlLoweredFunction> = [],
			relocatedTypes:Array<Int> = [],
			relocatedMoves:Array<Bool> = [];
		var anyLoweredMarked = true;
		if (memos != null) {
			memos.lowered.reserve(program.functions.length, compiler.ir.IrSymbol.functionKeysGiven());
			anyLoweredMarked = memos.startLowering(view);
		}
		// The number of the tables this build makes, and of those it extends, whose functions it relocates as they were relocated
		// there (`HlFunctionQueries.relocated`). A live build's tables extend the published ones (`HlPublishedFunctions.serial`).
		var numbering = memos != null ? memos : live != null ? queries : null,
			serial = numbering == null ? 0 : numbering.numberTables(),
			extendedSerial = live != null ? live.serial : extended == null ? 0 : extended.serial,
			sameEpoch = extended != null && changes != null && changes.none && refreshed == null
				&& slots != null && slots.continues(extended.slots) && !checkingLinks,
			relocationEpoch = sameEpoch && extended != null ? extended.relocationEpoch : serial,
			extendedEpoch = live != null ? live.serial : extended == null ? 0 : extended.relocationEpoch;
		// What changed since the build that made the tables this one extends (`HlRelocations.changed`).
		var changed:Null<Array<Int>> = extendedSerial == 0 || (memos == null && live == null) ? null : [];
		// O(changed) fast path driven by `ProgramChange`: when tables, slots, and lowering facts are unchanged and only a few
		// functions changed (including small structural insertions/removals), reuse the previous build's lowered arrays and
		// process only the dirty positions.
		var usedFastLower = false;
		if (sameEpoch && extended != null && !trustCache && activePlan == null && memos != null
			&& !anyLoweredMarked && !memos.hasAlwaysVisited() && relocatable) {
			var pChange = programChange,
				prevFns = extended.programFunctions,
				fns = program.functions,
				prevLen = prevFns.length,
				curLen = fns.length,
				dirtyPositions:Null<Array<Int>> = null,
				prevPosMap:Null<Array<Int>> = null;
			if (curLen == prevLen) {
				if (pChange != null && pChange.previous != 0 && pChange.previous == extended.inputProducer
					&& pChange.previousPositions == null && pChange.current != null && pChange.prefix == curLen) {
					var list:Array<Int> = [];
					for (pos in pChange.current)
						if (fns[pos] != prevFns[pos])
							list.push(pos);
					dirtyPositions = list;
				} else {
					var list:Array<Int> = [], okScan = true;
					for (pos in 0...curLen)
						if (fns[pos] != prevFns[pos]) {
							if (list.length >= 256) {
								okScan = false;
								break;
							}
							list.push(pos);
						}
					if (okScan)
						dirtyPositions = list;
				}
				if (dirtyPositions != null && dirtyPositions.length <= 256) {
					for (pos in dirtyPositions)
						if (fns[pos].symbol.functionKey() != prevFns[pos].symbol.functionKey()) {
							dirtyPositions = null;
							break;
						}
				} else
					dirtyPositions = null;
			} else if (curLen > prevLen ? curLen - prevLen <= 32 : prevLen - curLen <= 32) {
				var map = pChange == null ? null : pChange.previousPositions,
					curDirty = pChange == null ? null : pChange.current;
				if (pChange != null && pChange.previous != 0 && pChange.previous == extended.inputProducer
					&& map != null && map.length == curLen && curDirty != null && pChange.prefix == curLen) {
					var valid = true;
					for (pos in curDirty) {
						var old = map[pos];
						if (old >= prevLen
							|| (old >= 0 && fns[pos].symbol.functionKey() != prevFns[old].symbol.functionKey())) {
							valid = false;
							break;
						}
					}
					if (valid && curDirty.length <= 256) {
						prevPosMap = map;
						dirtyPositions = curDirty;
					}
				} else {
					var prefixLen = 0, minLen = curLen < prevLen ? curLen : prevLen;
					while (prefixLen < minLen
						&& fns[prefixLen].symbol.functionKey() == prevFns[prefixLen].symbol.functionKey())
						prefixLen++;
					var suffixLen = 0, maxSuffix = minLen - prefixLen;
					while (suffixLen < maxSuffix
						&& fns[curLen - 1 - suffixLen].symbol.functionKey() == prevFns[prevLen - 1 - suffixLen]
						.symbol.functionKey())
						suffixLen++;
					var midCur = curLen - prefixLen - suffixLen, midPrev = prevLen - prefixLen - suffixLen;
					if (midCur <= 32 && midPrev <= 32) {
						var map:Array<Int> = [], list:Array<Int> = [], okScan = true;
						map.resize(curLen);
						for (pos in 0...prefixLen) {
							map[pos] = pos;
							if (fns[pos] != prevFns[pos]) {
								list.push(pos);
								if (list.length > 256) {
									okScan = false;
									break;
								}
							}
						}
						if (okScan && midCur > 0) {
							var midByKey = new haxe.ds.IntMap<Int>();
							for (old in prefixLen...prefixLen + midPrev)
								midByKey.set(prevFns[old].symbol.functionKey(), old);
							for (pos in prefixLen...prefixLen + midCur) {
								var old = midByKey.get(fns[pos].symbol.functionKey());
								if (old == null) {
									map[pos] = -1;
									list.push(pos);
								} else {
									map[pos] = old;
									if (fns[pos] != prevFns[old])
										list.push(pos);
								}
								if (list.length > 256) {
									okScan = false;
									break;
								}
							}
						}
						var shift = prevLen - curLen;
						if (okScan)
							for (pos in (curLen - suffixLen)...curLen) {
								var old = pos + shift;
								map[pos] = old;
								if (fns[pos] != prevFns[old]) {
									list.push(pos);
									if (list.length > 256) {
										okScan = false;
										break;
									}
								}
							}
						if (okScan) {
							prevPosMap = map;
							dirtyPositions = list;
						}
					}
				}
			}
			if (dirtyPositions != null && dirtyPositions.length <= 256) {
				usedFastLower = true;
				if (prevPosMap == null) {
					code.functions = extended.codeFunctions.copy();
					relocated = extended.lowered.copy();
					relocatedTypes = extended.relocatedTypes.copy();
					relocatedMoves = extended.relocatedMoves.copy();
					reusedFunctions = curLen - dirtyPositions.length;
					movedFunctions = extended.movedCount;
				} else {
					var extCode = extended.codeFunctions,
						extLowered = extended.lowered,
						extTypes = extended.relocatedTypes,
						extMoves = extended.relocatedMoves;
					code.functions = [];
					relocated = [];
					relocatedTypes = [];
					relocatedMoves = [];
					code.functions.reserve(curLen);
					relocated.reserve(curLen);
					relocatedTypes.resize(curLen);
					relocatedMoves.resize(curLen);
					reusedFunctions = 0;
					movedFunctions = 0;
					for (pos in 0...curLen) {
						var old = prevPosMap[pos];
						if (old >= 0) {
							code.functions.push(extCode[old]);
							relocated.push(extLowered[old]);
							relocatedTypes[pos] = extTypes[old];
							var moved = extMoves[old];
							relocatedMoves[pos] = moved;
							reusedFunctions++;
							if (moved)
								movedFunctions++;
						} else {
							code.functions.push(SKIPPED_FUNCTION);
							relocated.push(SKIPPED_LOWERED);
							relocatedTypes[pos] = -1;
							relocatedMoves[pos] = false;
						}
					}
					for (pos in dirtyPositions)
						if (prevPosMap[pos] >= 0)
							reusedFunctions--;
				}
				for (position in dirtyPositions) {
					if (relocatedMoves[position])
						movedFunctions--;
					var fn = fns[position],
						slot = memos.lowered.slotFor(fn.symbol.functionKey()),
						entry = memos.loweredFor(slot, fn);
					if (entry != null) {
						var relocation = compiler.backend.hl.incremental.HlLink.relocate(entry, current, remap),
							type = relocation == compiler.backend.hl.incremental.HlLink.MOVES
								? remap.get(compiler.backend.hl.incremental.HlRequestKeys.TYPES,
								entry.fn.type) : entry.fn.type;
						if (relocation != compiler.backend.hl.incremental.HlLink.STALE) {
							var moves = relocation == compiler.backend.hl.incremental.HlLink.MOVES;
							if (changed != null)
								changed.push(position);
							memos.relocated(slot, relocationEpoch, type, moves);
							code.functions[position] = entry.fn;
							relocated[position] = entry;
							relocatedTypes[position] = type;
							relocatedMoves[position] = moves;
							reusedFunctions++;
							if (moves)
								movedFunctions++;
							continue;
						}
					}
					try {
						recordedKeys = [];
						recordedAnswers = [];
						requestKeys.startFunction();
						memos.lowered.begin(memos.database, slot);
						view.beginFunction();
						var own = fn.encodedBody(),
							source = loweringBody(fn),
							lowered = lowerFunction(source, fn.symbol.symbolId());
						var sole = consumed;
						if (sole != null && sole.get(own) == true) {
							this.body = null;
							if (source != own)
								source.release();
							own.release();
						}
						var keys = recordedKeys;
						if (keys == null)
							throw new InternalError("HashLink lowering: a function's requests were not recorded");
						var made = compiler.backend.hl.incremental.HlLoweredFunction.recorded(fn.name, fn, lowered,
							keys, recordedAnswers);
						view.endFunction();
						recordedKeys = null;
						memos.keepLowered(slot, made);
						if (changed != null)
							changed.push(position);
						memos.relocated(slot, relocationEpoch, lowered.type, false);
						code.functions[position] = lowered;
						relocated[position] = made;
						relocatedTypes[position] = lowered.type;
						relocatedMoves[position] = false;
					} catch (error:InternalError) {
						throw new InternalError('HashLink lowering failed for ${fn.name}${failingRow()}: ${error.message}',
							error.span, error);
					} catch (missing:HlMissingEntity) {
						throw new InternalError('HashLink lowering failed for ${fn.name}${failingRow()}: ${missing.message}');
					}
				}
				if (memos.lowered.hasGrown() || prevPosMap != null)
					for (fn in fns) {
						var s = memos.lowered.slotOf(fn.symbol.functionKey());
						if (s >= 0)
							memos.lowered.hold(memos.database, s);
					}
			}
		}
		var parallelMin = relocatable ? PARALLEL_RELOCATABLE_MIN_FUNCTIONS : PARALLEL_MIN_FUNCTIONS;
		var canParallel = !usedFastLower && !trustCache && program.functions.length >= parallelMin
			&& (activePlan == null || activePlan.dirtyPositions.length >= parallelMin);
		var computedFnIndices:Null<Array<Int>> = null;
		// A build that extends another's tables lowers few functions, which look up the names they call.
		if (!usedFastLower && extended == null
			&& (activePlan == null || activePlan.dirtyPositions.length >= PARALLEL_MIN_FUNCTIONS)) {
			var bySymbol:Map<Int, Int> = [];
			var list:Array<Int> = [];
			for (fn in program.functions) {
				var idx = requireFunction(fn.name);
				list.push(idx);
				bySymbol.set(fn.symbol.id, idx);
			}
			computedFnIndices = list;
			for (native in runtimeNatives) {
				var idx = functionIndices.get(native.name);
				if (idx != null)
					bySymbol.set(IrSymbol.of(native.name).id, idx);
			}
			for (native in cCallNatives) {
				var idx = functionIndices.get(native.name);
				if (idx != null)
					bySymbol.set(IrSymbol.of(native.name).id, idx);
			}
			functionIndicesBySymbolId = bySymbol;
		}
		var parallelThreads = canParallel ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
		if (usedFastLower) {} else if (parallelThreads > 1 && !relocatable)
			lowerFunctionsParallel(program, parallelThreads);
		else if (parallelThreads > 1 && relocatable)
			lowerFunctionsRelocatableParallel(program, parallelThreads, memos, activePlan, current, relocationEpoch,
				extendedEpoch, changed, relocated, relocatedTypes, relocatedMoves);
		else
			for (position in 0...program.functions.length) {
				if (activePlan != null && !activePlan.dirtySections[activePlan.manifest.functionHomes[position]]) {
					code.functions.push(SKIPPED_FUNCTION);
					relocated.push(SKIPPED_LOWERED);
					relocatedTypes.push(-1);
					relocatedMoves.push(false);
					reusedFunctions++;
					continue;
				}
				var fn = program.functions[position];
				var kept = (trustCache && !regenerated.exists(fn.symbol.symbolId())
					&& published != null) ? published.entries.get(fn.name) : null;
				if (kept != null) {
					// A frozen function is the code of an earlier signature, or of a lambda the program dropped, kept for closures that still call it; its stale IR lowered against this build is not what it holds.
					if (checkingTrust && (frozen == null || !frozen(fn.name)))
						verifyKept(fn, kept.fn);
					code.functions.push(kept.fn);
					entries.set(fn.name, kept);
					relocated.push(kept);
				} else {
					// A function whose IR is the one an earlier build lowered, and whose outside facts still hold, is kept as that build
					// made it: its requests are asked of this build's tables, which then hold what it names (`HlCode.relocations`).
					var slot = memos == null ? -1 : memos.lowered.slotFor(fn.symbol.functionKey()),
						entry = memos == null ? null : memos.loweredFor(slot, fn);
					if (entry != null && memos != null) {
						var relocation:Int,
							type:Int,
							same = keepsRelocation(memos, slot, entry, extendedEpoch),
							sameRelocation = same ? (memos.relocatedMoves(slot)
								? compiler.backend.hl.incremental.HlLink.MOVES
								: compiler.backend.hl.incremental.HlLink.STAYS) : 0;
						if (same && !checkingLinks) {
							relocation = sameRelocation;
							type = memos.relocatedType(slot);
						} else {
							relocation = compiler.backend.hl.incremental.HlLink.relocate(entry, current, remap);
							type = relocation == compiler.backend.hl.incremental.HlLink.MOVES
								? remap.get(compiler.backend.hl.incremental.HlRequestKeys.TYPES,
								entry.fn.type) : entry.fn.type;
							if (same && (relocation != sameRelocation || type != memos.relocatedType(slot)))
								throw new InternalError('--check-reuse: ${fn.name} relocates otherwise than in the tables this build extends');
						}
						if (relocation != compiler.backend.hl.incremental.HlLink.STALE) {
							var moves = relocation == compiler.backend.hl.incremental.HlLink.MOVES;
							if (!same && changed != null)
								changed.push(position);
							memos.relocated(slot, relocationEpoch, type, moves);
							code.functions.push(entry.fn);
							relocated.push(entry);
							relocatedTypes.push(type);
							relocatedMoves.push(moves);
							reusedFunctions++;
							if (moves)
								movedFunctions++;
							continue;
						}
					}
					try {
						if (relocatable) {
							recordedKeys = [];
							recordedAnswers = [];
							requestKeys.startFunction();
							if (memos != null)
								memos.lowered.begin(memos.database, slot);
							view.beginFunction();
						}
						var own = fn.encodedBody(),
							source = loweringBody(fn),
							lowered = lowerFunction(source, fn.symbol.symbolId());
						var sole = consumed;
						if (sole != null && sole.get(own) == true) {
							this.body = null;
							if (source != own)
								source.release();
							own.release();
						}
						if (trustCache) {
							var entry = new compiler.backend.hl.incremental.HlLoweredFunction(fn.name, null, lowered,
								compiler.backend.hl.incremental.HlRequestList.EMPTY);
							code.functions.push(lowered);
							entries.set(fn.name, entry);
							relocated.push(entry);
							if (changed != null)
								changed.push(position);
						} else if (relocatable) {
							// The function's requests were recorded from its start.
							var keys = recordedKeys;
							if (keys == null)
								throw new InternalError("HashLink lowering: a function's requests were not recorded");
							var entry = compiler.backend.hl.incremental.HlLoweredFunction.recorded(fn.name, fn, lowered,
								keys,
								recordedAnswers);
							view.endFunction();
							recordedKeys = null;
							if (checkingLinks)
								verifyAnswers(entry);
							if (memos != null) {
								memos.keepLowered(slot, entry);
								if (changed != null)
									changed.push(position);
								memos.relocated(slot, relocationEpoch, lowered.type, false);
							}
							relocated.push(entry);
							relocatedTypes.push(lowered.type);
							relocatedMoves.push(false);
							code.functions.push(lowered);
						} else {
							code.functions.push(lowered);
						}
					} catch (error:InternalError) {
						throw new InternalError('HashLink lowering failed for ${fn.name}${failingRow()}: ${error.message}',
							error.span,
							error);
					} catch (missing:HlMissingEntity) {
						throw new InternalError('HashLink lowering failed for ${fn.name}${failingRow()}: ${missing.message}');
					}
				}
			}
		// Adding the first use or losing the last use changes the owner's exports even if its source is unchanged.
		if (activePlan != null && mInputs != null) {
			var changedHomes:Map<String, Bool> = [];
			var owners = mInputs.declarations, modules = mInputs.modules;
			function markOwner(name:String):Void {
				changedHomes.set(compiler.backend.hl.HlSectionWriter.homeOf(name, owners, modules), true);
			}
			for (name in previousUses.keys())
				if (!symbols.hasGlobal(name))
					markOwner(name);
			symbols.eachNewGlobal(globalsBeforeLowering, name -> {
				if (!previousUses.exists(name) && HlLoweringDecisions.lazyGlobalType(name) != null)
					markOwner(name);
			});
			if (changedHomes.iterator().hasNext()) {
				var sections = activePlan.manifest.sections;
				for (id in 0...sections.length)
					if (changedHomes.remove(sections[id].path) && !activePlan.dirtySections[id]) {
						activePlan.dirtySections[id] = true;
						for (position in sections[id].ownedFunctions)
							activePlan.dirtyPositions.push(position);
					}
				// A new home cannot be represented by the stored section layout.
				if (changedHomes.iterator().hasNext()) {
					manifestPlan = null;
					activePlan = null;
				}
				for (position in 0...program.functions.length)
					if (code.functions[position] == SKIPPED_FUNCTION
						&& (activePlan == null
						|| activePlan.dirtySections[activePlan.manifest.functionHomes[position]]))
						lowerSkippedManifestFunctionInPlace(position, program.functions[position], memos,
							current, serial, extendedSerial, changed, relocated, relocatedTypes, relocatedMoves);
			}
		}
		if (skippedKept.length > 0) {
			// Once per process, a few names: a test driver reads a child's stderr after it exits, and a line per build fills the pipe.
			skippedKeptTotal += skippedKept.length;
			if (!reportedSkips) {
				reportedSkips = true;
				Sys.stderr()
					.writeString('--check-reuse: kept functions could not be lowered again because their objects or fields are gone, e.g. ${skippedKept.slice(0, 3).join(", ")}\n');
			}
		}
		// The String constants' globals each hold the literal's String: its data, its length and its hash, which a string map
		// computes and keeps on first use. Extended tables keep the last build's while it holds the same literals.
		if (extended != null && symbols.sameStringConstants(extended.tables))
			code.constants = extended.constants;
		else
			for (literal in symbols.stringConstantGlobals()) {
				var lengths = HlSymbolTable.stringLengths(literal.value);
				code.constants.push({
					global: literal.global,
					fields: [
						internString(literal.value),
						internInt(lengths.utf16),
						internInt(0),
						internInt(lengths.utf8)
					]
				});
			}
		if (live != null) {
			live.entries = entries;
			live.serial = serial;
			live.declarations = declarations;
		}
		if (activePlan != null && mInputs != null) {
			var maxIdx = -1;
			for (fn in program.functions) {
				var idx = requireFunction(fn.name);
				if (idx > maxIdx)
					maxIdx = idx;
			}
			var posByIndex:Array<Int> = [];
			posByIndex.resize(maxIdx + 1);
			for (i in 0...posByIndex.length)
				posByIndex[i] = -1;
			for (pos in 0...program.functions.length)
				posByIndex[requireFunction(program.functions[pos].name)] = pos;
			inline function ensureImportedType(fnIndex:Int):Void {
				if (fnIndex >= 0 && fnIndex < posByIndex.length) {
					var pos = posByIndex[fnIndex];
					if (pos >= 0 && relocatedTypes[pos] < 0) {
						var f = program.functions[pos];
						var argTypes = f.arguments.length == 0 ? EMPTY_IR_TYPES : [for (a in f.arguments) a.type];
						relocatedTypes[pos] = symbols.internType(IrType.Function(argTypes, f.result));
					}
				}
			}
			for (pos in activePlan.dirtyPositions) {
				var entry = relocated[pos];
				for (index in 0...entry.requests.length) {
					var key = entry.requests.key(index);
					if (requestKeys.table(key) == compiler.backend.hl.incremental.HlRequestKeys.FUNCTIONS)
						ensureImportedType(current.answer(key));
				}
			}
			var dirtyPaths = new SymbolMap<Bool>();
			for (id in 0...activePlan.dirtySections.length)
				if (activePlan.dirtySections[id])
					dirtyPaths.set(SymbolTable.intern(activePlan.manifest.sections[id].path), true);
			var typeCount = symbols.types.length;
			for (tIndex in 0...typeCount)
				switch symbols.types[tIndex] {
					case Object(name, _, _, _, methods, bindings, _, _) | Structure(name, _, _, methods, bindings, _):
						var typeName = symbols.string(name);
						if (HlSymbolTable.isSharedDefinition(typeName)
							|| dirtyPaths.exists(SymbolTable.intern(compiler.backend.hl.HlSectionWriter.homeOf(typeName,
							mInputs.declarations,
							mInputs.modules)))) {
							for (method in methods)
								ensureImportedType(method.functionIndex);
							var at = 1;
							while (at < bindings.length) {
								ensureImportedType(bindings[at]);
								at += 2;
							}
						}
					default:
				}
		}
		var fnNames:Array<String> = reusedSlotLayout && previousTables != null ? previousTables.functionNames
			: [for (fn in program.functions) fn.name];
		var fnIndices:Null<Array<Int>> = !relocatable ? null : ((reusedSlotLayout && previousTables != null
			&& previousTables.functionIndices != null) ? previousTables.functionIndices
			: (computedFnIndices != null
			? computedFnIndices : [for (fn in program.functions) requireFunction(fn.name)]));
		if (extended != null && fnIndices != null)
			dropUnnamedGlobals(extended, relocated, fnIndices, changed, current);
		if (slots != null && activePlan == null)
			loweredTables = new compiler.backend.hl.incremental.HlRelocations.HlLoweredTables(extended != null
				? extended.begun : symbols.lengths(), declarations, slots, settings, symbols, current, code.constants,
				chain, serial, fnNames, fnIndices, program.functions, relocated, code.functions, relocatedTypes,
				relocatedMoves, movedFunctions, relocationEpoch, programChange == null ? 0 : programChange.producer);
		var functionsDoneAt = Sys.time() * 1000.0;
		PeakProbe.mark("lower-functions-done");
		var allocationAfterFunctions = AllocationMeter.sample();
		var allocationAfterSpanGroups = allocationAfterFunctions;
		if (developmentMetadata) {
			// Build the span-group wrappers only if the monolithic debug section is actually encoded (section builds read
			// each function's `debugLocations` directly). Captures `functions` and `sources`, not `this` (`HlLower`).
			var functions = code.functions, sources = code.sources;
			code.debugSections.push(HlDebugSection.lazy(HlWriter.OPCODE_SOURCE_SPANS, 2, 0, () -> {
				var spanGroups:Array<compiler.backend.hl.HlWriter.HlOpcodeSourceSpanGroup> = [for (fn in functions) {
					index: fn.functionIndex,
					locations: fn.debugLocations,
					body: fn.body
				}];
				HlWriter.encodeOpcodeSourceSpanGroups(spanGroups, sources);
			}, Lz4Block.FAST));
			allocationAfterSpanGroups = AllocationMeter.sample();
		}
		var debugDoneAt = Sys.time() * 1000.0;
		var allocationAfterDebug = AllocationMeter.sample();

		code.entryPoint = requireFunction(program.entryPoint);
		code.ints = symbols.ints;
		code.floats = symbols.floats;
		code.strings = symbols.stringTable();
		code.types = symbols.types;
		code.globals = symbols.globalTable();
		code.functionNames = fnNames;
		code.globalNames = symbols.globalNames();
		if (trustCache)
			code.typeKeys = symbols.renamedTypeKeys();
		if (relocatable && fnIndices != null)
			code.relocations = new compiler.backend.hl.incremental.HlRelocations(code.functions, relocated,
				fnIndices, relocatedTypes, relocatedMoves, current,
				chain, serial, extendedSerial, changed, redefined, symbols.dropped);
		else if (trustCache || sectioned)
			code.relocations = compiler.backend.hl.incremental.HlRelocations.identity(code.functions,
				trustCache ? relocated : null, liveChain, serial, extendedSerial, changed);
		var finalizedAt = Sys.time() * 1000.0;
		var allocationAfterFinalize = AllocationMeter.sample();
		allocationPhases = [
			AllocationMeter.delta("backend-metadata", allocationAtStart, allocationAfterMetadata),
			AllocationMeter.delta("backend-functions", allocationAfterMetadata, allocationAfterFunctions),
			AllocationMeter.delta("backend-debug", allocationAfterFunctions, allocationAfterDebug),
			AllocationMeter.delta("backend-debug-span-groups", allocationAfterFunctions, allocationAfterSpanGroups),
			AllocationMeter.delta("backend-debug-encode", allocationAfterSpanGroups, allocationAfterDebug),
			AllocationMeter.delta("backend-finalize", allocationAfterDebug, allocationAfterFinalize)
		];
		metadataMs = metadataDoneAt - startedAt;
		functionsMs = functionsDoneAt - metadataDoneAt;
		debugMs = debugDoneAt - functionsDoneAt;
		finalizationMs = finalizedAt - debugDoneAt;
	}

	/**
	 * Two-phase parallel lowering for non-relocatable builds:
	 * - Phase 1 (parallel): each worker lowers functions into its own `HlLowerOverlay` over the read-only base `symbols`,
	 *   recording any newly-interned symbols in chronological order and releasing `consumed` sole IR bodies immediately.
	 * - Phase 2 (sequential in program order): replays each function's pending symbol log against `symbols` and remaps its
	 *   temporary local indices in-place, preserving 100% byte-for-byte identical output with single-threaded lowering.
	 */
	function lowerFunctionsParallel(program:IrProgram, threads:Int):Void {
		var functions = program.functions, count = functions.length;
		view.warmForParallel();
		symbols.warmTypeIndex(program.objects, program.enums);
		var baseInts = symbols.ints.length,
			baseFloats = symbols.floats.length,
			baseStrings = symbols.stringCount,
			baseTypes = symbols.types.length,
			baseGlobals = symbols.globalCount;
		var loweredFunctions:Array<Null<HlFunction>> = [];
		loweredFunctions.resize(count);
		var fnLogs:Array<Null<HlWorkerLog>> = [];
		fnLogs.resize(count);
		var fnOpStart:Array<Int> = [for (_ in 0...count) 0];
		var fnOpEnd:Array<Int> = [for (_ in 0...count) 0];
		var fnIntStart:Array<Int> = [for (_ in 0...count) 0];
		var fnFloatStart:Array<Int> = [for (_ in 0...count) 0];
		var fnStrStart:Array<Int> = [for (_ in 0...count) 0];
		var fnGlobalTypeStart:Array<Int> = [for (_ in 0...count) 0];
		var sole = consumed;
		Parallel.forEachWith(count, threads, () -> createWorker(this), (position, worker) -> {
			var fn = functions[position];
			var workerOverlay = worker.overlay;
			if (workerOverlay == null)
				throw new InternalError("Parallel lowering worker missing symbol overlay");
			workerOverlay.beginFunction();
			try {
				var own = fn.encodedBody(),
					source = worker.loweringBody(fn),
					lowered = worker.lowerFunction(source, fn.symbol.symbolId());
				var soleMap = sole;
				if (soleMap != null && soleMap.get(own) == true) {
					worker.body = null;
					if (source != own)
						source.release();
					own.release();
				}
				loweredFunctions[position] = lowered;
				if (workerOverlay.hasPending()) {
					var log = workerOverlay.log;
					fnLogs[position] = log;
					fnOpStart[position] = workerOverlay.opStart;
					fnOpEnd[position] = log.ops.length;
					fnIntStart[position] = workerOverlay.intStart;
					fnFloatStart[position] = workerOverlay.floatStart;
					fnStrStart[position] = workerOverlay.strStart;
					fnGlobalTypeStart[position] = workerOverlay.globalTypeStart;
				}
			} catch (error:InternalError) {
				throw new InternalError('HashLink lowering failed for ${fn.name}${worker.failingRow()}: ${error.message}',
					error.span, error);
			} catch (missing:HlMissingEntity) {
				throw new InternalError('HashLink lowering failed for ${fn.name}${worker.failingRow()}: ${missing.message}');
			}
		}, 32);
		var merger = new HlLowerMerger(symbols, baseInts, baseFloats, baseStrings, baseTypes, baseGlobals);
		for (position in 0...count) {
			var lowered = loweredFunctions[position];
			if (lowered == null)
				throw new InternalError('Parallel lowering missing result for ${functions[position].name}');
			loweredFunctions[position] = null;
			var log = fnLogs[position];
			if (log != null) {
				fnLogs[position] = null;
				merger.merge(lowered, log, fnOpStart[position], fnOpEnd[position], fnIntStart[position],
					fnFloatStart[position], fnStrStart[position], fnGlobalTypeStart[position]);
			}
			code.functions.push(lowered);
		}
	}

	/**
	 * Three-phase parallel lowering for relocatable (compile-server / `--check-reuse`) builds:
	 * - Phase 1 (serial, read-only on `symbols`): classifies every function as skipped (`activePlan`), cached (`memos`),
	 *   or cache-miss. When misses `< PARALLEL_RELOCATABLE_MIN_FUNCTIONS`, lowers misses inline serially with zero worker overhead.
	 * - Phase 2 (parallel): each worker lowers its assigned misses into its own `HlLowerOverlay`, `HlWorkerRequestLog`,
	 *   and (when `memos != null`) `HlWorkerFactLog`, leaving shared `symbols`, `requestKeys`, and `view` untouched.
	 * - Phase 3a (serial, ascending program order): interleaves skipped entries, cache hits (`HlLink.resolve`), and
	 *   parallel-lowered misses (`merger.merge` + `merger.replayRequests` + fact replay) in exact program order so
	 *   symbol tables, `HlRelocations`, and `.hl` output are 100% byte-identical to single-threaded lowering.
	 * - Phase 3b (parallel when `pendingPositions.length >= PARALLEL_RELOCATE_MIN_FUNCTIONS` and `threads > 1`):
	 *   runs pure read-only `HlLink.fillAnswered` across workers with thread-local `HlRemap`s for all moved cache hits.
	 */
	function lowerFunctionsRelocatableParallel(program:IrProgram, threads:Int,
			memos:Null<compiler.backend.hl.incremental.HlFunctionQueries>,
			activePlan:Null<compiler.backend.hl.persistence.HlSectionManifest.HlManifestPlan>,
			current:compiler.backend.hl.incremental.HlRequestAnswers, serial:Int, extendedSerial:Int,
			changed:Null<Array<Int>>, relocated:Array<compiler.backend.hl.incremental.HlLoweredFunction>,
			relocatedTypes:Array<Int>, relocatedMoves:Array<Bool>):Void {
		var functions = program.functions, count = functions.length;
		var cachedEntries:Array<Null<compiler.backend.hl.incremental.HlLoweredFunction>> = [];
		cachedEntries.resize(count);
		var cachedSlots:Array<Int> = [];
		cachedSlots.resize(count);
		var missPositions:Array<Int> = [];
		var missSlots:Array<Int> = [];
		// Phase 1: fast serial classification without mutating `symbols`.
		for (position in 0...count) {
			if (activePlan != null && !activePlan.dirtySections[activePlan.manifest.functionHomes[position]]) {
				cachedSlots[position] = -2;
				continue;
			}
			var fn = functions[position];
			var slot = memos == null ? -1 : memos.lowered.slotFor(fn.symbol.functionKey()),
				entry = memos == null ? null : memos.loweredFor(slot, fn);
			cachedSlots[position] = slot;
			if (entry != null && memos != null)
				cachedEntries[position] = entry;
			else {
				missPositions.push(position);
				missSlots.push(slot);
			}
		}

		var missCount = missPositions.length;
		var pendingPositions:Array<Int> = [];
		var pendingSlots:Array<Int> = [];
		var pendingSame:Array<Bool> = [];
		if (missCount < PARALLEL_RELOCATABLE_MIN_FUNCTIONS) {
			for (position in 0...count) {
				var slot = cachedSlots[position];
				if (slot == -2) {
					code.functions.push(SKIPPED_FUNCTION);
					relocated.push(SKIPPED_LOWERED);
					relocatedTypes.push(-1);
					relocatedMoves.push(false);
					reusedFunctions++;
					continue;
				}
				var fn = functions[position];
				var entry = cachedEntries[position];
				if (entry != null && memos != null) {
					resolveCachedRelocatableHit(position, fn, slot, entry, memos, current, serial, extendedSerial,
						changed, relocated, relocatedTypes, relocatedMoves, pendingPositions, pendingSlots,
						pendingSame);
					if (code.functions.length == position)
						lowerRelocatableMissSerial(position, fn, slot, memos, serial, extendedSerial, changed,
							relocated, relocatedTypes, relocatedMoves);
					continue;
				}
				lowerRelocatableMissSerial(position, fn, slot, memos, serial, extendedSerial, changed, relocated,
					relocatedTypes, relocatedMoves);
			}
			if (memos != null && pendingPositions.length > 0)
				finishPendingRelocates(functions, threads, memos, current, serial, extendedSerial, changed,
					relocated, relocatedTypes, relocatedMoves, pendingPositions, pendingSlots, pendingSame);
			return;
		}

		// Phase 2: parallel lowering of cache misses against read-only `symbols` and `view`.
		view.warmForParallel();
		symbols.warmTypeIndex(program.objects, program.enums);
		var baseInts = symbols.ints.length,
			baseFloats = symbols.floats.length,
			baseStrings = symbols.stringCount,
			baseTypes = symbols.types.length,
			baseGlobals = symbols.globalCount;
		var recordFacts = memos != null;
		var loweredFunctions:Array<Null<HlFunction>> = [];
		loweredFunctions.resize(missCount);
		var symLogs:Array<Null<HlWorkerLog>> = [];
		symLogs.resize(missCount);
		var symOpStart:Array<Int> = [for (_ in 0...missCount) 0];
		var symOpEnd:Array<Int> = [for (_ in 0...missCount) 0];
		var symIntStart:Array<Int> = [for (_ in 0...missCount) 0];
		var symFloatStart:Array<Int> = [for (_ in 0...missCount) 0];
		var symStrStart:Array<Int> = [for (_ in 0...missCount) 0];
		var symGlobalTypeStart:Array<Int> = [for (_ in 0...missCount) 0];
		var reqLogs:Array<Null<HlWorkerRequestLog>> = [];
		reqLogs.resize(missCount);
		var reqOpStart:Array<Int> = [for (_ in 0...missCount) 0];
		var reqOpEnd:Array<Int> = [for (_ in 0...missCount) 0];
		var reqIntStart:Array<Int> = [for (_ in 0...missCount) 0];
		var reqFloatStart:Array<Int> = [for (_ in 0...missCount) 0];
		var reqStrStart:Array<Int> = [for (_ in 0...missCount) 0];
		var reqTypeStart:Array<Int> = [for (_ in 0...missCount) 0];
		var reqLayoutStart:Array<Int> = [for (_ in 0...missCount) 0];
		var factLogs:Array<Null<HlWorkerFactLog>> = [];
		if (recordFacts)
			factLogs.resize(missCount);
		var factStart:Array<Int> = recordFacts ? [for (_ in 0...missCount) 0] : [];
		var factEnd:Array<Int> = recordFacts ? [for (_ in 0...missCount) 0] : [];
		var sole = consumed;
		Parallel.forEachWith(missCount, threads, () -> createRelocatableWorker(this, recordFacts),
			(missIdx, worker) -> {
				var position = missPositions[missIdx];
				var fn = functions[position];
				var workerOverlay = worker.overlay, workerReqLog = worker.requestLog;
				if (workerOverlay == null || workerReqLog == null)
					throw new InternalError("Parallel relocatable lowering worker missing overlay or request log");
				workerOverlay.beginFunction();
				workerReqLog.beginFunction();
				var workerFactLog = worker.factLog;
				if (workerFactLog != null)
					workerFactLog.beginFunction();
				try {
					var own = fn.encodedBody(),
						source = worker.loweringBody(fn),
						lowered = worker.lowerFunction(source, fn.symbol.symbolId());
					var soleMap = sole;
					if (soleMap != null && soleMap.get(own) == true) {
						worker.body = null;
						if (source != own)
							source.release();
						own.release();
					}
					loweredFunctions[missIdx] = lowered;
					if (workerOverlay.hasPending()) {
						var log = workerOverlay.log;
						symLogs[missIdx] = log;
						symOpStart[missIdx] = workerOverlay.opStart;
						symOpEnd[missIdx] = log.ops.length;
						symIntStart[missIdx] = workerOverlay.intStart;
						symFloatStart[missIdx] = workerOverlay.floatStart;
						symStrStart[missIdx] = workerOverlay.strStart;
						symGlobalTypeStart[missIdx] = workerOverlay.globalTypeStart;
					}
					reqLogs[missIdx] = workerReqLog;
					reqOpStart[missIdx] = workerReqLog.opStart;
					reqOpEnd[missIdx] = workerReqLog.ops.length;
					reqIntStart[missIdx] = workerReqLog.intStart;
					reqFloatStart[missIdx] = workerReqLog.floatStart;
					reqStrStart[missIdx] = workerReqLog.strStart;
					reqTypeStart[missIdx] = workerReqLog.typeStart;
					reqLayoutStart[missIdx] = workerReqLog.layoutStart;
					if (workerFactLog != null && workerFactLog.hasPending()) {
						factLogs[missIdx] = workerFactLog;
						factStart[missIdx] = workerFactLog.start;
						factEnd[missIdx] = workerFactLog.kinds.length;
					}
				} catch (error:InternalError) {
					throw new InternalError('HashLink lowering failed for ${fn.name}${worker.failingRow()}: ${error.message}',
						error.span, error);
				} catch (missing:HlMissingEntity) {
					throw new InternalError('HashLink lowering failed for ${fn.name}${worker.failingRow()}: ${missing.message}');
				}
			}, 32);

		// Phase 3a: serial deterministic commit & request resolution in ascending program order.
		var merger = new HlLowerMerger(symbols, baseInts, baseFloats, baseStrings, baseTypes, baseGlobals);
		var nextMiss = 0;
		for (position in 0...count) {
			var slot = cachedSlots[position];
			if (slot == -2) {
				code.functions.push(SKIPPED_FUNCTION);
				relocated.push(SKIPPED_LOWERED);
				relocatedTypes.push(-1);
				relocatedMoves.push(false);
				reusedFunctions++;
				continue;
			}
			var fn = functions[position];
			if (nextMiss < missCount && missPositions[nextMiss] == position) {
				var missIdx = nextMiss++;
				var lowered = loweredFunctions[missIdx];
				if (lowered == null)
					throw new InternalError('Parallel lowering missing result for ${fn.name}');
				loweredFunctions[missIdx] = null;
				var symLog = symLogs[missIdx];
				var hasSymLog = symLog != null;
				if (symLog != null) {
					symLogs[missIdx] = null;
					merger.merge(lowered, symLog, symOpStart[missIdx], symOpEnd[missIdx], symIntStart[missIdx],
						symFloatStart[missIdx], symStrStart[missIdx], symGlobalTypeStart[missIdx]);
				}
				var keys:Array<Int> = [], ans:Array<Int> = [];
				requestKeys.startFunction();
				var reqLog = reqLogs[missIdx];
				if (reqLog != null) {
					reqLogs[missIdx] = null;
					merger.replayRequests(reqLog, reqOpStart[missIdx], reqOpEnd[missIdx], reqIntStart[missIdx],
						reqFloatStart[missIdx], reqStrStart[missIdx], reqTypeStart[missIdx], reqLayoutStart[missIdx],
						hasSymLog, requestKeys, keys, ans);
				}
				var entry = compiler.backend.hl.incremental.HlLoweredFunction.recorded(fn.name, fn, lowered, keys, ans);
				if (checkingLinks)
					verifyAnswers(entry);
				if (memos != null) {
					var missSlot = missSlots[missIdx];
					memos.lowered.begin(memos.database, missSlot);
					view.beginFunction();
					var fLog = factLogs[missIdx];
					if (fLog != null) {
						factLogs[missIdx] = null;
						var fKinds = fLog.kinds, fSymbols = fLog.symbols;
						for (i in factStart[missIdx]...factEnd[missIdx])
							view.recordRead(fKinds[i], fSymbols[i]);
					}
					view.endFunction();
					memos.keepLowered(missSlot, entry);
					if (changed != null)
						changed.push(position);
					memos.relocated(missSlot, serial, lowered.type, false);
				}
				relocated.push(entry);
				relocatedTypes.push(lowered.type);
				relocatedMoves.push(false);
				code.functions.push(lowered);
			} else {
				var entry = cachedEntries[position];
				if (entry != null && memos != null) {
					resolveCachedRelocatableHit(position, fn, slot, entry, memos, current, serial, extendedSerial,
						changed, relocated, relocatedTypes, relocatedMoves, pendingPositions, pendingSlots,
						pendingSame);
					if (code.functions.length == position)
						lowerRelocatableMissSerial(position, fn, slot, memos, serial, extendedSerial, changed,
							relocated, relocatedTypes, relocatedMoves);
				} else
					lowerRelocatableMissSerial(position, fn, slot, memos, serial, extendedSerial, changed, relocated,
						relocatedTypes, relocatedMoves);
			}
		}

		// Phase 3b: parallel read-only relocation verification (`HlLink.fillAnswered`) for moved cache hits.
		if (memos != null && pendingPositions.length > 0)
			finishPendingRelocates(functions, threads, memos, current, serial, extendedSerial, changed, relocated,
				relocatedTypes, relocatedMoves, pendingPositions, pendingSlots, pendingSame);
	}

	/**
	 * Phase 3a helper for a cached relocatable hit at `position`: resolves `entry.requests` against `current` in
	 * deterministic program order. Commits `same && !checkingLinks` and `STAYS` hits immediately, defers `MOVES`
	 * hits to Phase 3b (`pendingPositions`), and leaves `code.functions.length == position` on `STALE` so the caller
	 * lowers `fn` at `position`.
	 */
	function resolveCachedRelocatableHit(position:Int, fn:IrFunction, slot:Int,
			entry:compiler.backend.hl.incremental.HlLoweredFunction,
			memos:compiler.backend.hl.incremental.HlFunctionQueries,
			current:compiler.backend.hl.incremental.HlRequestAnswers, serial:Int, extendedSerial:Int,
			changed:Null<Array<Int>>, relocated:Array<compiler.backend.hl.incremental.HlLoweredFunction>,
			relocatedTypes:Array<Int>, relocatedMoves:Array<Bool>, pendingPositions:Array<Int>,
			pendingSlots:Array<Int>, pendingSame:Array<Bool>):Void {
		var same = keepsRelocation(memos, slot, entry, extendedSerial);
		if (same && !checkingLinks) {
			var moves = memos.relocatedMoves(slot), type = memos.relocatedType(slot);
			memos.relocated(slot, serial, type, moves);
			code.functions.push(entry.fn);
			relocated.push(entry);
			relocatedTypes.push(type);
			relocatedMoves.push(moves);
			reusedFunctions++;
			if (moves)
				movedFunctions++;
			return;
		}
		var status = compiler.backend.hl.incremental.HlLink.resolve(entry, current);
		if (status == compiler.backend.hl.incremental.HlLink.STALE) {
			if (same)
				throw new InternalError('--check-reuse: ${fn.name} relocates otherwise than in the tables this build extends');
			return;
		}
		if (!same && changed != null)
			changed.push(position);
		if (status == compiler.backend.hl.incremental.HlLink.STAYS) {
			var type = entry.fn.type;
			if (same && (memos.relocatedMoves(slot) || type != memos.relocatedType(slot)))
				throw new InternalError('--check-reuse: ${fn.name} relocates otherwise than in the tables this build extends');
			memos.relocated(slot, serial, type, false);
			code.functions.push(entry.fn);
			relocated.push(entry);
			relocatedTypes.push(type);
			relocatedMoves.push(false);
			reusedFunctions++;
			return;
		}
		// `MOVES`: defer pure `HlLink.fillAnswered` + remapped type lookup to Phase 3b.
		code.functions.push(entry.fn);
		relocated.push(entry);
		relocatedTypes.push(-1);
		relocatedMoves.push(true);
		pendingPositions.push(position);
		pendingSlots.push(slot);
		pendingSame.push(same);
	}

	/**
	 * Phase 3b: runs pure read-only `HlLink.fillAnswered` for all deferred `MOVES` hits (in parallel when
	 * `pendingPositions.length >= PARALLEL_RELOCATE_MIN_FUNCTIONS && threads > 1`, else serially inline), records
	 * relocated types into `relocatedTypes`/`memos`, and re-lowers any rare index-sharing conflict.
	 */
	function finishPendingRelocates(functions:Array<IrFunction>, threads:Int,
			memos:compiler.backend.hl.incremental.HlFunctionQueries,
			current:compiler.backend.hl.incremental.HlRequestAnswers,
			serial:Int, extendedSerial:Int, changed:Null<Array<Int>>,
			relocated:Array<compiler.backend.hl.incremental.HlLoweredFunction>, relocatedTypes:Array<Int>,
			relocatedMoves:Array<Bool>, pendingPositions:Array<Int>, pendingSlots:Array<Int>,
			pendingSame:Array<Bool>):Void {
		var pendingCount = pendingPositions.length;
		if (pendingCount >= PARALLEL_RELOCATE_MIN_FUNCTIONS && threads > 1) {
			Parallel.forEachWith(pendingCount, threads,
				() -> new compiler.backend.hl.incremental.HlSymbolRequest.HlRemap(),
				(idx, workerRemap) -> {
					var pos = pendingPositions[idx];
					var entry = relocated[pos];
					if (compiler.backend.hl.incremental.HlLink.fillAnswered(entry, current, workerRemap))
						relocatedTypes[pos] = workerRemap.get(compiler.backend.hl.incremental.HlRequestKeys.TYPES,
							entry.fn.type);
					else
						relocatedTypes[pos] = -2;
				}, 64);
		} else {
			for (idx in 0...pendingCount) {
				var pos = pendingPositions[idx];
				var entry = relocated[pos];
				if (compiler.backend.hl.incremental.HlLink.fillAnswered(entry, current, remap))
					relocatedTypes[pos] = remap.get(compiler.backend.hl.incremental.HlRequestKeys.TYPES, entry.fn.type);
				else
					relocatedTypes[pos] = -2;
			}
		}
		for (idx in 0...pendingCount) {
			var pos = pendingPositions[idx], slot = pendingSlots[idx], same = pendingSame[idx];
			var type = relocatedTypes[pos];
			if (type == -2) {
				if (same)
					throw new InternalError('--check-reuse: ${functions[pos].name} relocates otherwise than in the tables this build extends');
				relowerConflictedHit(pos, functions[pos], slot, memos, serial, relocated, relocatedTypes,
					relocatedMoves);
				continue;
			}
			if (same && (!memos.relocatedMoves(slot) || type != memos.relocatedType(slot)))
				throw new InternalError('--check-reuse: ${functions[pos].name} relocates otherwise than in the tables this build extends');
			memos.relocated(slot, serial, type, true);
			reusedFunctions++;
			movedFunctions++;
		}
	}

	/** Re-lowers a rare cache hit whose `HlLink.fillAnswered` detected a shared-index conflict, replacing slot `position`. */
	function relowerConflictedHit(position:Int, fn:IrFunction, slot:Int,
			memos:compiler.backend.hl.incremental.HlFunctionQueries, serial:Int,
			relocated:Array<compiler.backend.hl.incremental.HlLoweredFunction>,
			relocatedTypes:Array<Int>, relocatedMoves:Array<Bool>):Void {
		try {
			recordedKeys = [];
			recordedAnswers = [];
			requestKeys.startFunction();
			memos.lowered.begin(memos.database, slot);
			view.beginFunction();
			var own = fn.encodedBody(),
				source = loweringBody(fn),
				lowered = lowerFunction(source, fn.symbol.symbolId());
			var sole = consumed;
			if (sole != null && sole.get(own) == true) {
				this.body = null;
				if (source != own)
					source.release();
				own.release();
			}
			var keys = recordedKeys;
			if (keys == null)
				throw new InternalError("HashLink lowering: a function's requests were not recorded");
			var entry = compiler.backend.hl.incremental.HlLoweredFunction.recorded(fn.name, fn, lowered, keys,
				recordedAnswers);
			view.endFunction();
			recordedKeys = null;
			if (checkingLinks)
				verifyAnswers(entry);
			memos.keepLowered(slot, entry);
			memos.relocated(slot, serial, lowered.type, false);
			relocated[position] = entry;
			relocatedTypes[position] = lowered.type;
			relocatedMoves[position] = false;
			code.functions[position] = lowered;
		} catch (error:InternalError) {
			throw new InternalError('HashLink lowering failed for ${fn.name}${failingRow()}: ${error.message}',
				error.span, error);
		} catch (missing:HlMissingEntity) {
			throw new InternalError('HashLink lowering failed for ${fn.name}${failingRow()}: ${missing.message}');
		}
	}

	/** Lowers a single relocatable cache-miss function serially. */
	function lowerRelocatableMissSerial(position:Int, fn:IrFunction, slot:Int,
			memos:Null<compiler.backend.hl.incremental.HlFunctionQueries>, serial:Int, extendedSerial:Int,
			changed:Null<Array<Int>>, relocated:Array<compiler.backend.hl.incremental.HlLoweredFunction>,
			relocatedTypes:Array<Int>, relocatedMoves:Array<Bool>):Void {
		try {
			recordedKeys = [];
			recordedAnswers = [];
			requestKeys.startFunction();
			if (memos != null)
				memos.lowered.begin(memos.database, slot);
			view.beginFunction();
			var own = fn.encodedBody(),
				source = loweringBody(fn),
				lowered = lowerFunction(source, fn.symbol.symbolId());
			var sole = consumed;
			if (sole != null && sole.get(own) == true) {
				this.body = null;
				if (source != own)
					source.release();
				own.release();
			}
			var keys = recordedKeys;
			if (keys == null)
				throw new InternalError("HashLink lowering: a function's requests were not recorded");
			var entry = compiler.backend.hl.incremental.HlLoweredFunction.recorded(fn.name, fn, lowered, keys,
				recordedAnswers);
			view.endFunction();
			recordedKeys = null;
			if (checkingLinks)
				verifyAnswers(entry);
			if (memos != null) {
				memos.keepLowered(slot, entry);
				if (changed != null)
					changed.push(position);
				memos.relocated(slot, serial, lowered.type, false);
			}
			relocated.push(entry);
			relocatedTypes.push(lowered.type);
			relocatedMoves.push(false);
			code.functions.push(lowered);
		} catch (error:InternalError) {
			throw new InternalError('HashLink lowering failed for ${fn.name}${failingRow()}: ${error.message}',
				error.span, error);
		} catch (missing:HlMissingEntity) {
			throw new InternalError('HashLink lowering failed for ${fn.name}${failingRow()}: ${missing.message}');
		}
	}

	/**
	 * Lowers the program's declarations into the tables, before any function: its enum, interface and object types, its globals and
	 * the natives, with `runtimeEnums` the enums that need boxed descriptors.
	 */
	function lowerDeclarations(program:IrProgram, runtimeEnums:Array<compiler.ir.Ir.IrEnum>,
			runtimeNatives:Array<IrNative>):Void {
		// Patches cannot add object types, so every base module carries String.
		internType(IrType.Bytes);
		var boxedEnums = [for (declaration in runtimeEnums) declaration.name => true];
		for (declaration in program.enums)
			if (!boxedEnums.exists(declaration.name))
				symbols.internScalarEnumTag(declaration.name);
		for (enumDecl in runtimeEnums)
			symbols.reserveEnum(enumDecl);
		for (interfaceDecl in program.interfaces) {
			symbols.reserveInterface(interfaceDecl.name);
			interfaceBases.set(interfaceDecl.name, interfaceDecl.bases);
		}
		for (object in program.objects)
			symbols.reserveObject(object.name);
		if (fieldReserve > 0)
			nativeVisible = nativeVisibleObjects(program.objects, [runtimeNatives, cCallNatives]);
		var enumById = new SymbolMap<Int>();
		for (enumDecl in runtimeEnums) {
			var idx = symbols.internEnum(enumDecl);
			enumTypeIndices.set(enumDecl.name, idx);
			// A tag type names the enum's constants, so it goes with the declaration, whichever functions hold a tag.
			if (compiler.ir.passes.enums.IrEnumTagStorage.eligible(enumDecl))
				internType(IrType.EnumTag(SymbolTable.intern(enumDecl.name)));
			enumById.set(SymbolTable.intern(enumDecl.name), idx);
		}
		enumTypeIndicesById = enumById;
		var pendingInterfaces = program.interfaces.copy();
		while (pendingInterfaces.length > 0) {
			var progressed = false;
			var remainingInterfaces:Array<compiler.ir.Ir.IrInterface> = [];
			for (interfaceDecl in pendingInterfaces) {
				var ready = true;
				for (base in interfaceDecl.bases)
					if (!symbols.hasInterface(base))
						ready = false;
				if (ready) {
					symbols.internInterface(interfaceDecl);
					progressed = true;
				} else
					remainingInterfaces.push(interfaceDecl);
			}
			if (!progressed)
				throw new InternalError('Unable to order interface bases');
			pendingInterfaces = remainingInterfaces;
		}
		defineObjects(program.objects, valueObjectsOf(program));
		var objectById = new SymbolMap<Int>();
		for (name => index in objectTypeIndices)
			objectById.set(SymbolTable.intern(name), index);
		objectTypeIndicesById = objectById;
		for (field in program.staticFields)
			symbols.internGlobal(field.name, field.type);
		lowerNatives(runtimeNatives, true);
	}

	/**
	 * Takes away the globals lowering made for functions of `extended` that no function of this build names, `lowered` with the
	 * indices `indices`, of which the ones at `changed` are others than there: a build that makes its own tables has none of them,
	 * and a section would still own them.
	 */
	function dropUnnamedGlobals(extended:compiler.backend.hl.incremental.HlRelocations.HlLoweredTables,
			lowered:Array<compiler.backend.hl.incremental.HlLoweredFunction>, indices:Array<Int>,
			changed:Null<Array<Int>>, answers:compiler.backend.hl.incremental.HlRequestAnswers):Void {
		var before = extended.functionIndices;
		if (before == null)
			return;
		// By request, the global it made when a function no longer asks it, or null.
		var names:Array<Null<String>> = [], left = 0;
		function compare(was:compiler.backend.hl.incremental.HlLoweredFunction,
				kept:Null<compiler.backend.hl.incremental.HlLoweredFunction>):Void {
			if (kept != null && kept.requests.isSame(was.requests))
				return;
			for (index in 0...was.requests.length) {
				var key = was.requests.key(index);
				if (requestKeys.table(key) == compiler.backend.hl.incremental.HlRequestKeys.GLOBALS
					&& (key >= names.length || names[key] == null)) {
					var name = switch requestKeys.request(key) {
						case GlobalSlot(name, _, _): name;
						case EnumValue(enumName, constructor, _) if (!symbols.hasEnumTag(enumName)):
							HlSymbolTable.enumConstant(enumName, constructor);
						default: null;
					};
					if (name != null) {
						if (key >= names.length)
							names.resize(key + 1);
						names[key] = name;
						left++;
					}
				}
			}
		}
		if (before == indices && changed != null)
			for (position in changed)
				compare(extended.lowered[position], lowered[position]);
		else {
			var now:Array<Null<compiler.backend.hl.incremental.HlLoweredFunction>> = [];
			for (position in 0...lowered.length) {
				var index = indices[position];
				if (index >= now.length)
					now.resize(index + 1);
				now[index] = lowered[position];
			}
			for (position in 0...before.length) {
				var index = before[position];
				compare(extended.lowered[position], index < now.length ? now[index] : null);
			}
		}
		if (left == 0)
			return;
		for (entry in lowered) {
			if (left == 0)
				return;
			for (index in 0...entry.requests.length) {
				var key = entry.requests.key(index);
				if (key < names.length && names[key] != null) {
					names[key] = null;
					left--;
				}
			}
		}
		var gone:Array<String> = [];
		for (key in 0...names.length) {
			var name = names[key];
			if (name != null) {
				gone.push(name);
				answers.forget(key);
			}
		}
		symbols.retireGlobals(gone);
	}

	/** Takes what lowering made of declarations that read the same as this build's, or that it goes on from (`extendDeclarations`). */
	function takeDeclarations(kept:compiler.backend.hl.incremental.HlRelocations.HlLoweredDeclarations):Void {
		objectTypeIndices = kept.objectTypes;
		enumTypeIndices = kept.enumTypes;
		interfaceBases = kept.interfaceBases;
		view.share(kept.objectsByName);
		nativeVisible = kept.nativeVisible;
	}

	/**
	 * Lowers what `changes` says this build's declarations add to or change of those it took (`takeDeclarations`), into tables that
	 * start as `extended`. Returns the types that are defined otherwise than there, or no more. Under `--check-reuse` it lowers every object
	 * again, and one that `changes` leaves out must have the type it had.
	 */
	function extendDeclarations(program:IrProgram,
			changes:compiler.backend.hl.incremental.HlRelocations.HlDeclarationChanges,
			extended:HlSymbolTable, runtimeNatives:Array<IrNative>):Array<Int> {
		var defined = view.defined().copy(),
			types = objectTypeIndices.copy(),
			objects = checkingLinks ? program.objects : changes.objects,
			redefined:Array<Int> = [];
		for (name in changes.retired) {
			var index = types.get(name);
			if (index != null)
				redefined.push(index);
			symbols.retireObject(name);
			defined.remove(SymbolTable.intern(name));
			types.remove(name);
		}
		for (object in objects) {
			symbols.reopenObject(object.name);
			types.remove(object.name);
		}
		objectTypeIndices = types;
		view.share(defined);
		for (object in objects)
			symbols.reserveObject(object.name);
		var string = symbols.renumberString();
		if (string >= 0)
			redefined.push(string);
		defineObjects(objects, valueObjectsOf(program));
		symbols.retireGlobals(changes.retiredFields);
		for (field in changes.staticFields)
			symbols.internGlobal(field.name, field.type);
		var listed:Map<String, Bool> = [for (object in changes.objects) object.name => true];
		for (object in objects) {
			var index = objectTypeIndices.get(object.name);
			// A type these tables add is new to every reader of them.
			if (index == null || index >= extended.types.length
				|| HlSymbolTable.sameType(symbols.types[index], extended.types[index]))
				continue;
			if (!listed.exists(object.name))
				throw new InternalError('--check-reuse: ${object.name} reads as it did, but its type differs');
			redefined.push(index);
		}
		return redefined;
	}

	static function valueObjectsOf(program:IrProgram):SymbolMap<Bool> {
		var valueObjects = new SymbolMap<Bool>();
		for (object in program.objects)
			if (object.isValue)
				valueObjects.set(SymbolTable.intern(object.name), true);
		return valueObjects;
	}

	/** Defines the types of `objects`, each once its base and the objects its fields hold are known. */
	function defineObjects(objects:Array<IrObject>, valueObjects:SymbolMap<Bool>):Void {
		var pending = objects;
		while (pending.length > 0) {
			var progressed = false;
			var remaining:Array<IrObject> = [];
			for (object in pending) {
				var ready = true;
				if (object.base != null) {
					var baseName = Std.string(object.base);
					ready = objectTypeIndices.exists(baseName) || symbols.hasObjectMethods(baseName);
				}
				var fieldsReady = true;
				for (field in object.fields)
					if (!objectTypeReady(field.type))
						fieldsReady = false;
				if (ready && fieldsReady) {
					view.defineWithId(object, SymbolTable.intern(object.name));
					objectTypeIndices.set(object.name,
						symbols.internObject(object, functionIndices, valueObjects, implementedInterfaces(object),
						reservedSlots(object),
						typedInterfaces.entries.get(object.name)));
					progressed = true;
				} else
					remaining.push(object);
			}
			if (!progressed) {
				var sample = pending[0];
				throw new InternalError('Unable to order object metadata dependencies (first: ${sample.name}, base: ${sample.base})');
			}
			pending = remaining;
		}
	}

	/**
	 * Whether the memo in `slot` relocates into this build's tables as into the ones they extend, numbered `serial`: it was
	 * relocated there, and asked nothing this build answers otherwise (`refreshed`).
	 */
	function keepsRelocation(memos:compiler.backend.hl.incremental.HlFunctionQueries, slot:Int,
			entry:compiler.backend.hl.incremental.HlLoweredFunction, serial:Int):Bool {
		if (serial == 0 || !memos.relocatedInto(slot, serial))
			return false;
		var asked = refreshed;
		if (asked != null)
			for (index in 0...entry.requests.length) {
				var key = entry.requests.key(index);
				if (key < asked.length && asked[key])
					return false;
			}
		return true;
	}

	/** What a function's code names is what its requests answer in the tables it was lowered into. */
	function verifyAnswers(entry:compiler.backend.hl.incremental.HlLoweredFunction):Void {
		var current = answers;
		if (current == null)
			throw new InternalError("HashLink lowering: checking answers without them");
		var made = entry.requests, count = made.length;
		for (index in 0...count)
			if (current.answer(made.key(index)) != made.answer(index, count))
				throw new InternalError('--check-reuse: ${entry.name} recorded request ${Std.string(requestKeys.request(made.key(index)))} with answer ${made.answer(index, count)}, the tables answer ${current.answer(made.key(index))}');
	}

	/**
	 * A live build keeps a function because the caller says nothing it leans on changed. Lowering it again must give the same code
	 * and add nothing to the tables; if not, the set of regenerated functions was wrong.
	 */
	function verifyKept(fn:IrFunction, kept:HlFunction):Void {
		function sizes():String
			return [
				symbols.ints.length,
				symbols.floats.length,
				symbols.stringCount,
				symbols.types.length,
				symbols.globalCount
			].join(",");
		var before = sizes();
		var fresh:HlFunction;
		try
			fresh = lowerFunction(loweringBody(fn), fn.symbol.symbolId())
		catch (missing:HlMissingEntity) {
			// Only an object type or field the program no longer holds excuses it: a removed lambda whose code stored closures still run
			// keeps its old code on purpose, and there is nothing to compare it with. Lowering must have added nothing before it failed.
			if (sizes() != before)
				throw new InternalError('--check-reuse: lowering kept function ${fn.name} added symbols (ints, floats, strings, types, globals $before -> ${sizes()}) before failing: $missing');
			skippedKept.push('${fn.name} ($missing)');
			return;
		}
		if (sizes() != before)
			throw new InternalError('--check-reuse: kept function ${fn.name} added symbols when lowered again (ints, floats, strings, types, globals $before -> ${sizes()})');
		var difference = compiler.backend.hl.HlFunctionEquality.difference(kept, fresh);
		if (difference != null)
			throw new InternalError('--check-reuse: kept function ${fn.name} lowers to other code than its cached lowering: $difference');
	}

	function objectTypeReady(type:IrType):Bool
		return switch type {
			case Obj(nameSym):
				var name = nameSym.name();
				objectTypeIndices.exists(name) || symbols.hasType('obj:$name');
			case Function(arguments, result):
				var ready = objectTypeReady(result);
				for (argument in arguments)
					if (!objectTypeReady(argument))
						ready = false;
				ready;
			default: true;
		};

	/**
	 * Checks the element an access at `row` names, inline and once for the accesses of it that follow in the block
	 * (`HlArrayBounds.proveElement`): its array's header leads to a value array (`valueArrayView`), the index is in range (unless a
	 * loop that resizes nothing proved it) and, if `present`, the element was written, for arrays that keep a bit for that. When
	 * one does not hold it calls `native`, the row's own, which finds the same and raises its error: it never comes back, so the
	 * call is written after the function's blocks (`emitElementFailures`), where it makes nothing of a loop live across a call. A
	 * function with a try has it here: the VM asks that what runs inside a try be written between it and its handler.
	 */
	function requireElement(row:Int, present:Bool, native:Int, result:Int, block:Int, instructions:HlBodyBuilder,
			registers:Array<Int>, registerTypes:Array<Int>):Void {
		var body = requireBody(), array = body.operand(row, 0), index = body.operand(row, 1);
		if (arrayBounds.isElement(array, index, present))
			return;
		var register = requireRegister(index, registers),
			view = valueArrayView(array, instructions, registers, registerTypes),
			tested = arrayBounds.isElement(array, index, false),
			ranged = tested || arrayBounds.provenByLoop(array, index, block),
			asksPresence = present && HlLoweringDecisions.hasValidity(body.valueType(array)),
			slow = !tested || asksPresence ? freshLabel() : -1,
			ready = asksPresence || hasTry ? freshLabel() : -1;
		if (!tested)
			instructions.emit(HlOp.JumpNull, view.array, slow);
		if (asksPresence) {
			// The usual array has no unwritten element: one comparison proves both that the index is in range and the element there.
			var written = temporaryRegister(IrType.I32, registerTypes);
			instructions.emit(HlOp.GetMem, written, view.array,
				constantRegister(HlLoweringDecisions.VALUE_ARRAY_PRESENT_OFFSET, instructions, registerTypes));
			instructions.emit(HlOp.JumpUnsignedLess, register, written, ready);
		}
		if (!ranged) {
			var size = temporaryRegister(IrType.I32, registerTypes);
			instructions.emit(HlOp.GetMem, size, view.array,
				constantRegister(HlLoweringDecisions.ARRAY_SIZE_OFFSET, instructions, registerTypes));
			instructions.emit(HlOp.JumpUnsignedGreaterOrEqual, register, size, slow);
		}
		if (asksPresence) {
			instructions.emit(HlOp.JumpEqual, presenceBit(register, view, instructions, registerTypes),
				constantRegister(0, instructions, registerTypes), slow);
			if (!hasTry)
				instructions.emit(HlOp.Label, ready);
		}
		if (slow >= 0) {
			var failure:ElementFailure = {
				label: slow,
				row: row,
				native: native,
				result: result
			};
			if (hasTry) {
				instructions.emit(HlOp.Jump, ready);
				emitElementFailure(failure, instructions, registers, registerTypes);
				instructions.emit(HlOp.Label, ready);
			} else
				elementFailures.push(failure);
		}
		arrayBounds.proveElement(array, index, present);
	}

	/** The calls the checks of elements go to when they fail (`requireElement`), after the function's last block. */
	function emitElementFailures(instructions:HlBodyBuilder, debugLocations:Array<HlDebugLocation>,
			registers:Array<Int>, registerTypes:Array<Int>):Void {
		for (failure in elementFailures) {
			var start = instructions.length;
			emitElementFailure(failure, instructions, registers, registerTypes);
			appendDebugLocations(debugLocations, instructions.length - start,
				requireBody().position(failure.row));
		}
		elementFailures.truncate(0);
	}

	function emitElementFailure(failure:ElementFailure, instructions:HlBodyBuilder, registers:Array<Int>,
			registerTypes:Array<Int>):Void {
		instructions.emit(HlOp.Label, failure.label);
		instructions.emitPool(HlOp.CallN, failure.result, failure.native,
			operandRegisters(failure.row, 0, registers));
		// The code must end here for the VM too: the call has thrown.
		var neverThrown = temporaryRegister(IrType.Dyn, registerTypes);
		instructions.emit(HlOp.LoadNull, neverThrown);
		instructions.emit(HlOp.Throw, neverThrown);
	}

	/** Whether the function being lowered has a try. */
	var hasTry = false;

	/** The failures of the element checks lowered so far in the function (`requireElement`). */
	final elementFailures:Array<ElementFailure> = [];

	/** A register that is not 0 when the element at `index` of the value array `view` was written. */
	function presenceBit(index:Int, view:ValueArrayView, instructions:HlBodyBuilder, registerTypes:Array<Int>):Int {
		var bits = temporaryRegister(IrType.Bytes, registerTypes),
			byteIndex = temporaryRegister(IrType.I32, registerTypes),
			byte = temporaryRegister(IrType.I32, registerTypes),
			bit = temporaryRegister(IrType.I32, registerTypes);
		instructions.emit(HlOp.GetMem, bits, view.array,
			constantRegister(HlLoweringDecisions.VALUE_ARRAY_VALIDITY_OFFSET, instructions, registerTypes));
		instructions.emit(HlOp.UnsignedShiftRight, byteIndex, index, constantRegister(3, instructions, registerTypes));
		instructions.emit(HlOp.Add, byteIndex, byteIndex,
			constantRegister(HlLoweringDecisions.LANE_HEADER_BYTES, instructions, registerTypes));
		instructions.emit(HlOp.GetI8, byte, bits, byteIndex);
		instructions.emit(HlOp.BitAnd, bit, index, constantRegister(7, instructions, registerTypes));
		instructions.emit(HlOp.UnsignedShiftRight, byte, byte, bit);
		instructions.emit(HlOp.BitAnd, byte, byte, constantRegister(1, instructions, registerTypes));
		return byte;
	}

	/**
	 * Where the slot of the element an access at `row` names lies in the scalar lane, whose base is `data`: `index * stride + offset`,
	 * after the lane's type word. The product is kept for the element's other slots in the block.
	 */
	function scalarSlotPosition(row:Int, slot:InlineValueSlot, view:ValueArrayView, instructions:HlBodyBuilder,
			registers:Array<Int>, registerTypes:Array<Int>):Int {
		var body = requireBody(),
			key = arrayBounds.pair(body.operand(row, 0), body.operand(row, 1)),
			base = elementOffsets.get(key);
		if (base == null) {
			base = temporaryRegister(IrType.I32, registerTypes);
			instructions.emit(HlOp.Mul, base, requireRegister(body.operand(row, 1), registers), view.strideBytes);
			elementOffsets.set(key, base);
		}
		var position = temporaryRegister(IrType.I32, registerTypes);
		instructions.emit(HlOp.Add, position, base,
			constantRegister(HlLoweringDecisions.LANE_HEADER_BYTES + (slot.offset >> 3), instructions, registerTypes));
		return position;
	}

	/**
	 * Loads the reference lane of `view` into `data`, and gives where the reference `slot` of the element at `index` lies in it, after
	 * the lane's type word.
	 */
	function referenceSlotPosition(index:IrValueId, slot:InlineValueSlot, view:ValueArrayView, data:Int,
			instructions:HlBodyBuilder, registers:Array<Int>, registerTypes:Array<Int>):Int {
		var stride = temporaryRegister(IrType.I32, registerTypes),
			position = temporaryRegister(IrType.I32, registerTypes);
		instructions.emit(HlOp.GetMem, data, view.array,
			constantRegister(HlLoweringDecisions.VALUE_ARRAY_REFERENCES_OFFSET, instructions, registerTypes));
		instructions.emit(HlOp.GetMem, stride, view.array,
			constantRegister(HlLoweringDecisions.VALUE_ARRAY_REFERENCE_STRIDE_OFFSET, instructions, registerTypes));
		instructions.emit(HlOp.Mul, position, requireRegister(index, registers), stride);
		instructions.emit(HlOp.ShiftLeft, position, position, constantRegister(3, instructions, registerTypes));
		instructions.emit(HlOp.Add, position, position,
			constantRegister(HlLoweringDecisions.LANE_HEADER_BYTES + slot.offset * 8, instructions, registerTypes));
		return position;
	}

	/**
	 * A read of a value array element's scalar or reference, inline (`VALUE_ARRAY_ACCESS.md`): the element checked (`requireElement`),
	 * a load from its lane. A read nothing uses (`used`) only checks.
	 */
	function lowerValueArrayRead(row:Int, output:IrValueId, slot:InlineValueSlot, native:IrSymbol, used:Bool, block:Int,
			instructions:HlBodyBuilder, registers:Array<Int>, registerTypes:Array<Int>):Void {
		var body = requireBody(), array = body.operand(row, 0), index = body.operand(row, 1);
		if (!used && arrayBounds.isElement(array, index, true))
			return;
		var destination = defineRegister(output, registers, registerTypes);
		requireElement(row, true, requireFunctionBySymbol(native), destination, block, instructions, registers,
			registerTypes);
		if (!used)
			return;
		var view = valueArrayView(array, instructions, registers, registerTypes),
			data = temporaryRegister(IrType.Bytes, registerTypes);
		if (slot.reference) {
			instructions.emit(HlOp.GetMem, destination, data,
				referenceSlotPosition(index, slot, view, data, instructions, registers, registerTypes));
			return;
		}
		instructions.emit(HlOp.GetMem, data, view.array,
			constantRegister(HlLoweringDecisions.ARRAY_DATA_OFFSET, instructions, registerTypes));
		var position = scalarSlotPosition(row, slot, view, instructions, registers, registerTypes);
		// A Bool loads as one, at its own width.
		switch body.valueType(output) {
			case Bool: instructions.emit(HlOp.GetMem, destination, data, position);
			default:
				switch slot.width {
					case 8: instructions.emit(HlOp.GetI8, destination, data, position);
					case 16: instructions.emit(HlOp.GetI16, destination, data, position);
					default: instructions.emit(HlOp.GetMem, destination, data, position);
				}
		}
		if (slot.signed && slot.width < 32) {
			var shift = constantRegister(32 - slot.width, instructions, registerTypes);
			instructions.emit(HlOp.ShiftLeft, destination, destination, shift);
			instructions.emit(HlOp.ShiftRight, destination, destination, shift);
		}
	}

	/**
	 * A write of a value array element's scalar or reference, inline as the reads are (`lowerValueArrayRead`). An element is present
	 * once its write marks it (`__value_array_mark`), so a write asks only that the index is in range. The VM's `SetMem` of a
	 * reference goes through the collector's write barrier.
	 */
	function lowerValueArrayWrite(row:Int, output:IrValueId, slot:InlineValueSlot, native:IrSymbol, block:Int,
			instructions:HlBodyBuilder, registers:Array<Int>, registerTypes:Array<Int>):Void {
		var body = requireBody(),
			source = requireRegister(body.operand(row, body.operandCount(row) - 1), registers);
		requireElement(row, false, requireFunctionBySymbol(native), defineRegister(output, registers, registerTypes),
			block,
			instructions, registers, registerTypes);
		var view = valueArrayView(body.operand(row, 0), instructions, registers, registerTypes),
			data = temporaryRegister(IrType.Bytes, registerTypes);
		if (slot.reference) {
			var place = referenceSlotPosition(body.operand(row, 1), slot, view, data, instructions, registers,
				registerTypes);
			instructions.emit(HlOp.SetMem, data, place, source);
			return;
		}
		instructions.emit(HlOp.GetMem, data, view.array,
			constantRegister(HlLoweringDecisions.ARRAY_DATA_OFFSET, instructions, registerTypes));
		var position = scalarSlotPosition(row, slot, view, instructions, registers, registerTypes);
		switch slot.width {
			case 8: instructions.emit(HlOp.SetI8, data, position, source);
			case 16: instructions.emit(HlOp.SetI16, data, position, source);
			default: instructions.emit(HlOp.SetMem, data, position, source);
		}
	}

	/** Marks a value array element written: the native, unless its bit is set, as it is for every write but the first. */
	function lowerValueArrayMark(row:Int, output:IrValueId, native:IrSymbol, block:Int, instructions:HlBodyBuilder,
			registers:Array<Int>, registerTypes:Array<Int>):Void {
		var body = requireBody(), array = body.operand(row, 0), index = body.operand(row, 1);
		if (arrayBounds.isElement(array, index, true))
			return;
		var called = requireFunctionBySymbol(native), result = defineRegister(output, registers, registerTypes);
		requireElement(row, false, called, result, block, instructions, registers, registerTypes);
		if (HlLoweringDecisions.hasValidity(body.valueType(array))) {
			var marked = freshLabel(),
				view = valueArrayView(array, instructions, registers, registerTypes),
				register = requireRegister(index, registers),
				written = temporaryRegister(IrType.I32, registerTypes);
			instructions.emit(HlOp.GetMem, written, view.array,
				constantRegister(HlLoweringDecisions.VALUE_ARRAY_PRESENT_OFFSET, instructions, registerTypes));
			instructions.emit(HlOp.JumpUnsignedLess, register, written, marked);
			instructions.emit(HlOp.JumpNotEqual, presenceBit(register, view, instructions, registerTypes),
				constantRegister(0, instructions, registerTypes), marked);
			instructions.emitPool(HlOp.CallN, result, called, operandRegisters(row, 0, registers));
			instructions.emit(HlOp.Label, marked);
		}
		arrayBounds.proveElement(array, index, true);
	}

	/** A register holding `value`, loaded where it is asked for. */
	function constantRegister(value:Int, instructions:HlBodyBuilder, registerTypes:Array<Int>):Int {
		var register = temporaryRegister(IrType.I32, registerTypes);
		instructions.emit(HlOp.LoadInt, register, internInt(value));
		return register;
	}

	/**
	 * The value array `array`'s header leads to, as raw memory, and its stride in bytes; null for a header that is no value
	 * array's. A header stays the header it is, and the value array it leads to keeps its identity as it grows, so this is
	 * resolved once per array value within a block (`valueArrayViews`): the value array itself, or a forwarding header's
	 * data (`__value_array_retype`).
	 */
	function valueArrayView(array:IrValueId, instructions:HlBodyBuilder, registers:Array<Int>,
			registerTypes:Array<Int>):ValueArrayView {
		var known = definedViews.get(array) ?? valueArrayViews.get(array);
		if (known != null)
			return known;
		var view = resolveValueArrayView(array, instructions, registers, registerTypes);
		valueArrayViews.set(array, view);
		return view;
	}

	/**
	 * Resolves `array`'s view where the array value is defined (an argument or phi at its block's start, any other value
	 * right after its instruction), so it dominates every read of the value (`definedViews`).
	 */
	function defineValueArrayView(array:IrValueId, instructions:HlBodyBuilder, registers:Array<Int>,
			registerTypes:Array<Int>):Void
		if (hasViewedArrays && viewedArrays.exists(array) && !definedViews.exists(array))
			definedViews.set(array, resolveValueArrayView(array, instructions, registers, registerTypes));

	function resolveValueArrayView(array:IrValueId, instructions:HlBodyBuilder, registers:Array<Int>,
			registerTypes:Array<Int>):ValueArrayView {
		var header = requireRegister(array, registers),
			view:ValueArrayView = {
				array: temporaryRegister(IrType.Bytes, registerTypes),
				strideBytes: temporaryRegister(IrType.I32, registerTypes)
			},
			actual = temporaryRegister(IrType.TypeRef, registerTypes),
			actualPointer = temporaryRegister(IrType.RawPtr, registerTypes),
			expectedPointer = temporaryRegister(IrType.RawPtr, registerTypes),
			forwarded = freshLabel(),
			absent = freshLabel(),
			resolved = freshLabel(),
			strided = freshLabel();
		instructions.emit(HlOp.GetType, actual, header);
		instructions.emit(HlOp.UnsafeCast, actualPointer, actual);
		// As pointers: the VM compares type registers structurally, and every array header type is an array type.
		runtimeTypePointer(expectedPointer, HlLoweringDecisions.VALUE_ARRAY_HEADER_TYPE, instructions, registerTypes);
		instructions.emit(HlOp.JumpNotEqual, actualPointer, expectedPointer, forwarded);
		instructions.emit(HlOp.UnsafeCast, view.array, header);
		instructions.emit(HlOp.Jump, resolved);
		instructions.emit(HlOp.Label, forwarded);
		runtimeTypePointer(expectedPointer, HlLoweringDecisions.VALUE_ARRAY_FORWARD_TYPE, instructions, registerTypes);
		instructions.emit(HlOp.JumpNotEqual, actualPointer, expectedPointer, absent);
		var raw = temporaryRegister(IrType.Bytes, registerTypes);
		instructions.emit(HlOp.UnsafeCast, raw, header);
		instructions.emit(HlOp.GetMem, view.array, raw,
			constantRegister(HlLoweringDecisions.ARRAY_DATA_OFFSET, instructions, registerTypes));
		instructions.emit(HlOp.Jump, resolved);
		instructions.emit(HlOp.Label, absent);
		instructions.emit(HlOp.LoadNull, view.array);
		instructions.emit(HlOp.Label, resolved);
		instructions.emit(HlOp.JumpNull, view.array, strided);
		var strideBits = temporaryRegister(IrType.I32, registerTypes);
		instructions.emit(HlOp.GetMem, strideBits, view.array,
			constantRegister(HlLoweringDecisions.VALUE_ARRAY_STRIDE_OFFSET, instructions, registerTypes));
		instructions.emit(HlOp.UnsignedShiftRight, view.strideBytes, strideBits,
			constantRegister(3, instructions, registerTypes));
		instructions.emit(HlOp.Label, strided);
		return view;
	}

	/** `destination` becomes the runtime type a native names, as a pointer, kept in a global made on first use. */
	function runtimeTypePointer(destination:Int, native:String, instructions:HlBodyBuilder,
			registerTypes:Array<Int>):Void {
		var type = temporaryRegister(IrType.TypeRef, registerTypes),
			global = internGlobalSlot(native, IrType.TypeRef),
			ready = freshLabel();
		instructions.emit(HlOp.GlobalGet, type, global);
		instructions.emit(HlOp.JumpNotNull, type, ready);
		instructions.emit(HlOp.Call0, type, requireFunction(native));
		instructions.emit(HlOp.GlobalSet, global, type);
		instructions.emit(HlOp.Label, ready);
		instructions.emit(HlOp.UnsafeCast, destination, type);
	}

	/**
	 * Loads into `destination` the runtime type `type` names as a value. Storage of arrays records their element type (ADR
	 * 0034), so the type of an array of arrays is the runtime's descriptor for it, asked for once and kept in a global.
	 */
	function typeValue(destination:Int, type:IrType, instructions:HlBodyBuilder, registerTypes:Array<Int>):Void {
		var sizedNative = HlLoweringDecisions.sizedElementTypeNative(type);
		if (sizedNative != null) {
			runtimeTypePointer(destination, sizedNative, instructions, registerTypes);
			return;
		}
		var nested = HlLoweringDecisions.nestedArrayElement(type);
		if (nested == null) {
			instructions.emit(HlOp.LoadType, destination, switch type {
				case Virtual(nameSym): interfaceType(nameSym.name());
				default: internType(type);
			});
			return;
		}
		var cached = temporaryRegister(IrType.TypeRef, registerTypes),
			global = internGlobalSlot(HlLoweringDecisions.ARRAY_TYPE_OF + ":" + IrTypeIdentity.text(nested),
				IrType.TypeRef),
			ready = freshLabel();
		instructions.emit(HlOp.GlobalGet, cached, global);
		instructions.emit(HlOp.JumpNotNull, cached, ready);
		var element = temporaryRegister(IrType.TypeRef, registerTypes);
		typeValue(element, nested, instructions, registerTypes);
		instructions.emit(HlOp.Call1, cached, requireFunction(HlLoweringDecisions.ARRAY_TYPE_OF), element);
		instructions.emit(HlOp.GlobalSet, global, cached);
		instructions.emit(HlOp.Label, ready);
		instructions.emit(HlOp.UnsafeCast, destination, cached);
	}

	/**
	 * Lowers or relocates a single function at `position` that was initially skipped by `manifestPlan` (e.g. when
	 * `$shared` becomes dirty after dirty sections introduce a brand-new lazy `$shared` global).
	 */
	function lowerSkippedManifestFunctionInPlace(position:Int, fn:IrFunction,
			memos:Null<compiler.backend.hl.incremental.HlFunctionQueries>,
			current:Null<compiler.backend.hl.incremental.HlRequestAnswers>, serial:Int, extendedSerial:Int,
			changed:Null<Array<Int>>, relocated:Array<compiler.backend.hl.incremental.HlLoweredFunction>,
			relocatedTypes:Array<Int>, relocatedMoves:Array<Bool>):Void {
		var slot = memos == null ? -1 : memos.lowered.slotFor(fn.symbol.functionKey()),
			entry = memos == null ? null : memos.loweredFor(slot, fn);
		if (entry != null && memos != null && current != null) {
			var relocation = compiler.backend.hl.incremental.HlLink.relocate(entry, current, remap);
			if (relocation != compiler.backend.hl.incremental.HlLink.STALE) {
				var moves = relocation == compiler.backend.hl.incremental.HlLink.MOVES,
					type = moves ? remap.get(compiler.backend.hl.incremental.HlRequestKeys.TYPES,
						entry.fn.type) : entry.fn.type;
				if (changed != null)
					changed.push(position);
				memos.relocated(slot, serial, type, moves);
				code.functions[position] = entry.fn;
				relocated[position] = entry;
				relocatedTypes[position] = type;
				relocatedMoves[position] = moves;
				if (moves)
					movedFunctions++;
				return;
			}
		}
		if (reusedFunctions > 0)
			reusedFunctions--;
		try {
			if (relocatable) {
				recordedKeys = [];
				recordedAnswers = [];
				requestKeys.startFunction();
				if (memos != null)
					memos.lowered.begin(memos.database, slot);
				view.beginFunction();
			}
			var own = fn.encodedBody(),
				source = loweringBody(fn),
				lowered = lowerFunction(source, fn.symbol.symbolId());
			var sole = consumed;
			if (sole != null && sole.get(own) == true) {
				this.body = null;
				if (source != own)
					source.release();
				own.release();
			}
			if (relocatable) {
				var keys = recordedKeys;
				if (keys == null)
					throw new InternalError("HashLink lowering: a function's requests were not recorded");
				var fresh = compiler.backend.hl.incremental.HlLoweredFunction.recorded(fn.name, fn, lowered, keys,
					recordedAnswers);
				view.endFunction();
				recordedKeys = null;
				if (checkingLinks)
					verifyAnswers(fresh);
				if (memos != null) {
					memos.keepLowered(slot, fresh);
					if (changed != null)
						changed.push(position);
					memos.relocated(slot, serial, lowered.type, false);
				}
				code.functions[position] = lowered;
				relocated[position] = fresh;
				relocatedTypes[position] = lowered.type;
				relocatedMoves[position] = false;
			} else {
				code.functions[position] = lowered;
			}
		} catch (error:InternalError) {
			throw new InternalError('HashLink lowering failed for ${fn.name}${failingRow()}: ${error.message}',
				error.span, error);
		} catch (missing:HlMissingEntity) {
			throw new InternalError('HashLink lowering failed for ${fn.name}${failingRow()}: ${missing.message}');
		}
	}

	/** The row a lowering error was raised in, with its opcode and output type, as text to put after the function's name. */
	function failingRow():String {
		var current = body, row = loweringRow;
		loweringRow = -1;
		if (current == null || row < 0)
			return "";
		var output = current.output(row);
		return ' at row $row (${current.opcode(row).name()}${output.exists() ? " -> " + current.valueType(output) : ""})';
	}

	static function arrayStorageElement(array:IrType):IrType
		return switch array {
			case Array(element): element;
			default: throw new InternalError('Expected an array, got $array');
		};

	/** The HashLink register type an 8- or 16-bit array element is read and written through, or null for any other array. */
	function narrowArrayStorage(array:IrType):Null<Int>
		return switch array {
			case Array(I8 | U8): internNativeStorage(I32, {size: 1, signed: false});
			case Array(I16 | U16): internNativeStorage(I32, {size: 2, signed: false});
			default: null;
		};

	static function rawArrayShift(array:IrType):Null<Int>
		return switch array {
			case Array(I32): 2;
			case Array(F64): 3;
			default: null;
		};

	static function ensureNative(natives:Array<IrNative>, name:String, arguments:Array<IrType>, result:IrType,
			?library:String, ?symbol:String):Void {
		var nativeLibrary = library ?? "haxeon_runtime", nativeSymbol = symbol ?? name;
		for (native in natives)
			if (native.name == name) {
				checkSameNative(native, arguments, result, nativeLibrary, nativeSymbol);
				return;
			}
		natives.push({
			name: name,
			library: nativeLibrary,
			symbol: nativeSymbol,
			arguments: arguments,
			result: result
		});
	}

	/**
	 * `ensureNative` of `native` on a list whose natives `byName` has by name: a program's whole list is too long to search. A
	 * native already there with another signature goes into `changed` when there is one (the list began as a published
	 * module's), and is an internal error when there is not.
	 */
	static function addNative(natives:Array<IrNative>, byName:SymbolMap<IrNative>, native:IrNative,
			changed:Null<Array<String>>):Void {
		var nameId = SymbolTable.intern(native.name);
		var known = byName.get(nameId);
		if (known != null) {
			if (known == native)
				return;
			if (changed == null)
				checkSameNative(known, native.arguments, native.result, native.library, native.symbol);
			else if (!sameNative(known, native.arguments, native.result, native.library, native.symbol)
				&& !changed.contains(native.name))
				changed.push(native.name);
			return;
		}
		var added:IrNative = {
			name: native.name,
			library: native.library,
			symbol: native.symbol,
			arguments: native.arguments,
			result: native.result
		};
		natives.push(added);
		byName.set(nameId, added);
	}

	static function sameNative(native:IrNative, arguments:Array<IrType>, result:IrType, library:String,
			symbol:String):Bool
		return native.library == library && native.symbol == symbol && IrTypeIdentity.same(native.result, result)
			&& IrTypeIdentity.sameList(native.arguments, arguments);

	static function checkSameNative(native:IrNative, arguments:Array<IrType>, result:IrType, library:String,
			symbol:String):Void
		if (!sameNative(native, arguments, result, library, symbol))
			throw new InternalError('Conflicting HashLink runtime native signature for "${native.name}": ${native.arguments} -> ${native.result}, expected $arguments -> $result');

	function lowerNatives(runtimeNatives:Array<IrNative>, includeTypes:Bool):Void {
		for (native in runtimeNatives)
			lowerNative(native, includeTypes);
		for (native in cCallNatives)
			lowerNative(native, includeTypes);
	}

	/**
	 * The name a native has in HashLink's table. HashLink's JIT reads a String's `length` field in place of calling
	 * `__string_length`, and the field may be uncounted (ADR 0012), so the runtime's counting read goes by another name.
	 */
	static function hashLinkSymbol(native:IrNative):String
		return native.library == "haxeon_runtime" && native.symbol == "__string_length"
			? "__string_utf16_length" : native.symbol;

	function lowerNative(native:IrNative, includeTypes:Bool):Void {
		code.natives.push({
			library: internString(native.library),
			name: internString(hashLinkSymbol(native)),
			type: includeTypes ? internFunctionType(isReceiverQuery(native) ? [Dyn, Dyn] : native.arguments,
				native.result) : 0,
			functionIndex: requireFunction(native.name)
		});
	}

	/**
	 * Whether `native` is a closure receiver query: each closure type declares one with its own argument types, but HashLink
	 * calls the runtime function with its closures as `dynamic`.
	 */
	static inline function isReceiverQuery(native:IrNative):Bool
		return native.library == "haxeon_runtime" && native.symbol == IrScalarClosures.RECEIVER_QUERY;

	/** The body `fn` is lowered from: its own (`IrFunction.encodedBody`), with an edge block on each branch into a block with phis. */
	function loweringBody(fn:IrFunction):IrBody
		return scratch.phiEdges.splitBody(fn.encodedBody(), scratch.bodyBuilder);

	/** The body of the function being lowered, which every method that lowers part of it reads. */
	inline function requireBody():IrBody {
		var current = body;
		if (current == null)
			throw new InternalError("No function is being lowered");
		return current;
	}

	function lowerFunction(source:IrBody, fnSymbol:SymbolId):HlFunction {
		this.body = source;
		loweringRow = -1;
		var body = source;
		nextLabel = 0;
		for (block in 0...body.blockCount())
			if (body.blockId(block) >= nextLabel)
				nextLabel = body.blockId(block) + 1;
		// The analyses read the body as it is, so they share its graph.
		var graph = scratch.graph.reset(body),
			receiverClassId = compiler.ir.analysis.IrNonNullFacts.receiverClassId(body),
			receiver = !receiverClassId.isNone()
				&& compiler.ir.analysis.IrNonNullFacts.isMethodReceiver(body, view.shapeById(receiverClassId)),
			nonNull = compiler.ir.analysis.IrNonNullFacts.analyzeBody(body, graph, scratch.nonNull, receiver,
				view.nonNullById, view.nonNullArgumentsById(fnSymbol), view.nonNullReturnById, view.nonNullGlobalById,
				isPackedValueField),
			exactTypes = scratch.exactTypes.reset(body, graph);
		// Tables about values are indexed by value id, which is dense within a function: a register (-1 before its
		// definition), whether the value is a null constant, and how many operands read it.
		var valueLimit = body.valueLimit();
		var registers = compiler.ir.IrPassScratch.filledInts(scratch.registers, valueLimit, -1);
		var registerTypes = scratch.registerTypes;
		registerTypes.truncate(0);
		var nullValues = compiler.ir.IrPassScratch.filledBools(scratch.nullValues, valueLimit, false);
		var hasPointerOffsets = false;
		hasFoldedAddresses = false;
		var uses = compiler.ir.IrPassScratch.filledInts(scratch.uses, valueLimit, 0);
		var catchValues = compiler.ir.IrPassScratch.filledInts(scratch.catchValues, nextLabel, -1);
		viewedArrays.clear();
		definedViews.clear();
		hasViewedArrays = false;
		var accesses = valueArrayAccesses;
		for (index in 0...body.argumentCount())
			defineRegister(body.argument(index), registers, registerTypes);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), terminator = body.terminatorRow(block);
			while (row >= 0) {
				for (operand in 0...body.operandCount(row))
					uses[body.operand(row, operand)]++;
				if (row != terminator) {
					var output = body.output(row);
					if (output.exists())
						defineRegister(output, registers, registerTypes);
					switch body.opcode(row) {
						case IrOpcode.ConstNull:
							nullValues[output] = true;
						case IrOpcode.PointerOffset:
							hasPointerOffsets = true;
						case IrOpcode.Catch:
							catchValues[body.blockId(block)] = output;
						case IrOpcode.Call if (accesses.isInline(body, row)):
							viewedArrays.set(body.operand(row, 0), true);
							hasViewedArrays = true;
						default:
					}
				}
				row = body.nextRow(row);
			}
		}
		var scalarOptionals = scratch.scalarLocals;
		scalarOptionals.reset(body, view, allocateRegister);
		if (hasPointerOffsets)
			foldPointerOffsets(uses);
		// An array boxed only to be cast back to an array, as a coercion between array types does, is the same HashLink array
		// (`HlType.Array` carries no element type): the cast takes the array itself unchecked, and the box is not made.
		var arrayRecasts = compiler.ir.IrPassScratch.filledInts(scratch.arrayRecasts, valueLimit, -1),
			unboxedArrays = scratch.unboxedArrays;
		unboxedArrays.clear();
		if (body.mayContain(IrOpcode.ToDyn) && body.mayContain(IrOpcode.SafeCast))
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block), terminator = body.terminatorRow(block);
				while (row >= 0 && row != terminator) {
					if (HlLoweringDecisions.isArrayRecast(body, row, uses)) {
						arrayRecasts[body.output(body.nextRow(row))] = body.operand(row, 0);
						unboxedArrays.add(body.output(row));
					}
					row = body.nextRow(row);
				}
			}
		groupPhiMoves();

		// Each value's debug bindings, in the order the body has them: the first, and from each the next for the same value.
		var bindingCount = body.bindingCount(),
			firstBinding = compiler.ir.IrPassScratch.filledInts(scratch.firstBinding, valueLimit, -1),
			nextBinding = compiler.ir.IrPassScratch.filledInts(scratch.nextBinding, bindingCount, -1),
			debugAssignments = scratch.debugAssignments,
			assignmentBindings = scratch.assignmentBindings;
		debugAssignments.truncate(0);
		assignmentBindings.truncate(0);
		if (bindingCount > 0) {
			var index = bindingCount;
			while (index > 0) {
				index--;
				var value = body.bindingValue(index);
				nextBinding[index] = firstBinding[value];
				firstBinding[value] = index;
			}
			for (argument in 0...body.argumentCount()) {
				var binding = firstBinding[body.argument(argument)];
				while (binding >= 0) {
					debugAssignments.push(internString(body.bindingName(binding)));
					debugAssignments.push(-1);
					debugAssignments.push(-1);
					assignmentBindings.push(binding);
					binding = nextBinding[binding];
				}
			}
		}
		arrayBounds.startFunction(body, graph);
		elementFailures.truncate(0);
		hasTry = graph.hasTry;
		exitOffsets.clear();
		var instructions = scratch.hlBody, debugLocations = scratch.debugLocations;
		instructions.reset();
		debugLocations.truncate(0);
		// A jump to the block written next is left out: control falls through to it.
		fusedDynGetCasts.truncate(0);
		var emitted = layOut(), layoutPositions = scratch.layoutPositions;
		for (layoutIndex in 0...emitted.length) {
			var block = emitted[layoutIndex],
				id = body.blockId(block),
				fallsThroughTo = layoutIndex + 1 < emitted.length ? body.blockId(emitted[layoutIndex + 1]) : -1,
				terminator = body.terminatorRow(block),
				last = body.lastRow(block);
			if (last == terminator)
				last = terminator >= 0 ? body.previousRow(terminator) : -1;
			instructions.emit(HlOp.Label, id);
			debugLocations.push(debugLocation(blockPosition(body, block)));
			// Arguments and phis are defined when the block starts: their value array views are resolved here.
			if (hasViewedArrays) {
				var viewStart = instructions.length;
				if (block == 0)
					for (argument in 0...body.argumentCount())
						defineValueArrayView(body.argument(argument), instructions, registers, registerTypes);
				var row = body.firstRow(block);
				while (row >= 0 && row != terminator) {
					if (body.opcode(row) == IrOpcode.Phi)
						defineValueArrayView(body.output(row), instructions, registers, registerTypes);
					row = body.nextRow(row);
				}
				appendDebugLocations(debugLocations, instructions.length - viewStart, blockPosition(body, block));
			}
			// A comparison that ends its block and feeds only that block's branch becomes the branch itself, with
			// no Bool in between: the loop test then costs one compare-and-jump instead of a compare, two moves and a test.
			var fusedCondition = -1,
				fusedStringEqualRow = -1,
				fusedOp = -1,
				fusedA = 0,
				fusedB = 0,
				fusedFloat = false;
			if (terminator >= 0 && last >= 0 && body.opcode(terminator) == IrOpcode.Branch
				&& body.auxInt(terminator, 0) != body.auxInt(terminator, 1)) {
				var condition = body.operand(terminator, 0);
				if (uses[condition] == 1 && firstBinding[condition] < 0
					&& (body.output(last):Int) == (condition:Int))
					switch body.opcode(last) {
						case IrOpcode.Less, IrOpcode.LessEqual, IrOpcode.Equal, IrOpcode.ExactTypeTest:
							fusedCondition = condition;
						case IrOpcode.Call if (body.operandCount(last) == 2):
							var callKind = HlLoweringDecisions.classifyCall(body.symbol(last).name,
								body.symbol(last).intrinsic());
							if (isPointerTest(callKind))
								fusedCondition = condition;
							else if (callKind == StringEqual) {
								fusedCondition = condition;
								fusedStringEqualRow = last;
							}
						default:
					}
			}
			arrayBounds.startBlock(id);
			// Clearing a map a loop once walked makes a record of it, even when the map is empty, as it is for nearly every block.
			if (!Maps.isEmpty(elementOffsets))
				elementOffsets.clear();
			// An offset depends on its index alone, so it holds in a block entered only from the one that computed it.
			var entered = graph.predecessorCount(id) == 1 ? exitOffsets.get(graph.predecessor(id, 0)) : null;
			if (entered != null) {
				var at = 0;
				while (at < entered.length) {
					elementOffsets.set(arrayBounds.pair(IrValueId.of(entered[at]), IrValueId.of(entered[at + 1])),
						entered[at + 2]);
					at += 3;
				}
			}
			valueArrayViews.clear();
			var row = body.firstRow(block);
			while (row >= 0 && row != terminator) {
				var instructionStart = instructions.length, opcode = body.opcode(row);
				arrayBounds.step(row);
				var output = body.output(row), receiver = HlLoweringDecisions.receiverOf(body, row);
				if (receiver.exists() && scalarOptionals.get(receiver) == null && !nonNull.has(row))
					instructions.emit(HlOp.NullCheck, requireRegister(receiver, registers));
				loweringRow = row;
				lowerRow(row, opcode, output, id, fusedCondition, registers, registerTypes, instructions, uses,
					nonNull, exactTypes, firstBinding, arrayRecasts, catchValues);
				if (fusedCondition >= 0 && (output:Int) == fusedCondition && fusedPendingOp >= 0) {
					fusedOp = fusedPendingOp;
					fusedA = fusedPendingA;
					fusedB = fusedPendingB;
					fusedFloat = fusedPendingFloat;
					fusedPendingOp = -1;
				}
				if (output.exists())
					defineValueArrayView(output, instructions, registers, registerTypes);
				appendDebugLocations(debugLocations, instructions.length - instructionStart, body.position(row));
				if (output.exists() && instructions.length > instructionStart)
					assignBindings(firstBinding[output], nextBinding, instructionStart);
				row = body.nextRow(row);
			}
			arrayBounds.endBlock(id);
			// The handler of a try begun here may be entered before the offsets computed after that.
			if (!arrayBounds.beganTry && !Maps.isEmpty(elementOffsets)) {
				var offsets:Array<Int> = [];
				for (pair => register in elementOffsets) {
					offsets.push(arrayBounds.pairArray(pair));
					offsets.push(arrayBounds.pairIndex(pair));
					offsets.push(register);
				}
				exitOffsets.set(id, offsets);
			}
			if (terminator < 0)
				throw new InternalError('Reachable IR block $id has no terminator');
			var terminatorStart = instructions.length;
			switch body.opcode(terminator) {
				case IrOpcode.Unreachable:
					// The fatal runtime native aborts the process and is not an exception, so no Haxe code can catch it. The block still needs an
					// ending the bytecode accepts: a throw of null that is never reached.
					instructions.emit(HlOp.Call0, temporaryRegister(IrType.Void, registerTypes),
						requireFunction("__unreachable"));
					var neverThrown = temporaryRegister(IrType.Dyn, registerTypes);
					instructions.emit(HlOp.LoadNull, neverThrown);
					instructions.emit(HlOp.Throw, neverThrown);
				case IrOpcode.Return:
					instructions.emit(HlOp.Return, requireRegister(body.operand(terminator, 0), registers));
				case IrOpcode.Throw:
					instructions.emit(HlOp.Throw, requireRegister(body.operand(terminator, 0), registers));
				case IrOpcode.Rethrow:
					instructions.emit(HlOp.Rethrow, requireRegister(body.operand(terminator, 0), registers));
				case IrOpcode.Jump:
					var target = body.aux(terminator);
					if (hasPhiMoves(id, target)) {
						emitPhiMoves(id, registers, registerTypes, instructions);
						for (write in 0...scratch.writtenValues.length)
							assignBindings(firstBinding[scratch.writtenValues[write]], nextBinding,
								scratch.writtenPositions[write]);
					}
					if (target != fallsThroughTo)
						instructions.emit(HlOp.Jump, target);
				case IrOpcode.Branch:
					var condition = body.operand(terminator, 0),
						yes = body.auxInt(terminator, 0),
						no = body.auxInt(terminator, 1);
					if (hasPhiMoves(id, yes) || hasPhiMoves(id, no))
						throw new InternalError("Phi elimination requires split critical edges");
					if (yes == no) {
						if (yes != fallsThroughTo)
							instructions.emit(HlOp.Jump, yes);
					} else if (fusedStringEqualRow >= 0) {
						lowerStringEqualBranch(fusedStringEqualRow, yes, no, fallsThroughTo, registers, registerTypes,
							instructions, nonNull);
					} else if (yes == fallsThroughTo && no != fallsThroughTo) {
						// The taken side is written next: jump to the other side on the complement, and fall through.
						if (fusedOp >= 0)
							emitComplementJump(instructions, cast fusedOp, fusedA, fusedB, no, fusedFloat);
						else
							instructions.emit(HlOp.JumpFalse, requireRegister(condition, registers), no);
					} else {
						if (fusedOp >= 0)
							emitFusedJump(instructions, cast fusedOp, fusedA, fusedB, yes);
						else
							instructions.emit(HlOp.JumpTrue, requireRegister(condition, registers), yes);
						if (no != fallsThroughTo)
							instructions.emit(HlOp.Jump, no);
					}
				case IrOpcode.Switch:
					var count = body.successorCount(terminator), otherwise = body.auxInt(terminator, 0);
					for (index in 0...count)
						if (hasPhiMoves(id, body.successor(terminator, index)))
							throw new InternalError("Phi elimination requires split critical edges");
					// HashLink's jump table takes only forward offsets: a target laid out before this block is reached through a
					// jump placed after the table. Values outside it fall through to the jump to `otherwise`.
					var stubLabels = scratch.stubLabels,
						stubTargets = scratch.stubTargets,
						entries = scratch.switchEntries;
					stubLabels.truncate(0);
					stubTargets.truncate(0);
					entries.truncate(0);
					for (index in 0...count - 1) {
						var target = body.auxInt(terminator, 2 + index);
						if (layoutPositions[target] > layoutIndex)
							entries.push(target);
						else {
							var stub = -1;
							for (existing in 0...stubTargets.length)
								if (stubTargets[existing] == target)
									stub = stubLabels[existing];
							if (stub < 0) {
								stub = freshLabel();
								stubLabels.push(stub);
								stubTargets.push(target);
							}
							entries.push(stub);
						}
					}
					instructions.emitPool(HlOp.Switch, requireRegister(body.operand(terminator, 0), registers), 0,
						entries);
					if (otherwise != fallsThroughTo || stubLabels.length > 0)
						instructions.emit(HlOp.Jump, otherwise);
					for (stub in 0...stubLabels.length) {
						instructions.emit(HlOp.Label, stubLabels[stub]);
						instructions.emit(HlOp.Jump, stubTargets[stub]);
					}
				default:
					throw new InternalError('IR body row $terminator is not a terminator');
			}
			appendDebugLocations(debugLocations, instructions.length - terminatorStart, body.position(terminator));
		}
		emitElementFailures(instructions, debugLocations, registers, registerTypes);

		var scopedAssignments:Null<Array<Int>> = null;
		if (debugAssignments.length > 0) {
			var assignments:Array<Int> = [],
				scopeEnds = compiler.ir.IrPassScratch.filledInts(scratch.scopeEnds, body.bindingCount(), -2);
			assignments.resize(debugAssignments.length);
			collectLocatedRuns(debugLocations);
			var at = 0;
			for (index in 0...assignmentBindings.length) {
				var position = debugAssignments[at + 1];
				assignments[at] = debugAssignments[at];
				assignments[at + 1] = position;
				assignments[at + 2] = position < 0 ? -1 : scopeEndPosition(assignmentBindings[index], position,
					instructions.length, scopeEnds);
				at += 3;
			}
			scopedAssignments = assignments;
		}
		var name = body.name, argumentCount = body.argumentCount(), result = IrTypeIds.type(body.result);
		var key = view.typedInterfaceKeyById(fnSymbol);
		if (key != null) {
			var handleType = IrType.Abstract(SymbolTable.intern(HlTypedMethodTables.SLOT_TYPE)),
				handle = temporaryRegister(handleType, registerTypes),
				keyRegister = temporaryRegister(IrType.TypeRef, registerTypes),
				receiver = temporaryRegister(IrType.Dyn, registerTypes),
				entry = temporaryRegister(IrType.Abstract(SymbolTable.intern(HlTypedMethodTables.ENTRY_TYPE)),
					registerTypes),
				callable = temporaryRegister(IrType.Function([IrType.Dyn]
					.concat([for (i in 1...argumentCount) body.valueType(body.argument(i))]), result),
					registerTypes),
				resultRegister = temporaryRegister(result, registerTypes),
				global = internGlobalSlot("$typed-method-slot:" + key, handleType),
				fallback = freshLabel(),
				initialize = freshLabel(),
				ready = freshLabel();
			var fast = scratch.resetFastBody();
			fast.emit(HlOp.GlobalGet, handle, global);
			fast.emit(HlOp.JumpNull, handle, initialize);
			fast.emit(HlOp.Jump, ready);
			fast.emit(HlOp.Label, initialize);
			fast.emit(HlOp.LoadType, keyRegister, internType(IrType.Abstract(SymbolTable.intern(key))));
			fast.emit(HlOp.Call1, handle, requireFunction(HlTypedMethodTables.SLOT_NATIVE), keyRegister);
			fast.emit(HlOp.GlobalSet, global, handle);
			fast.emit(HlOp.Label, ready);
			emitToDyn(fast, receiver, 0, body.valueType(body.argument(0)), registerTypes);
			fast.emit(HlOp.Call2, entry, requireFunction(HlTypedMethodTables.ENTRY_NATIVE), receiver, handle);
			fast.emit(HlOp.JumpNull, entry, fallback);
			fast.emit(HlOp.UnsafeCast, callable, entry);
			fast.emitPool(HlOp.CallClosure, resultRegister, callable,
				[receiver].concat([for (i in 1...argumentCount) i]));
			fast.emit(HlOp.Return, resultRegister);
			fast.emit(HlOp.Label, fallback);
			var fastLen = fast.length;
			var first = debugLocations.length == 0
				? debugLocation(IrPosition.generated("typed interface method table")) : debugLocations[0];
			debugLocations = [for (_ in 0...fastLen) first].concat(debugLocations);
			instructions.prepend(fast);
			if (scopedAssignments != null) {
				var at = 0;
				while (at < scopedAssignments.length) {
					if (scopedAssignments[at + 1] >= 0)
						scopedAssignments[at + 1] += fastLen;
					if (scopedAssignments[at + 2] >= 0)
						scopedAssignments[at + 2] += fastLen;
					at += 3;
				}
			}
		}
		dropUnreferencedLabels(instructions, debugLocations, scopedAssignments);
		// Release code shares registers between values that are not live at once; development code keeps one per value, which is
		// what a debugger shows a variable from.
		var allocated = developmentMetadata ? registerTypes : scratch.registerAllocation.run(instructions,
			registerTypes, argumentCount);
		if (!developmentMetadata) {
			var i32Type = internType(IrType.I32), i64Type = internType(IrType.I64);
			scratch.registerAllocation.foldIncrements(instructions, allocated, argumentCount, i32Type, i64Type,
				internInt(1));
			allocated = scratch.registerAllocation.cleanup(instructions, allocated, argumentCount, debugLocations,
				scopedAssignments, i32Type, i64Type);
		}
		var argTypes = argumentCount == 0
			? EMPTY_IR_TYPES : [for (i in 0...argumentCount) body.valueType(body.argument(i))],
			lowered = HlFunction.ofBody(internFunctionType(argTypes, result), requireFunction(name),
				allocated == scratch.registerTypes ? allocated.copy() : allocated, instructions.finish(),
				debugLocations.length == 0 ? null : debugLocations.copy(), null, scopedAssignments);
		scratch.release();
		return lowered;
	}

	static inline function isIntZero(body:IrBody, value:IrValueId):Bool {
		var def = body.definingRow(value);
		return def >= 0 && body.opcode(def) == IrOpcode.ConstInt && body.aux(def) == 0;
	}

	static inline function isBoolFalse(body:IrBody, value:IrValueId):Bool {
		var def = body.definingRow(value);
		return def >= 0 && body.opcode(def) == IrOpcode.ConstBool && body.aux(def) == 0;
	}

	static inline function isBoolTrue(body:IrBody, value:IrValueId):Bool {
		var def = body.definingRow(value);
		return def >= 0 && body.opcode(def) == IrOpcode.ConstBool && body.aux(def) == 1;
	}

	static inline function isIntRegisterType(type:IrType):Bool
		return switch type {
			case I32, I64: true;
			default: false;
		};

	/** The comparison `lowerRow` made of the row that ends its block and feeds its branch, and whether it compares floats. */
	var fusedPendingOp = -1;

	var fusedPendingA = 0;
	var fusedPendingB = 0;
	var fusedPendingFloat = false;

	/** `SafeCast` rows already fused into a preceding constant-name `__reflect_field` (`ODynGet`). */
	final fusedDynGetCasts:Array<Int> = [];

	/**
	 * Records, at `position`, an assignment of every binding from `binding` on (through `nextBinding`) that has none there yet.
	 * Assignments are recorded in position order, so those at `position` are the last ones.
	 */
	function assignBindings(binding:Int, nextBinding:Array<Int>, position:Int):Void {
		var body = requireBody();
		var debugAssignments = scratch.debugAssignments, assignmentBindings = scratch.assignmentBindings;
		while (binding >= 0) {
			var identity = body.bindingIdentity(binding), seen = false, index = assignmentBindings.length;
			while (index > 0 && debugAssignments[(index - 1) * 3 + 1] == position) {
				index--;
				if (body.bindingIdentity(assignmentBindings[index]) == identity) {
					seen = true;
					break;
				}
			}
			if (!seen) {
				debugAssignments.push(internString(body.bindingName(binding)));
				debugAssignments.push(position);
				debugAssignments.push(-1);
				assignmentBindings.push(binding);
			}
			binding = nextBinding[binding];
		}
	}

	/** A register for a value of type `type` that no IR value has, in the function being lowered (`allocateRegister`). */
	function allocateTemporary(type:IrType):Int
		return temporaryRegister(type, scratch.registerTypes);

	/** Lowers instruction row `row` of block `block`, which has opcode `opcode` and defines `output`. */
	function lowerRow(row:Int, opcode:IrOpcode, output:IrValueId, block:Int, fusedCondition:Int, registers:Array<Int>,
			registerTypes:Array<Int>, instructions:HlBodyBuilder, uses:Array<Int>,
			nonNull:compiler.ir.IrPassScratch.IrValueMarks, exactTypes:compiler.ir.analysis.IrExactTypeFacts,
			firstBinding:Array<Int>, arrayRecasts:Array<Int>, catchValues:Array<Int>):Void {
		var body = requireBody();
		var scalarOptionals = scratch.scalarLocals;
		switch opcode {
			case IrOpcode.Phi:
			case IrOpcode.ClassId:
				// The fork's `std.class_id`, which the JIT inlines as two loads and the C backend as a field read.
				instructions.emit(HlOp.Call1, defineRegister(output, registers, registerTypes),
					requireFunction(HlLoweringDecisions.CLASS_ID), requireRegister(body.operand(row, 0), registers));
			case IrOpcode.ConstVoid:
				defineRegister(output, registers, registerTypes);
			case IrOpcode.ConstInt:
				instructions.emit(HlOp.LoadInt, defineRegister(output, registers, registerTypes),
					internInt(body.aux(row)));
			// HashLink's constants are 32 bits, so a wider one is its high half shifted up plus its low half, sign-extended: the high
			// half carries one more when the low half's sign bit is set.
			case IrOpcode.ConstInt64:
				var high = body.auxInt(row, 0),
					low = body.auxInt(row, 1),
					destination = defineRegister(output, registers, registerTypes);
				if (high == (low < 0 ? -1 : 0)) {
					// `HlOp.LoadInt` sign-extends the 32-bit immediate directly into an `I64` register.
					instructions.emit(HlOp.LoadInt, destination, internInt(low));
				} else {
					var shift = temporaryRegister(I32, registerTypes),
						lowBits = temporaryRegister(I64, registerTypes);
					instructions.emit(HlOp.LoadInt, destination, internInt(low < 0 ? high + 1 : high));
					instructions.emit(HlOp.LoadInt, shift, internInt(32));
					instructions.emit(HlOp.ShiftLeft, destination, destination, shift);
					instructions.emit(HlOp.LoadInt, lowBits, internInt(low));
					instructions.emit(HlOp.Add, destination, destination, lowBits);
				}
			case IrOpcode.ConstFloat:
				instructions.emit(HlOp.LoadFloat, defineRegister(output, registers, registerTypes),
					internFloat(body.float(row)));
			case IrOpcode.ConstString:
				lowerStringLiteral(defineRegister(output, registers, registerTypes), body.string(row), registerTypes,
					instructions);
			case IrOpcode.StaticDataAddress:
				// RuntimeData is a Wasm-only intrinsic. The HashLink shadow module is
				// still assembled for a Wasm compilation, but never executes this path.
				instructions.emit(HlOp.LoadInt, defineRegister(output, registers, registerTypes), internInt(0));
			case IrOpcode.PointerOffset:
				// `ORefOffset` steps by the size of what its destination refers to, so a reference to a Bool, the one-byte type a
				// register can have, steps by bytes: one address instruction, where the VM's `bytes_offset` is a call.
				if (!folded(output)) {
					var address = temporaryRegisterType(internReference(IrType.Bool), registerTypes);
					instructions.emit(HlOp.RefOffset, address, requireRegister(body.operand(row, 0), registers),
						requireRegister(body.operand(row, 1), registers));
					instructions.emit(HlOp.UnsafeCast, defineRegister(output, registers, registerTypes), address);
				}
			case IrOpcode.MemoryLoad:
				var size = body.aux(row) >> 1,
					destination = defineRegister(output, registers, registerTypes),
					offset = memoryAddress(body.operand(row, 0), instructions, registers, registerTypes),
					base = memoryBase;
				if (size == 1)
					instructions.emit(HlOp.GetI8, destination, base, offset);
				else if (size == 2)
					instructions.emit(HlOp.GetI16, destination, base, offset);
				else
					instructions.emit(HlOp.GetMem, destination, base, offset);
				if (body.aux(row) & 1 == 1 && size < 4) {
					var shift = temporaryRegister(IrType.I32, registerTypes),
						shiftCount = internInt(size == 1 ? 24 : 16);
					instructions.emit(HlOp.LoadInt, shift, shiftCount);
					instructions.emit(HlOp.ShiftLeft, destination, destination, shift);
					instructions.emit(HlOp.ShiftRight, destination, destination, shift);
				}
			case IrOpcode.SpanGet:
				var span = temporaryRegister(IrType.RawPtr, registerTypes);
				instructions.emit(HlOp.UnsafeCast, span, requireRegister(body.operand(row, 0), registers));
				instructions.emit(HlOp.Call2, defineRegister(output, registers, registerTypes),
					requireFunction('__hl_${spanNative(body, row).symbol}'), span,
					requireRegister(body.operand(row, 1), registers));
			case IrOpcode.MemoryStore:
				var size = body.aux(row),
					offset = memoryAddress(body.operand(row, 0), instructions, registers, registerTypes),
					base = memoryBase,
					value = body.operand(row, 1);
				if (size == 1)
					instructions.emit(HlOp.SetI8, base, offset, requireRegister(value, registers));
				else if (size == 2)
					instructions.emit(HlOp.SetI16, base, offset, requireRegister(value, registers));
				else
					instructions.emit(HlOp.SetMem, base, offset, requireRegister(value, registers));
			case IrOpcode.ConstBool:
				instructions.emit(HlOp.LoadBool, defineRegister(output, registers, registerTypes),
					(body.aux(row) == 1 ? 1 : 0));
			case IrOpcode.ConstNull:
				if (HlLoweringDecisions.isEnumTag(body.valueType(output)))
					instructions.emit(HlOp.LoadInt, defineRegister(output, registers, registerTypes),
						internInt(HlLoweringDecisions.NULL_ENUM_TAG));
				else
					instructions.emit(HlOp.LoadNull, defineRegister(output, registers, registerTypes));
			case IrOpcode.TypeValue:
				typeValue(defineRegister(output, registers, registerTypes), body.typeOperand(row), instructions,
					registerTypes);
			case IrOpcode.ExactTypeTest:
				// A plain object of exactly the class: its type pointer equals the class's. Null reads as `void`, a virtual as its own
				// virtual type and a boxed value as its scalar type, so none of them matches an object class.
				var actual = temporaryRegister(IrType.TypeRef, registerTypes);
				instructions.emit(HlOp.GetType, actual, requireRegister(body.operand(row, 0), registers));
				var expected = requireRegister(body.operand(row, 1), registers);
				if ((output:Int) == fusedCondition)
					setFusedComparison(2, false, false, actual, expected, false);
				else
					lowerEqualityBool(actual, expected, output, instructions, registers, registerTypes);
			case IrOpcode.ToDyn:
				if (!scratch.unboxedArrays.has(output) || firstBinding[output] >= 0) {
					var source = body.operand(row, 0);
					emitToDyn(instructions, defineRegister(output, registers, registerTypes),
						requireRegister(source, registers), body.valueType(source), registerTypes);
				}
			case IrOpcode.IntToFloat, IrOpcode.Int64ToFloat, IrOpcode.FloatToFloat:
				instructions.emit(HlOp.ToSFloat, defineRegister(output, registers, registerTypes),
					requireRegister(body.operand(row, 0), registers));
			case IrOpcode.IntToInt64, IrOpcode.Int64ToInt, IrOpcode.FloatToInt:
				instructions.emit(HlOp.ToInt, defineRegister(output, registers, registerTypes),
					requireRegister(body.operand(row, 0), registers));
			case IrOpcode.SafeCast:
				if (fusedDynGetCasts.length > 0 && fusedDynGetCasts.indexOf(row) >= 0)
					return;
				var value = body.operand(row, 0), array = arrayRecasts[output];
				if (array >= 0 && firstBinding[value] < 0)
					instructions.emit(HlOp.UnsafeCast, defineRegister(output, registers, registerTypes),
						requireRegister(IrValueId.of(array), registers));
				else if (switch body.valueType(output) {
					// The typer proved the value of this type (`IrBuilder.provenCast`): a HashLink reference is itself as any type.
					case Obj(_), IrType.Bytes if (body.aux(row) == compiler.ir.IrBuilder.PROVEN_CAST): true;
					// A value object is copied out of its box by the checked cast, which a class test does not make unneeded.
					case Obj(nameSym):
						var name = nameSym.name();
						(exactTypes.exactType(block, value) == name
							|| exactTypes.isInstance(block, value, name)) && !isValueObject(output, name);
					// A cast to an interface was checked before it (`IrCheckedDynamicCasts`), and its value is the object. A
					// `Dynamic` becomes a structure unchecked, as in Haxe: its accesses read it by name when it is not the record.
					case Virtual(_), Structure(_): true;
					default: false;
				})
					// A dominating class test proved the value an instance of this class, so the cast cannot fail.
					instructions.emit(HlOp.UnsafeCast, defineRegister(output, registers, registerTypes),
					requireRegister(value, registers));
				else
					instructions.emit(HlOp.SafeCast, defineRegister(output, registers, registerTypes),
						requireRegister(value, registers));
			case IrOpcode.BeginTry:
				var catchBlock = body.auxInt(row, 0),
					handlerValue = catchBlock < catchValues.length ? catchValues[catchBlock] : -1;
				if (handlerValue < 0)
					throw new InternalError('Try block $block has no catch value in block $catchBlock');
				instructions.emit(HlOp.Trap, requireRegister(IrValueId.of(handlerValue), registers), catchBlock,
					(body.auxInt(row, 2) == 1 ? 1 : 0));
			case IrOpcode.EndTry:
				var catchBlock = body.auxInt(row, 0),
					handlerValue = catchBlock < catchValues.length ? catchValues[catchBlock] : -1;
				if (handlerValue < 0)
					throw new InternalError('Try block $block ends with unknown handler block $catchBlock');
				instructions.emit(HlOp.EndTrap, requireRegister(IrValueId.of(handlerValue), registers),
					(body.auxInt(row, 1) == 1 ? 1 : 0));
			case IrOpcode.Catch:
			case IrOpcode.GlobalGet:
				var global = requireGlobal(body.symbol(row).name);
				instructions.emit(HlOp.GlobalGet, defineRegister(output, registers, registerTypes), global);
			case IrOpcode.TypeDescriptor:
				var global = requireGlobal(compiler.ir.passes.objects.IrTypeDescriptors.global(body.symbol(row).name));
				instructions.emit(HlOp.GlobalGet, defineRegister(output, registers, registerTypes), global);
			case IrOpcode.GlobalSet:
				var global = requireGlobal(body.symbol(row).name);
				instructions.emit(HlOp.GlobalSet, global, requireRegister(body.operand(row, 0), registers));
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd, IrOpcode.BitXor,
				IrOpcode.BitOr, IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight:
				var destination = defineRegister(output, registers, registerTypes),
					leftId = body.operand(row, 0),
					rightId = body.operand(row, 1);
				if (opcode == IrOpcode.Sub && isIntZero(body, leftId) && isIntRegisterType(body.valueType(output))) {
					instructions.emit(HlOp.Neg, destination, requireRegister(rightId, registers));
				} else {
					var left = requireRegister(leftId, registers),
						right = requireRegister(rightId, registers);
					instructions.emit(switch opcode {
						case IrOpcode.Add: HlOp.Add;
						case IrOpcode.Sub: HlOp.Sub;
						case IrOpcode.Mul: HlOp.Mul;
						case IrOpcode.Div: HlOp.Div;
						case IrOpcode.Mod: HlOp.Mod;
						case IrOpcode.BitAnd: HlOp.BitAnd;
						case IrOpcode.BitXor: HlOp.BitXor;
						case IrOpcode.BitOr: HlOp.BitOr;
						case IrOpcode.ShiftLeft: HlOp.ShiftLeft;
						case IrOpcode.ShiftRight: HlOp.ShiftRight;
						default: HlOp.UnsignedShiftRight;
					}, destination, left, right);
				}
			case IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual:
				// a <= b unsigned is b >= a, the jump the VM has.
				var left = requireRegister(body.operand(row, 0), registers),
					right = requireRegister(body.operand(row, 1), registers),
					destination = defineRegister(output, registers, registerTypes),
					trueLabel = freshLabel(),
					endLabel = freshLabel();
				if (opcode == IrOpcode.UnsignedLess)
					instructions.emit(HlOp.JumpUnsignedLess, left, right, trueLabel);
				else
					instructions.emit(HlOp.JumpUnsignedGreaterOrEqual, right, left, trueLabel);
				instructions.emit(HlOp.LoadBool, destination, 0);
				instructions.emit(HlOp.Jump, endLabel);
				instructions.emit(HlOp.Label, trueLabel);
				instructions.emit(HlOp.LoadBool, destination, 1);
				instructions.emit(HlOp.Label, endLabel);
			case IrOpcode.UnsignedDiv, IrOpcode.UnsignedMod:
				var destination = defineRegister(output, registers, registerTypes),
					left = requireRegister(body.operand(row, 0), registers),
					right = requireRegister(body.operand(row, 1), registers);
				instructions.emit(opcode == IrOpcode.UnsignedDiv ? HlOp.UnsignedDiv : HlOp.UnsignedMod, destination,
					left, right);
			case IrOpcode.UnsignedToFloat:
				lowerUnsignedToFloat(output, body.operand(row, 0), registers, registerTypes, instructions);
			case IrOpcode.Less, IrOpcode.LessEqual, IrOpcode.Equal:
				var left = body.operand(row, 0),
					right = body.operand(row, 1),
					operation = opcode == IrOpcode.Less ? 0 : opcode == IrOpcode.LessEqual ? 1 : 2,
					leftNull = operation == 2 && scratch.nullValues[left],
					rightNull = operation == 2 && scratch.nullValues[right];
				if ((output:Int) == fusedCondition) {
					if (operation == 2 && body.valueType(left) == IrType.Bool
						&& (isBoolFalse(body, right) || isBoolTrue(body, right))) {
						fusedPendingFloat = false;
						fusedPendingOp = isBoolFalse(body, right) ? HlOp.JumpFalse : HlOp.JumpTrue;
						fusedPendingA = requireRegister(left, registers);
						fusedPendingB = 0;
					} else if (operation == 2 && body.valueType(right) == IrType.Bool
						&& (isBoolFalse(body, left) || isBoolTrue(body, left))) {
						fusedPendingFloat = false;
						fusedPendingOp = isBoolFalse(body, left) ? HlOp.JumpFalse : HlOp.JumpTrue;
						fusedPendingA = requireRegister(right, registers);
						fusedPendingB = 0;
					} else {
						setFusedComparison(operation, leftNull, rightNull, requireRegister(left, registers),
							requireRegister(right, registers),
							operation < 2 && (isFloat(body.valueType(left)) || isFloat(body.valueType(right))));
					}
				} else if (operation == 2 && body.valueType(left) == IrType.Bool && isBoolFalse(body, right))
					instructions.emit(HlOp.Not, defineRegister(output, registers, registerTypes),
						requireRegister(left, registers));
				else if (operation == 2 && body.valueType(right) == IrType.Bool && isBoolFalse(body, left))
					instructions.emit(HlOp.Not, defineRegister(output, registers, registerTypes),
						requireRegister(right, registers));
				else
					lowerComparison(output, left, right, operation, leftNull, rightNull, registers, registerTypes,
						instructions);
			case IrOpcode.Call:
				lowerCall(row, output, block, fusedCondition, registers, registerTypes, instructions, uses, nonNull,
					firstBinding);
			case IrOpcode.IteratorNew:
				var destination = defineRegister(output, registers, registerTypes),
					boxedArray = temporaryRegister(IrType.Dyn, registerTypes),
					source = body.operand(row, 0);
				emitToDyn(instructions, boxedArray, requireRegister(source, registers), body.valueType(source),
					registerTypes);
				instructions.emit(HlOp.Call1, destination, requireFunction("__iterator_new"), boxedArray);
			case IrOpcode.IteratorHasNext:
				instructions.emit(HlOp.Call1, defineRegister(output, registers, registerTypes),
					requireFunction("__iterator_has_next"), requireRegister(body.operand(row, 0), registers));
			case IrOpcode.IteratorNext:
				var destination = defineRegister(output, registers, registerTypes),
					nextNative = HlLoweringDecisions.iteratorNextNative(body.valueType(output));
				if ((switch (nextNative.result) {
					case IrType.Dyn: true;
					default: false;
				})) {
					var dynamicResult = temporaryRegister(IrType.Dyn, registerTypes);
					instructions.emit(HlOp.Call1, dynamicResult, requireFunction(nextNative.name),
						requireRegister(body.operand(row, 0), registers));
					instructions.emit(HlOp.SafeCast, destination, dynamicResult);
				} else
					instructions.emit(HlOp.Call1, destination, requireFunction(nextNative.name),
						requireRegister(body.operand(row, 0), registers));
			case IrOpcode.CNativeCall:
				lowerCNativeCall(row, output, registers, registerTypes, instructions);
			case IrOpcode.StaticClosure:
				var closureSym = body.symbol(row);
				requireFunctionValue(closureSym);
				instructions.emit(HlOp.StaticClosure, defineRegister(output, registers, registerTypes),
					requireFunctionBySymbol(closureSym));
			case IrOpcode.InstanceClosure:
				instructions.emit(HlOp.InstanceClosure, defineRegister(output, registers, registerTypes),
					requireFunctionBySymbol(body.symbol(row)), requireRegister(body.operand(row, 0), registers));
			case IrOpcode.CallClosure:
				var closure = body.operand(row, 0);
				if (!nonNull.has(row))
					instructions.emit(HlOp.NullCheck, requireRegister(closure, registers));
				if ((switch (body.valueType(closure)) {
					case IrType.Dyn: true;
					default: false;
				})) {
					var callable = temporaryRegister(IrType.Bool, registerTypes),
						error = temporaryRegister(IrType.Bytes, registerTypes),
						valid = freshLabel();
					instructions.emit(HlOp.Call1, callable, requireFunction("__reflect_is_function"),
						requireRegister(closure, registers));
					instructions.emit(HlOp.JumpTrue, callable, valid);
					lowerStringLiteral(error, HlLoweringDecisions.CALL_ERROR, registerTypes, instructions);
					instructions.emit(HlOp.Throw, error);
					instructions.emit(HlOp.Label, valid);
				}
				instructions.emitPool(HlOp.CallClosure, defineRegister(output, registers, registerTypes),
					requireRegister(closure, registers), operandRegisters(row, 1, registers));
			case IrOpcode.ExactCast:
				// The verifier requires a dominating exact-class test, so the cast cannot fail.
				instructions.emit(HlOp.UnsafeCast, defineRegister(output, registers, registerTypes),
					requireRegister(body.operand(row, 0), registers));
			case IrOpcode.Upcast:
				// HashLink accepts a subclass register wherever its base class is expected.
				instructions.emit(HlOp.Move, defineRegister(output, registers, registerTypes),
					requireRegister(body.operand(row, 0), registers));
			case IrOpcode.ToVirtual:
				// An interface value is its object, in a Dyn register (docs/design/INTERFACE_VALUES.md).
				var source = body.operand(row, 0);
				emitToDyn(instructions, defineRegister(output, registers, registerTypes),
					requireRegister(source, registers), body.valueType(source), registerTypes);
			case IrOpcode.MethodCall:
				var object = body.operand(row, 0),
					objectType = body.valueType(object),
					methodName = body.symbol(row).name,
					methodArguments = operandRegisters(row, 0, registers),
					valueMethod = valueMethodFunction(objectType, object, methodName);
				if (valueMethod == null)
					valueMethod = addedMethodFunction(objectType, methodName);
				if (valueMethod != null) {
					// A value class has no prototype to dispatch through and cannot be subclassed, so its methods are direct calls,
					// as are methods a live patch added.
					var destination = defineRegister(output, registers, registerTypes),
						functionIndex = requireFunction(valueMethod);
					switch methodArguments.length {
						case 1: instructions.emit(HlOp.Call1, destination, functionIndex, methodArguments[0]);
						case 2: instructions.emit(HlOp.Call2, destination, functionIndex, methodArguments[0],
							methodArguments[1]);
						default: instructions.emitPool(HlOp.CallN, destination, functionIndex, methodArguments);
					}
				} else
					instructions.emitPool(HlOp.CallMethod, defineRegister(output, registers, registerTypes),
						requireObjectMethod(objectType, object, methodName), methodArguments);
			case IrOpcode.ValueInit:
				var local = scalarOptionals.get(output);
				if (local != null) {
					for (field in local.declarations) {
						var target:Int = cast local.fields.get(field.name);
						switch IrTypeTools.valueType(field.type) {
							case Bool: instructions.emit(HlOp.LoadBool, target, 0);
							case I32, I64: instructions.emit(HlOp.LoadInt, target, internInt(0));
							case F32, F64: instructions.emit(HlOp.LoadFloat, target, internFloat(0.0));
							default: instructions.emit(HlOp.LoadNull, target);
						}
					}
				} else
					instructions.emit(HlOp.New, defineRegister(output, registers, registerTypes),
						requireObjectType(compiler.ir.IrTypeTools.valueObjectName(body.valueType(output)),
						body.valueSymbolId(output)), 0);
			case IrOpcode.NewObject:
				instructions.emit(HlOp.New, defineRegister(output, registers, registerTypes),
					requireObjectType(body.symbol(row).name, body.valueSymbolId(output)), 0);
			case IrOpcode.FieldGet:
				lowerFieldGet(row, output, registers, registerTypes, instructions);
			// One instruction: the VM tests for the shape's record and reads or writes the field in place, else calls the reader or
			// writer (`IrStructureAccess`), which the early run made for this field type.
			case IrOpcode.StructureGet:
				var object = body.operand(row, 0),
					shape = structureShape(object),
					field = IrStructureAccess.fieldName(body, row);
				instructions.emitStructure(HlOp.StructGet, defineRegister(output, registers, registerTypes),
					requireRegister(object, registers), requireFunction(IrStructureAccess.helper(body, row)),
					requireObjectType(shape),
					requireObjectFieldByType(SymbolTable.intern(shape), shape, IrSymbol.of(field)),
					internStringLiteral(field));
			case IrOpcode.StructureSet:
				var object = body.operand(row, 0),
					shape = structureShape(object),
					field = IrStructureAccess.fieldName(body, row);
				instructions.emitStructure(HlOp.StructSet, requireRegister(object, registers),
					requireRegister(body.operand(row, 1), registers),
					requireFunction(IrStructureAccess.helper(body, row)),
					requireObjectType(shape),
					requireObjectFieldByType(SymbolTable.intern(shape), shape, IrSymbol.of(field)),
					internStringLiteral(field));
			case IrOpcode.FieldSet:
				var object = body.operand(row, 0),
					fieldSym = body.symbol(row),
					fieldName = fieldSym.name,
					value = body.operand(row, 1),
					local = scalarOptionals.get(object);
				if (local != null) {
					var destination:Int = cast local.fields.get(fieldName);
					instructions.emit(HlOp.Move, destination, requireRegister(value, registers));
				} else {
					var objectType = body.valueType(object),
						receiver = requireRegister(object, registers),
						field = requireObjectField(objectType, object, fieldSym),
						source = requireRegister(value, registers),
						nativeLayout = objectFieldNativeLayout(objectType, object, fieldName),
						nativeStorageType = internNativeStorage(body.valueType(value), nativeLayout);
					if (nativeStorageType != null && narrowerThanRegister(body.valueType(value), nativeLayout)) {
						var storageSource = temporaryRegisterType(nativeStorageType, registerTypes);
						instructions.emit(HlOp.ToInt, storageSource, source);
						source = storageSource;
					}
					instructions.emit(HlOp.FieldSet, receiver, field, source);
				}
			case IrOpcode.ArrayGet:
				var array = body.operand(row, 0),
					index = body.operand(row, 1),
					destination = defineRegister(output, registers, registerTypes),
					narrow = narrowArrayStorage(body.valueType(array));
				if (narrow == null)
					instructions.emit(HlOp.ArrayGet, destination, requireRegister(array, registers),
						requireRegister(index, registers));
				else {
					// HashLink reads an element at the register's width: read it narrow, then extend it as its type says.
					var stored = temporaryRegisterType(narrow, registerTypes),
						element = arrayStorageElement(body.valueType(array));
					instructions.emit(HlOp.ArrayGet, stored, requireRegister(array, registers),
						requireRegister(index, registers));
					instructions.emit(HlOp.ToInt, destination, stored);
					if (compiler.ir.IrTypeTools.storageSigned(element)) {
						var shift = temporaryRegister(IrType.I32, registerTypes);
						instructions.emit(HlOp.LoadInt, shift,
							internInt(32 - compiler.ir.IrTypeTools.storageBytes(element) * 8));
						instructions.emit(HlOp.ShiftLeft, destination, destination, shift);
						instructions.emit(HlOp.ShiftRight, destination, destination, shift);
					}
				}
				if (rawArrayShift(body.valueType(array)) != null)
					arrayBounds.prove(array, index);
			case IrOpcode.ArraySet:
				var array = body.operand(row, 0), index = body.operand(row, 1), value = body.operand(row, 2);
				var narrow = narrowArrayStorage(body.valueType(array));
				if (narrow != null) {
					// A value is in its element's range already; the write keeps its low bytes.
					var stored = temporaryRegisterType(narrow, registerTypes);
					instructions.emit(HlOp.ToInt, stored, requireRegister(value, registers));
					instructions.emit(HlOp.ArraySet, requireRegister(array, registers),
						requireRegister(index, registers), stored);
				} else if (rawArrayShift(body.valueType(array)) != null)
					lowerRawArrayWrite(array, index, requireRegister(value, registers),
						IrBoundsCheckElimination.unchecked(body.aux(row)), instructions, registers, registerTypes);
				else
					instructions.emit(HlOp.ArraySet, requireRegister(array, registers),
						requireRegister(index, registers), requireRegister(value, registers));
			case IrOpcode.ArraySize:
				instructions.emit(HlOp.ArraySize, defineRegister(output, registers, registerTypes),
					requireRegister(body.operand(row, 0), registers));
			case IrOpcode.MakeEnum:
				var constructor = body.auxInt(row, 1), outputType = body.valueType(output);
				if (HlLoweringDecisions.isEnumTag(outputType))
					instructions.emit(HlOp.LoadInt, defineRegister(output, registers, registerTypes),
						internInt(constructor + HlLoweringDecisions.ENUM_TAG_BIAS));
				else {
					var typeName = body.symbol(row).name,
						destination = defineRegister(output, registers, registerTypes),
						enumConstructor = requireEnumConstructor(typeName, outputType, constructor,
							body.valueSymbolId(output)),
						args = operandRegisters(row, 0, registers);
					if (HlLoweringDecisions.isEnumConstant(body, row))
						lowerEnumConstant(destination, typeName, enumConstructor, instructions);
					else
						instructions.emitPool(HlOp.MakeEnum, destination, enumConstructor, args);
				}
			case IrOpcode.EnumIndex:
				var value = body.operand(row, 0);
				if (HlLoweringDecisions.isEnumTag(body.valueType(value))) {
					var bias = temporaryRegister(IrType.I32, registerTypes);
					instructions.emit(HlOp.LoadInt, bias, internInt(HlLoweringDecisions.ENUM_TAG_BIAS));
					instructions.emit(HlOp.Sub, defineRegister(output, registers, registerTypes),
						requireRegister(value, registers), bias);
				} else
					instructions.emit(HlOp.EnumIndex, defineRegister(output, registers, registerTypes),
						requireRegister(value, registers));
			case IrOpcode.EnumField:
				instructions.emit(HlOp.EnumField, defineRegister(output, registers, registerTypes),
					requireRegister(body.operand(row, 0), registers), body.auxInt(row, 0), body.auxInt(row, 1));
			default:
				throw new InternalError('IR body row $row is not an instruction');
		}
	}

	/** The registers of operands `from` on of `row`, in order (returned in `operandRegisterScratch`). */
	function operandRegisters(row:Int, from:Int, registers:Array<Int>):Array<Int> {
		var body = requireBody(), count = body.operandCount(row);
		operandRegisterScratch.truncate(0);
		for (index in from...count)
			operandRegisterScratch.push(requireRegister(body.operand(row, index), registers));
		return operandRegisterScratch;
	}

	function lowerCall(row:Int, output:IrValueId, block:Int, fusedCondition:Int, registers:Array<Int>,
			registerTypes:Array<Int>, instructions:HlBodyBuilder, uses:Array<Int>,
			nonNull:compiler.ir.IrPassScratch.IrValueMarks, firstBinding:Array<Int>):Void {
		var body = requireBody();
		var functionSym = body.symbol(row),
			functionName = functionSym.name,
			kind = HlLoweringDecisions.classifyCall(functionName, functionSym.intrinsic());
		if ((output:Int) == fusedCondition) {
			switch kind {
				case ReferenceIdentity:
					// A reference-identity test ending its block: compare the two pointers and jump, with no Bool.
					var pointers = identityPointers(row, instructions, registers, registerTypes);
					setFusedComparison(2, false, false, pointers[0], pointers[1], false);
				case StringEqual:
				// Emitted directly at the `Branch` terminator (`lowerStringEqualBranch`) with no intermediate Bool.
				default:
					throw new InternalError('Call of $functionName fused into a branch');
			}
			return;
		}
		switch kind {
			case ReceiverCheck:
				// A previous successful dereference or check may already have proved this SSA receiver non-null.
				if (!nonNull.has(row))
					instructions.emit(HlOp.NullCheck, requireRegister(body.operand(row, 0), registers));
			case StringLength:
				// The string's `length` read in place, as HashLink reads the field: a null string fails the check, which names
				// the field, unless a dereference before it already proved the string.
				var header = temporaryRegisterType(internRuntimeHeader(StringHeader), registerTypes);
				instructions.emit(HlOp.UnsafeCast, header, requireRegister(body.operand(row, 0), registers));
				if (!nonNull.has(row))
					instructions.emit(HlOp.NullCheck, header);
				var result = defineRegister(output, registers, registerTypes), counted = freshLabel();
				instructions.emit(HlOp.FieldGet, result, header,
					compiler.backend.hl.incremental.HlSymbolTable.STRING_LENGTH_FIELD);
				// -1 in a String made without its UTF-16 count (`HlSymbolTable.internStringObject`): the runtime counts it.
				instructions.emit(HlOp.JumpSignedGreaterOrEqual, result,
					constantRegister(0, instructions, registerTypes),
					counted);
				instructions.emit(HlOp.Call1, result, requireFunction(functionName),
					requireRegister(body.operand(row, 0),
					registers));
				instructions.emit(HlOp.Label, counted);
			case StringEqual:
				lowerStringEqual(row, output, functionName, registers, registerTypes, instructions, nonNull);
			case StringHash:
				// The hash the string keeps (`HlSymbolTable.internStringObject`), read in place; when it has none yet, or for null,
				// the runtime's, which computes and keeps it.
				var value = requireRegister(body.operand(row, 0), registers),
					result = defineRegister(output, registers, registerTypes),
					header = temporaryRegisterType(internRuntimeHeader(StringHeader), registerTypes),
					slow = freshLabel(),
					done = freshLabel();
				instructions.emit(HlOp.JumpNull, value, slow);
				instructions.emit(HlOp.UnsafeCast, header, value);
				instructions.emit(HlOp.FieldGet, result, header,
					compiler.backend.hl.incremental.HlSymbolTable.STRING_HASH_FIELD);
				instructions.emit(HlOp.JumpNotEqual, result, constantRegister(0, instructions, registerTypes), done);
				instructions.emit(HlOp.Label, slow);
				instructions.emit(HlOp.Call1, result, requireFunction(functionName), value);
				instructions.emit(HlOp.Label, done);
			case StringCharCodeAt:
				var str = requireRegister(body.operand(row, 0), registers),
					index = requireRegister(body.operand(row, 1), registers),
					result = defineRegister(output, registers, registerTypes),
					header = temporaryRegisterType(internRuntimeHeader(StringHeader), registerTypes),
					length = temporaryRegister(IrType.I32, registerTypes),
					byteLength = temporaryRegister(IrType.I32, registerTypes),
					bytes = temporaryRegister(IrType.RawPtr, registerTypes),
					slow = freshLabel(),
					done = freshLabel();
				instructions.emit(HlOp.LoadInt, result, internInt(-1));
				if (!nonNull.has(row))
					instructions.emit(HlOp.JumpNull, str, done);
				instructions.emit(HlOp.UnsafeCast, header, str);
				instructions.emit(HlOp.FieldGet, length, header,
					compiler.backend.hl.incremental.HlSymbolTable.STRING_LENGTH_FIELD);
				instructions.emit(HlOp.JumpUnsignedGreaterOrEqual, index, length, done);
				instructions.emit(HlOp.FieldGet, byteLength, header,
					compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
				instructions.emit(HlOp.JumpNotEqual, length, byteLength, slow);
				instructions.emit(HlOp.FieldGet, bytes, header,
					compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTES_FIELD);
				instructions.emit(HlOp.GetI8, result, bytes, index);
				instructions.emit(HlOp.Jump, done);
				instructions.emit(HlOp.Label, slow);
				instructions.emit(HlOp.Call2, result, requireFunction(functionName), str, index);
				instructions.emit(HlOp.Label, done);
			case ReferenceIdentity:
				var pointers = identityPointers(row, instructions, registers, registerTypes);
				lowerEqualityBool(pointers[0], pointers[1], output, instructions, registers, registerTypes);
			case ObjectClassId:
				// An object's class id is two loads the JIT inlines (`std.class_id`); an interface value's is its object's, which the
				// runtime's `__object_class_id` unwraps; any other value (null reads as `void`) has none.
				var value = requireRegister(body.operand(row, 0), registers),
					result = defineRegister(output, registers, registerTypes),
					type = temporaryRegister(IrType.TypeRef, registerTypes),
					kind = temporaryRegister(IrType.I32, registerTypes),
					notObject = freshLabel(),
					done = freshLabel();
				instructions.emit(HlOp.LoadInt, result, internInt(-1));
				instructions.emit(HlOp.GetType, type, value);
				instructions.emit(HlOp.GetTID, kind, type);
				instructions.emit(HlOp.JumpNotEqual, kind,
					constantRegister(compiler.backend.hl.HlType.Obj, instructions, registerTypes), notObject);
				instructions.emit(HlOp.Call1, result, requireFunction(HlLoweringDecisions.CLASS_ID), value);
				instructions.emit(HlOp.Jump, done);
				instructions.emit(HlOp.Label, notObject);
				instructions.emit(HlOp.JumpNotEqual, kind,
					constantRegister(compiler.backend.hl.HlType.Virtual, instructions, registerTypes), done);
				instructions.emit(HlOp.Call1, result, requireFunction(functionName), value);
				instructions.emit(HlOp.Label, done);
			case WordBits:
				if (body.operandCount(row) != 1
					|| !compiler.ir.passes.scalars.IrScalarWordBits.valid(functionSym.intrinsic(),
					body.valueType(body.operand(row, 0)), body.valueType(output)))
					throw new InternalError("Invalid scalar word transport signature");
				var scalar = functionSym.intrinsic() == compiler.ir.IrIntrinsic.ScalarWordPack
					? body.valueType(body.operand(row, 0)) : body.valueType(output);
				if (compiler.ir.IrVerifier.sameType(scalar, IrType.Abstract(compiler.ir.IrTypeTools.NATIVE_CALLBACK)))
					throw new InternalError("HashLink callbacks belong in the reference lane");
				instructions.emit(HlOp.UnsafeCast, defineRegister(output, registers, registerTypes),
					requireRegister(body.operand(row, 0), registers));
			case LaneReference:
				instructions.emit(HlOp.UnsafeCast, defineRegister(output, registers, registerTypes),
					requireRegister(body.operand(row, 0), registers));
			case ResultArea:
				instructions.emit(HlOp.StackArea, defineRegister(output, registers, registerTypes),
					HlLoweringDecisions.resultAreaSize(body, row));
			case AreaStore:
				instructions.emit(HlOp.SetMem, requireRegister(body.operand(row, 0), registers),
					requireRegister(body.operand(row, 1), registers), requireRegister(body.operand(row, 2), registers));
			case AreaLoad:
				instructions.emit(HlOp.GetMem, defineRegister(output, registers, registerTypes),
					requireRegister(body.operand(row, 0), registers), requireRegister(body.operand(row, 1), registers));
			case ArrayPush, BytesGet, BytesSet:
				lowerRuntimeFastPath(row, output, functionName, kind, instructions, registers, registerTypes);
			case ValueArrayRead:
				var inlineSlot = HlLoweringDecisions.inlineValueArraySlot(body, row),
					used = uses[output] != 0 || firstBinding[output] >= 0;
				if (inlineSlot != null)
					lowerValueArrayRead(row, output, inlineSlot, functionSym, used, block, instructions, registers,
						registerTypes);
				else if (used || !arrayBounds.isElement(body.operand(row, 0), body.operand(row, 1), true))
					lowerPlainCall(row, output, functionSym, instructions, registers, registerTypes);
			case ValueArrayWrite:
				var inlineStore = HlLoweringDecisions.inlineValueArrayStore(body, row);
				if (inlineStore != null)
					lowerValueArrayWrite(row, output, inlineStore, functionSym, block, instructions, registers,
						registerTypes);
				else
					lowerPlainCall(row, output, functionSym, instructions, registers, registerTypes);
			case ValueArrayValidate | ValueArrayCheckIndex | ValueArrayMark
				if (!HlLoweringDecisions.readsInline(body.valueType(body.operand(row, 0)))):
				lowerPlainCall(row, output, functionSym, instructions, registers, registerTypes);
			case ValueArrayValidate | ValueArrayCheckIndex:
				requireElement(row, kind == ValueArrayValidate, requireFunctionBySymbol(functionSym),
					defineRegister(output, registers, registerTypes), block, instructions, registers, registerTypes);
			case ValueArrayMark:
				lowerValueArrayMark(row, output, functionSym, block, instructions, registers, registerTypes);
			case Plain:
				switch inlineRuntimeNatives.get(functionSym.id) {
					case "__string_utf8_length":
						// Matches `native/runtime/bytes.c`: 0 for null, else `byte_length`.
						var str = requireRegister(body.operand(row, 0), registers),
							result = defineRegister(output, registers, registerTypes),
							header = temporaryRegisterType(internRuntimeHeader(StringHeader), registerTypes);
						if (nonNull.has(row)) {
							instructions.emit(HlOp.UnsafeCast, header, str);
							instructions.emit(HlOp.FieldGet, result, header,
								compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
						} else {
							var done = freshLabel();
							instructions.emit(HlOp.LoadInt, result, internInt(0));
							instructions.emit(HlOp.JumpNull, str, done);
							instructions.emit(HlOp.UnsafeCast, header, str);
							instructions.emit(HlOp.FieldGet, result, header,
								compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
							instructions.emit(HlOp.Label, done);
						}
					case "__string_byte_at":
						// Matches `native/runtime/strings.c`: 0 for null or out of range, else the UTF-8 byte.
						var str = requireRegister(body.operand(row, 0), registers),
							index = requireRegister(body.operand(row, 1), registers),
							result = defineRegister(output, registers, registerTypes),
							header = temporaryRegisterType(internRuntimeHeader(StringHeader), registerTypes),
							byteLength = temporaryRegister(IrType.I32, registerTypes),
							bytes = temporaryRegister(IrType.RawPtr, registerTypes),
							done = freshLabel();
						instructions.emit(HlOp.LoadInt, result, internInt(0));
						if (!nonNull.has(row))
							instructions.emit(HlOp.JumpNull, str, done);
						instructions.emit(HlOp.UnsafeCast, header, str);
						instructions.emit(HlOp.FieldGet, byteLength, header,
							compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
						instructions.emit(HlOp.JumpUnsignedGreaterOrEqual, index, byteLength, done);
						instructions.emit(HlOp.FieldGet, bytes, header,
							compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTES_FIELD);
						instructions.emit(HlOp.GetI8, result, bytes, index);
						instructions.emit(HlOp.Label, done);
					case "__bytes_held":
						// Matches `native/runtime/bytes.c`: the data while the bytes are at least `end` long, else null.
						var bytes = requireRegister(body.operand(row, 0), registers),
							end = requireRegister(body.operand(row, 1), registers),
							result = defineRegister(output, registers, registerTypes),
							header = temporaryRegisterType(internRuntimeHeader(BytesHeader), registerTypes),
							length = temporaryRegister(IrType.I32, registerTypes),
							done = freshLabel();
						instructions.emit(HlOp.LoadNull, result);
						if (!nonNull.has(row))
							instructions.emit(HlOp.JumpNull, bytes, done);
						instructions.emit(HlOp.UnsafeCast, header, bytes);
						instructions.emit(HlOp.FieldGet, length, header, 1);
						instructions.emit(HlOp.JumpSignedLess, length, end, done);
						instructions.emit(HlOp.FieldGet, result, header, 0);
						instructions.emit(HlOp.Label, done);
					case "__array_get_any":
						// Fast path: when `array->at == &hlt_dyn` (a native `Array<Dynamic>`), read directly via OGetArray.
						var array = requireRegister(body.operand(row, 0), registers),
							index = requireRegister(body.operand(row, 1), registers),
							result = defineRegister(output, registers, registerTypes),
							header = temporaryRegisterType(internRuntimeHeader(ArrayHeader), registerTypes),
							rawAt = temporaryRegister(IrType.RawPtr, registerTypes),
							actualType = temporaryRegister(IrType.TypeRef, registerTypes),
							dynType = temporaryRegister(IrType.TypeRef, registerTypes),
							slow = freshLabel(),
							done = freshLabel();
						if (!nonNull.has(row))
							instructions.emit(HlOp.JumpNull, array, slow);
						instructions.emit(HlOp.UnsafeCast, header, array);
						instructions.emit(HlOp.FieldGet, rawAt, header, 0);
						instructions.emit(HlOp.UnsafeCast, actualType, rawAt);
						typeValue(dynType, IrType.Dyn, instructions, registerTypes);
						instructions.emit(HlOp.JumpNotEqual, actualType, dynType, slow);
						instructions.emit(HlOp.ArrayGet, result, array, index);
						instructions.emit(HlOp.Jump, done);
						instructions.emit(HlOp.Label, slow);
						instructions.emit(HlOp.Call2, result, requireFunction(functionName), array, index);
						instructions.emit(HlOp.Label, done);
					case "__reflect_field":
						// Constant-name field read through HashLink's pre-hashed `ODynGet` when the runtime native is
						// called directly, for a name no class stores in slots (`slotFieldNames`), which the native joins. The VM
						// hashes an `ODynGet` name's UTF-8 bytes, and the runtime a field name's UTF-16 units: they agree on ASCII only.
						var nameDef = body.definingRow(body.operand(row, 1));
						if (nameDef >= 0 && body.opcode(nameDef) == IrOpcode.ConstString
							&& isAscii(body.string(nameDef))
							&& !slotFieldNames.exists(body.string(nameDef))) {
							var fieldName = body.string(nameDef),
								object = requireRegister(body.operand(row, 0), registers),
								fusedCastRow = findFusedDynGetCast(body, block, row, output, uses, firstBinding),
								fusedScalar:Null<IrType> = fusedCastRow >= 0
									? body.valueType(body.output(fusedCastRow)) : null,
								result = fusedCastRow >= 0
									? defineRegister(body.output(fusedCastRow), registers, registerTypes)
									: defineRegister(output, registers, registerTypes),
								type = temporaryRegister(IrType.TypeRef, registerTypes),
								kind = temporaryRegister(IrType.I32, registerTypes),
								fast = freshLabel(),
								done = freshLabel();
							if (fusedCastRow >= 0) {
								fusedDynGetCasts.push(fusedCastRow);
								switch fusedScalar {
									case I32: instructions.emit(HlOp.LoadInt, result, internInt(0));
									case F64: instructions.emit(HlOp.LoadFloat, result, internFloat(0.0));
									case Bool: instructions.emit(HlOp.LoadBool, result, 0);
									default:
								}
							} else
								instructions.emit(HlOp.LoadNull, result);
							if (!nonNull.has(row))
								instructions.emit(HlOp.JumpNull, object, done);
							instructions.emit(HlOp.GetType, type, object);
							instructions.emit(HlOp.GetTID, kind, type);
							instructions.emit(HlOp.JumpEqual, kind,
								constantRegister(compiler.backend.hl.HlType.Obj, instructions, registerTypes), fast);
							instructions.emit(HlOp.JumpEqual, kind,
								constantRegister(compiler.backend.hl.HlType.DynObj, instructions, registerTypes), fast);
							instructions.emit(HlOp.JumpEqual, kind,
								constantRegister(compiler.backend.hl.HlType.Virtual, instructions, registerTypes),
								fast);
							instructions.emit(HlOp.JumpNotEqual, kind,
								constantRegister(compiler.backend.hl.HlType.Struct, instructions, registerTypes), done);
							instructions.emit(HlOp.Label, fast);
							instructions.emit(HlOp.DynGet, result, object, internString(fieldName));
							instructions.emit(HlOp.Label, done);
						} else {
							lowerPlainCall(row, output, functionSym, instructions, registers, registerTypes);
						}
					default:
						lowerPlainCall(row, output, functionSym, instructions, registers, registerTypes);
				}
		}
	}

	static function isAscii(text:String):Bool {
		var bytes = text.utf8Bytes();
		for (index in 0...bytes.length)
			if (bytes.get(index) >= 0x80)
				return false;
		return true;
	}

	/** Whether `type` is a scalar whose `SafeCast` from `Dyn` matches typed `ODynGet` (`hl_dyn_geti`/`hl_dyn_getd`). */
	static function isFusedDynGetScalar(type:IrType):Bool
		return switch type {
			case I32, F64, Bool: true;
			default: false;
		};

	/** Whether `opcode` is pure and non-throwing, so a following scalar `SafeCast` may fuse across it into `ODynGet`. */
	static function isPureForDynGetFusion(opcode:IrOpcode):Bool
		return switch opcode {
			case IrOpcode.ConstInt, IrOpcode.ConstFloat, IrOpcode.ConstBool, IrOpcode.ConstString, IrOpcode.ConstNull,
				IrOpcode.ConstVoid, IrOpcode.TypeValue, IrOpcode.TypeDescriptor, IrOpcode.Add, IrOpcode.Sub,
				IrOpcode.Mul, IrOpcode.BitAnd, IrOpcode.BitOr, IrOpcode.BitXor, IrOpcode.ShiftLeft,
				IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less, IrOpcode.LessEqual, IrOpcode.Equal,
				IrOpcode.IntToFloat, IrOpcode.Int64ToFloat, IrOpcode.FloatToFloat, IrOpcode.IntToInt64,
				IrOpcode.Int64ToInt, IrOpcode.FloatToInt, IrOpcode.Upcast: true;
			default: false;
		};

	/**
	 * When `output` of a constant-name `__reflect_field` row has a single use (`uses[output] == 1`) and no debug binding,
	 * finds its consuming scalar `SafeCast` (`I32`/`F64`/`Bool`) either later in the same block (across pure rows) or as
	 * the first row of a uniquely-entered `Jump` target block, so `ODynGet` writes directly into the typed register.
	 */
	function findFusedDynGetCast(body:IrBody, blockId:Int, row:Int, output:IrValueId, uses:Array<Int>,
			firstBinding:Array<Int>):Int {
		if (!output.exists() || uses[output] != 1 || firstBinding[output] >= 0)
			return -1;
		var scan = body.nextRow(row);
		while (scan >= 0) {
			var op = body.opcode(scan);
			if (op == IrOpcode.SafeCast && body.operand(scan, 0) == output)
				return isFusedDynGetScalar(body.valueType(body.output(scan))) ? scan : -1;
			if (op == IrOpcode.Jump) {
				var targetId = body.aux(scan), graph = scratch.graph;
				if (targetId != blockId && targetId != body.blockId(0) && graph.contains(targetId)
					&& graph.predecessorCount(targetId) == 1) {
					var first = body.firstRow(graph.indexOf(targetId));
					if (first >= 0 && body.opcode(first) == IrOpcode.SafeCast && body.operand(first, 0) == output
						&& isFusedDynGetScalar(body.valueType(body.output(first))))
						return first;
				}
				return -1;
			}
			if (!isPureForDynGetFusion(op))
				return -1;
			scan = body.nextRow(scan);
		}
		return -1;
	}

	/** Whether a call of kind `kind` compares two pointers, so that ending its block it can become the branch itself. */
	static function isPointerTest(kind:HlCallKind):Bool
		return switch kind {
			case ReferenceIdentity: true;
			default: false;
		};

	/** Bool `output`: whether registers `left` and `right` are equal. */
	function lowerEqualityBool(left:Int, right:Int, output:IrValueId, instructions:HlBodyBuilder,
			registers:Array<Int>, registerTypes:Array<Int>):Void {
		var result = defineRegister(output, registers, registerTypes), yes = freshLabel(), done = freshLabel();
		instructions.emit(HlOp.JumpEqual, left, right, yes);
		instructions.emit(HlOp.LoadBool, result, 0);
		instructions.emit(HlOp.Jump, done);
		instructions.emit(HlOp.Label, yes);
		instructions.emit(HlOp.LoadBool, result, 1);
		instructions.emit(HlOp.Label, done);
	}

	/** A call of function `functionSym` with `row`'s operands. */
	function lowerPlainCall(row:Int, output:IrValueId, functionSym:IrSymbol, instructions:HlBodyBuilder,
			registers:Array<Int>, registerTypes:Array<Int>):Void {
		var body = requireBody();
		var destination = defineRegister(output, registers, registerTypes);
		var functionIndex = requireFunctionBySymbol(functionSym);
		var args = operandRegisters(row, 0, registers);
		if (receiverQueries.exists(functionSym.id))
			for (index in 0...args.length)
				switch body.valueType(body.operand(row, index)) {
					case Function(_, _):
						var dynamicClosure = temporaryRegister(IrType.Dyn, registerTypes);
						instructions.emit(HlOp.UnsafeCast, dynamicClosure, args[index]);
						args[index] = dynamicClosure;
					default:
				}
		switch args.length {
			case 0: instructions.emit(HlOp.Call0, destination, functionIndex);
			case 1: instructions.emit(HlOp.Call1, destination, functionIndex, args[0]);
			case 2: instructions.emit(HlOp.Call2, destination, functionIndex, args[0], args[1]);
			default: instructions.emitPool(HlOp.CallN, destination, functionIndex, args);
		}
	}

	function lowerCNativeCall(row:Int, output:IrValueId, registers:Array<Int>, registerTypes:Array<Int>,
			instructions:HlBodyBuilder):Void {
		var body = requireBody();
		var functionSym = body.symbol(row),
			functionName = functionSym.name,
			argumentCount = body.operandCount(row);
		var native = cNatives.get(functionSym.id);
		if (native == null)
			throw new InternalError('Unknown ordinary C function "$functionName"');
		var direct = HlLoweringDecisions.directCNative(native);
		if (direct != null) {
			lowerDirectCNativeCall(row, output, native, direct, registers, registerTypes, instructions);
			return;
		}
		var invocation = HlLoweringDecisions.cNativeInvocation(native, argumentCount);
		var callArguments = [for (_ in 0...3) temporaryRegister(IrType.RawPtr, registerTypes)];
		for (index in 0...3)
			instructions.emit(HlOp.LoadString, callArguments[index], internString(invocation.strings[index]));
		var resultNullable = invocation.nullable;
		if (resultNullable != null) {
			var ownership = temporaryRegister(IrType.RawPtr, registerTypes),
				release = temporaryRegister(IrType.RawPtr, registerTypes),
				nullable = temporaryRegister(IrType.Bool, registerTypes);
			instructions.emit(HlOp.LoadString, ownership, internString(invocation.strings[3]));
			instructions.emit(HlOp.LoadString, release, internString(invocation.strings[4]));
			instructions.emit(HlOp.LoadBool, nullable, (resultNullable ? 1 : 0));
			callArguments.push(ownership);
			callArguments.push(release);
			if (invocation.strings.length > 5) {
				var length = temporaryRegister(IrType.RawPtr, registerTypes);
				instructions.emit(HlOp.LoadString, length, internString(invocation.strings[5]));
				callArguments.push(length);
			}
			callArguments.push(nullable);
		}
		for (index in 0...argumentCount) {
			var argument = body.operand(row, index), boxed = temporaryRegister(IrType.Dyn, registerTypes);
			if (scratch.nullValues[argument])
				instructions.emit(HlOp.LoadNull, boxed);
			else
				emitToDyn(instructions, boxed, requireRegister(argument, registers), body.valueType(argument),
					registerTypes);
			callArguments.push(boxed);
		}
		var dynamicResult = temporaryRegister(invocation.result, registerTypes);
		instructions.emitPool(HlOp.CallN, dynamicResult, requireFunction(invocation.invoker), callArguments);
		if (invocation.isVoid)
			defineRegister(output, registers, registerTypes);
		else if (!invocation.castsResult)
			instructions.emit(HlOp.Move, defineRegister(output, registers, registerTypes), dynamicResult);
		else
			instructions.emit(HlOp.SafeCast, defineRegister(output, registers, registerTypes), dynamicResult);
	}

	/**
	 * A direct call of ordinary C function `native` (`HlLoweringDecisions.directCNative`), in the GC's blocking mode as the
	 * dispatch made it, since C code may block on another thread that needs a collection; a `@nonBlocking` one (`IrCNative.blocking`) returns
	 * promptly, and is called outside it. A narrow integer is converted to its C type both ways, as the dispatch's libffi did,
	 * and a `bool32` result is true when it is not zero. A managed Bytes argument
	 * is its data pointer, read from the object (`HlLoweringDecisions.BYTES_DATA_OFFSET`), or null for a null one; the object
	 * stays in its own register across the call, which keeps the data alive.
	 */
	function lowerDirectCNativeCall(row:Int, output:IrValueId, native:IrCNative, direct:DirectCNative,
			registers:Array<Int>,
			registerTypes:Array<Int>, instructions:HlBodyBuilder):Void {
		var body = requireBody(), arguments:Array<Int> = [];
		for (index in 0...direct.arguments.length) {
			var code = direct.arguments[index], value = body.operand(row, index), type = native.arguments[index];
			if (scratch.nullValues[value]) {
				var empty = temporaryRegister(IrType.RawPtr, registerTypes);
				instructions.emit(HlOp.LoadNull, empty);
				arguments.push(empty);
				continue;
			}
			var source = requireRegister(value, registers);
			arguments.push(switch [code, type] {
				case [_, IrType.Bool]:
					var converted = temporaryRegister(IrType.I32, registerTypes), done = freshLabel();
					instructions.emit(HlOp.LoadInt, converted, internInt(0));
					instructions.emit(HlOp.JumpFalse, source, done);
					instructions.emit(HlOp.LoadInt, converted, internInt(1));
					instructions.emit(HlOp.Label, done);
					converted;
				case [CValueCode.F32, IrType.F64]:
					var converted = temporaryRegister(IrType.F32, registerTypes);
					instructions.emit(HlOp.ToSFloat, converted, source);
					converted;
				case [CValueCode.I8 | CValueCode.U8 | CValueCode.I16 | CValueCode.U16, _]:
					var converted = temporaryRegister(IrType.I32, registerTypes);
					narrowInteger(converted, source, code, registerTypes, instructions);
					converted;
				case [_, type] if (HlLoweringDecisions.isManagedBytes(type)):
					var object = temporaryRegister(IrType.Bytes, registerTypes),
						data = temporaryRegister(IrType.RawPtr, registerTypes),
						done = freshLabel();
					instructions.emit(HlOp.LoadNull, data);
					instructions.emit(HlOp.JumpNull, source, done);
					instructions.emit(HlOp.UnsafeCast, object, source);
					instructions.emit(HlOp.GetMem, data, object,
						constantRegister(HlLoweringDecisions.BYTES_DATA_OFFSET, instructions, registerTypes));
					instructions.emit(HlOp.Label, done);
					data;
				case _: source;
			});
		}
		function setBlocking(enabled:Bool):Void {
			if (!native.blocking)
				return;
			var flag = temporaryRegister(IrType.Bool, registerTypes);
			instructions.emit(HlOp.LoadBool, flag, (enabled ? 1 : 0));
			instructions.emit(HlOp.Call1, temporaryRegister(IrType.Void, registerTypes),
				requireFunction(HlLoweringDecisions.BLOCKING_NATIVE), flag);
		}
		setBlocking(true);
		var resultType = HlLoweringDecisions.directCType(direct.result),
			result = temporaryRegister(resultType, registerTypes);
		instructions.emitPool(HlOp.CallN, result, requireFunction(native.name), arguments);
		setBlocking(false);
		if (direct.result == CValueCode.Void) {
			defineRegister(output, registers, registerTypes);
			return;
		}
		var destination = defineRegister(output, registers, registerTypes);
		switch [direct.result, native.result] {
			case [_, IrType.Bool]:
				var done = freshLabel();
				instructions.emit(HlOp.LoadBool, destination, 1);
				instructions.emit(HlOp.JumpNotEqual, result, constantRegister(0, instructions, registerTypes), done);
				instructions.emit(HlOp.LoadBool, destination, 0);
				instructions.emit(HlOp.Label, done);
			case [CValueCode.F32, IrType.F64]:
				instructions.emit(HlOp.ToSFloat, destination, result);
			case [CValueCode.I8 | CValueCode.U8 | CValueCode.I16 | CValueCode.U16, _]:
				narrowInteger(destination, result, direct.result, registerTypes, instructions);
			case _:
				instructions.emit(HlOp.Move, destination, result);
		}
	}

	/** Throws unless the function `sym` names can be a function value: an ordinary C function only as `cNativeValue` allows. */
	function requireFunctionValue(sym:IrSymbol):Void {
		var native = cNatives.get(sym.id);
		if (native != null && !HlLoweringDecisions.cNativeValue(native))
			throw new InternalError('C function "${sym.name}" cannot be a function value: its values need a conversion or the runtime\'s dispatch');
	}

	/** `destination` set to `source` converted to narrow C integer `code` and back to I32: sign- or zero-extended. */
	function narrowInteger(destination:Int, source:Int, code:CValueCode, registerTypes:Array<Int>,
			instructions:HlBodyBuilder):Void {
		var bits = code == CValueCode.I8 || code == CValueCode.U8 ? 8 : 16;
		if (code == CValueCode.U8 || code == CValueCode.U16) {
			instructions.emit(HlOp.BitAnd, destination, source,
				constantRegister((1 << bits) - 1, instructions, registerTypes));
			return;
		}
		var shift = constantRegister(32 - bits, instructions, registerTypes);
		instructions.emit(HlOp.ShiftLeft, destination, source, shift);
		instructions.emit(HlOp.ShiftRight, destination, destination, shift);
	}

	/** The shape of the structure value `object`: the name of its record. */
	function structureShape(object:IrValueId):String
		return switch requireBody().valueType(object) {
			case Structure(shapeSym): shapeSym.name();
			default: throw new InternalError('IR value ${(object : Int)} is not a structure');
		};

	function lowerFieldGet(row:Int, output:IrValueId, registers:Array<Int>, registerTypes:Array<Int>,
			instructions:HlBodyBuilder):Void {
		var body = requireBody();
		var object = body.operand(row, 0),
			fieldSym = body.symbol(row),
			fieldName = fieldSym.name,
			local = scratch.scalarLocals.get(object);
		if (local != null) {
			var source:Int = cast local.fields.get(fieldName);
			instructions.emit(HlOp.Move, defineRegister(output, registers, registerTypes), source);
			return;
		}
		var objectType = body.valueType(object),
			outputType = body.valueType(output),
			destination = defineRegister(output, registers, registerTypes),
			nativeLayout = objectFieldNativeLayout(objectType, object, fieldName),
			storageType = internNativeStorage(outputType, nativeLayout);
		if (outputType.match(I64) && storageType != null && narrowerThanRegister(outputType, nativeLayout)) {
			var stored = temporaryRegisterType(storageType, registerTypes);
			instructions.emit(HlOp.FieldGet, stored, requireRegister(object, registers),
				requireObjectField(objectType, object, fieldSym));
			instructions.emit(HlOp.ToInt, destination, stored);
			if (nativeLayout != null && !nativeLayout.signed) {
				var shift = temporaryRegister(IrType.I32, registerTypes);
				instructions.emit(HlOp.LoadInt, shift, internInt(32));
				instructions.emit(HlOp.ShiftLeft, destination, destination, shift);
				instructions.emit(HlOp.UnsignedShiftRight, destination, destination, shift);
			}
		} else
			instructions.emit(HlOp.FieldGet, destination, requireRegister(object, registers),
				requireObjectField(objectType, object, fieldSym));
		// A byte or short field reads at its width, sign-extended when its type is flavored signed: the runtime widens it.
	}

	/**
	 * Removes the labels no jump or trap names. HashLink needs a label only where control lands by a jump, and every label written is an
	 * instruction the VM compiles at load; a block reached by falling through needs none. Debug locations and the positions of
	 * debug assignments follow the instructions that stay.
	 */
	function dropUnreferencedLabels(instructions:HlBodyBuilder, debugLocations:Array<HlDebugLocation>,
			assignments:Null<Array<Int>>):Void {
		var referenced = scratch.referencedLabels;
		referenced.clear();
		var length = instructions.length;
		for (index in 0...length) {
			var op:HlOp = instructions.opcodes[index];
			if (op == HlOp.Switch) {
				var start = instructions.c[index], count = instructions.d[index];
				for (i in 0...count)
					referenced.add(instructions.pool[start + i]);
			} else {
				var target = HlBody.jumpTargetOf(op, instructions.a[index], instructions.b[index],
					instructions.c[index]);
				if (target >= 0)
					referenced.add(target);
			}
		}
		var located = debugLocations.length == length, kept = 0, positions = scratch.keptPositions;
		positions.truncate(0);
		for (index in 0...length) {
			positions.push(kept);
			if (instructions.opcodes[index] == HlOp.Label && !referenced.has(instructions.a[index]))
				continue;
			if (kept != index)
				instructions.copyRow(kept, index);
			if (located)
				debugLocations[kept] = debugLocations[index];
			kept++;
		}
		if (kept == length)
			return;
		positions.push(kept);
		instructions.truncate(kept);
		if (located)
			debugLocations.truncate(kept);
		if (assignments != null) {
			var at = 0;
			while (at < assignments.length) {
				var pos = assignments[at + 1];
				if (pos >= 0)
					assignments[at + 1] = positions[pos];
				var scopeEnd = assignments[at + 2];
				if (scopeEnd >= 0)
					assignments[at + 2] = positions[scopeEnd];
				at += 3;
			}
		}
	}

	function appendDebugLocations(output:Array<HlDebugLocation>, count:Int, position:IrPosition):Void
		for (_ in 0...count)
			output.push(debugLocation(position));

	static final generatedDebugLocation:HlDebugLocation = HlDebugLocation.inFile("<generated>", 1, 1, 1, 1, -1, -1, 1);

	// The position the last location was made from, and that location: consecutive instructions mostly share their source.
	var lastPosition = -1;
	var lastLocation = generatedDebugLocation;

	function debugLocation(position:IrPosition):HlDebugLocation {
		if (position.toInt() == lastPosition)
			return lastLocation;
		var location = position.located() ? HlDebugLocation.of(position) : generatedDebugLocation;
		lastPosition = position.toInt();
		lastLocation = location;
		return location;
	}

	/**
	 * Fills the scratch's located runs from `locations`: each run of opcodes sharing a location with a byte range, last first,
	 * so a binding's scope end is found by reading integers and each location is read once.
	 */
	function collectLocatedRuns(locations:Array<HlDebugLocation>):Void {
		var ends = scratch.locatedRunEnds,
			anchors = scratch.locatedRunAnchors,
			starts = scratch.locatedRunStarts,
			index = locations.length - 1;
		ends.truncate(0);
		anchors.truncate(0);
		starts.truncate(0);
		while (index >= 0) {
			var location = locations[index], end = index;
			while (index > 0 && locations[index - 1] == location)
				index--;
			index--;
			var start = location.start;
			if (start >= 0) {
				ends.push(end);
				anchors.push(location.anchor);
				starts.push(start);
			}
		}
	}

	/**
		The scope ends after the last location inside the binding's source range at or
		after `position`. That is the binding's overall last in-range location when
		it falls at or after `position`, so it is found once per scope, not once per
		assignment.
	 **/
	function scopeEndPosition(binding:Int, position:Int, instructionCount:Int, lastByScope:Array<Int>):Int {
		var body = requireBody();
		// Per binding, as a function's assignments of a variable share it: -2 until it is found.
		var lastInScope = lastByScope[binding];
		if (lastInScope == -2) {
			lastInScope = -1;
			// Offsets of one anchor compare as the file's do; a location of another declaration is outside a binding of this one.
			var start = body.bindingScopeStart(binding),
				end = body.bindingScopeEnd(binding),
				anchor = body.bindingAnchor(binding),
				anchors = scratch.locatedRunAnchors,
				starts = scratch.locatedRunStarts;
			for (run in 0...starts.length) {
				var at = starts[run];
				if (anchors[run] == anchor && at >= start && at < end) {
					lastInScope = scratch.locatedRunEnds[run];
					break;
				}
			}
			lastByScope[binding] = lastInScope;
		}
		var end = (lastInScope >= position ? lastInScope : position) + 1;
		return end >= instructionCount ? -1 : end;
	}

	static function blockPosition(body:IrBody, block:Int):IrPosition {
		var first = body.firstRow(block);
		if (first >= 0)
			return body.position(first);
		return IrPosition.generated("empty-hl-block");
	}

	/**
		HashLink traps are lexical in the bytecode stream. CFG block identifiers are
		allocation details, so lay each protected region out before its handler and
		its continuation regardless of block creation order.
	 **/
	function layOut():Array<Int> {
		var body = requireBody();
		var size = 0;
		for (block in 0...body.blockCount())
			if (body.blockId(block) >= size)
				size = body.blockId(block) + 1;
		var byId = compiler.ir.IrPassScratch.filledInts(scratch.blocksById, size, -1), layout = scratch.layout;
		for (block in 0...body.blockCount())
			byId[body.blockId(block)] = block;
		scratch.laidOut.clear();
		layout.truncate(0);
		appendReversePostorder(body.blockId(0));
		for (block in 0...body.blockCount())
			if (!scratch.laidOut.has(body.blockId(block)) && body.firstRow(block) >= 0)
				appendReversePostorder(body.blockId(block));
		// A block with neither instructions nor a terminator writes nothing.
		var kept = 0;
		for (block in layout)
			if (body.firstRow(block) >= 0)
				layout[kept++] = block;
		layout.resize(kept);
		var positions = compiler.ir.IrPassScratch.filledInts(scratch.layoutPositions, size, -1);
		for (index in 0...kept)
			positions[body.blockId(layout[index])] = index;
		return layout;
	}

	function appendReversePostorder(entry:Int):Void {
		var postorder = scratch.postorder;
		postorder.truncate(0);
		visitPostorder(entry);
		var index = postorder.length;
		while (index > 0) {
			index--;
			scratch.layout.push(postorder[index]);
		}
	}

	/**
	 * Depth first from `id` over the blocks not laid out yet. Each block on the walk's stack has a run of children in
	 * `children`, from the end of the run below it to `stackEnd`, of which `stackNext` is the next to visit.
	 */
	function visitPostorder(id:Int):Void {
		var byId = scratch.blocksById, laidOut = scratch.laidOut;
		if (id < 0 || id >= byId.length || byId[id] < 0 || !laidOut.add(id))
			return;
		var stackBlocks = scratch.stackBlocks,
			stackNext = scratch.stackNext,
			stackEnd = scratch.stackEnd,
			children = scratch.children;
		stackBlocks.truncate(0);
		stackNext.truncate(0);
		stackEnd.truncate(0);
		children.truncate(0);
		pushPostorder(id);
		while (stackBlocks.length > 0) {
			var top = stackBlocks.length - 1;
			if (stackNext[top] < stackEnd[top]) {
				var child = children[stackNext[top]];
				stackNext[top]++;
				if (child >= 0 && child < byId.length && byId[child] >= 0 && laidOut.add(child))
					pushPostorder(child);
			} else {
				scratch.postorder.push(byId[stackBlocks[top]]);
				children.resize(top > 0 ? stackEnd[top - 1] : 0);
				stackBlocks.pop();
				stackNext.pop();
				stackEnd.pop();
			}
		}
	}

	/** Puts block `id` on the walk's stack, with its children (`visitPostorder`). */
	function pushPostorder(id:Int):Void {
		var body = requireBody();
		var children = scratch.children;
		scratch.stackBlocks.push(id);
		scratch.stackNext.push(children.length);
		appendPostorderChildren(body, scratch.blocksById[id], children);
		scratch.stackEnd.push(children.length);
	}

	static function appendPostorderChildren(body:IrBody, block:Int, children:Array<Int>):Void {
		var catchBlock = -1, afterBlock = -1, terminator = body.terminatorRow(block), row = body.firstRow(block);
		while (row >= 0 && row != terminator) {
			if (body.opcode(row) == IrOpcode.BeginTry) {
				catchBlock = body.auxInt(row, 0);
				afterBlock = body.auxInt(row, 1);
			}
			row = body.nextRow(row);
		}
		if (catchBlock >= 0) {
			// Visit structural exits first because reversal places the protected
			// body before its handler and the handler before the shared exit.
			children.push(afterBlock);
			children.push(catchBlock);
		}
		if (terminator >= 0)
			switch body.opcode(terminator) {
				case IrOpcode.Jump:
					children.push(body.aux(terminator));
				case IrOpcode.Branch:
					children.push(body.auxInt(terminator, 1));
					children.push(body.auxInt(terminator, 0));
				case IrOpcode.Switch:
					// Each successor once, the targets in order and then the default, pushed last first.
					var count = body.successorCount(terminator), index = count;
					while (index > 0) {
						index--;
						var target = body.successor(terminator, index), first = true;
						for (earlier in 0...index)
							if (body.successor(terminator, earlier) == target)
								first = false;
						if (first)
							children.push(target);
					}
				default:
			}
	}

	/**
	 * Groups the phi moves of `fn` by the block their edge leaves, in the order of the phis and of their inputs. Only an edge
	 * that is a jump can carry moves; a block whose moves go to more than one block has the target -2.
	 */
	function groupPhiMoves():Void {
		var body = requireBody();
		if (!body.mayContain(IrOpcode.Phi)) {
			compiler.ir.IrPassScratch.filledInts(scratch.moveStart, nextLabel, 0);
			compiler.ir.IrPassScratch.filledInts(scratch.moveCount, nextLabel, 0);
			compiler.ir.IrPassScratch.filledInts(scratch.moveTarget, nextLabel, -1);
			return;
		}
		var size = nextLabel, total = 0;
		var phiRows:Array<Int> = [];
		var starts = compiler.ir.IrPassScratch.filledInts(scratch.moveStart, size, 0),
			counts = compiler.ir.IrPassScratch.filledInts(scratch.moveCount, size, 0),
			targets = compiler.ir.IrPassScratch.filledInts(scratch.moveTarget, size, -1);
		for (block in 0...body.blockCount()) {
			var id = body.blockId(block), row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Phi) {
					phiRows.push(row);
					for (input in 0...body.operandCount(row)) {
						var from = body.auxInt(row, input);
						if (from >= size) {
							size = from + 1;
							while (starts.length < size)
								starts.push(0);
							while (counts.length < size)
								counts.push(0);
							while (targets.length < size)
								targets.push(-1);
						}
						counts[from]++;
						total++;
						var target = targets[from];
						targets[from] = target == -1 || target == id ? id : -2;
					}
				}
				row = body.nextRow(row);
			}
		}
		var offset = 0;
		for (id in 0...size) {
			starts[id] = offset;
			offset += counts[id];
			counts[id] = 0;
		}
		var destinations = compiler.ir.IrPassScratch.filledInts(scratch.moveDestinations, total, -1),
			sources = compiler.ir.IrPassScratch.filledInts(scratch.moveSources, total, -1);
		for (row in phiRows)
			for (input in 0...body.operandCount(row)) {
				var from = body.auxInt(row, input), at = starts[from] + counts[from];
				destinations[at] = body.output(row);
				sources[at] = body.operand(row, input);
				counts[from]++;
			}
	}

	/** Whether the edge `from` to `to` has phi moves. */
	function hasPhiMoves(from:Int, to:Int):Bool {
		if (from < 0 || from >= scratch.moveCount.length || scratch.moveCount[from] == 0)
			return false;
		var target = scratch.moveTarget[from];
		return target == to || target == -2;
	}

	/**
	 * Writes the phi moves of the jump leaving `from`, which happen at once; `scratch.writtenValues` and `writtenPositions` are
	 * then the values written and where.
	 */
	function emitPhiMoves(from:Int, registers:Array<Int>, registerTypes:Array<Int>,
			instructions:HlBodyBuilder):Void {
		if (scratch.moveTarget[from] == -2)
			throw new InternalError("Phi elimination requires split critical edges");
		var writtenValues = scratch.writtenValues,
			writtenPositions = scratch.writtenPositions,
			destinations = scratch.moveDestinations,
			sources = scratch.moveSources,
			start = scratch.moveStart[from],
			count = scratch.moveCount[from];
		writtenValues.truncate(0);
		writtenPositions.truncate(0);
		if (count == 1) {
			var destination = requireRegister(IrValueId.of(destinations[start]), registers),
				source = requireRegister(IrValueId.of(sources[start]), registers);
			if (destination != source) {
				writtenValues.push(destinations[start]);
				writtenPositions.push(instructions.length);
				instructions.emit(HlOp.Move, destination, source);
			}
			return;
		}
		// A move is written once no move still to be written reads its destination, and a cycle of moves is broken by saving
		// one destination in a temporary and reading that instead.
		var pendingDestinations = scratch.pendingDestinations,
			pendingSources = scratch.pendingSources,
			pendingValues = scratch.pendingValues;
		pendingDestinations.truncate(0);
		pendingSources.truncate(0);
		pendingValues.truncate(0);
		for (index in start...start + count) {
			var destination = requireRegister(IrValueId.of(destinations[index]), registers),
				source = requireRegister(IrValueId.of(sources[index]), registers);
			if (destination != source) {
				pendingDestinations.push(destination);
				pendingSources.push(source);
				pendingValues.push(destinations[index]);
			}
		}
		while (pendingDestinations.length > 0) {
			var ready = -1;
			for (index in 0...pendingDestinations.length) {
				var read = false;
				for (other in 0...pendingSources.length)
					if (pendingSources[other] == pendingDestinations[index]) {
						read = true;
						break;
					}
				if (!read) {
					ready = index;
					break;
				}
			}
			if (ready < 0) {
				var saved = pendingDestinations[0],
					temporary = temporaryRegisterType(registerTypes[saved], registerTypes);
				instructions.emit(HlOp.Move, temporary, saved);
				for (index in 0...pendingSources.length)
					if (pendingSources[index] == saved)
						pendingSources[index] = temporary;
				continue;
			}
			var destination = pendingDestinations[ready], source = pendingSources[ready];
			writtenValues.push(pendingValues[ready]);
			writtenPositions.push(instructions.length);
			instructions.emit(HlOp.Move, destination, source);
			for (index in ready...pendingDestinations.length - 1) {
				pendingDestinations[index] = pendingDestinations[index + 1];
				pendingSources[index] = pendingSources[index + 1];
				pendingValues[index] = pendingValues[index + 1];
			}
			pendingDestinations.pop();
			pendingSources.pop();
			pendingValues.pop();
		}
	}

	/** Records the pending fused comparison jump (without a target yet). */
	function setFusedComparison(operation:Int, leftNull:Bool, rightNull:Bool, leftReg:Int, rightReg:Int,
			float:Bool):Void {
		fusedPendingFloat = float;
		if (operation == 2 && (leftNull || rightNull)) {
			fusedPendingOp = HlOp.JumpNull;
			fusedPendingA = leftNull ? rightReg : leftReg;
			fusedPendingB = 0;
		} else {
			fusedPendingOp = switch operation {
				case 0: HlOp.JumpSignedLess;
				case 1: HlOp.JumpSignedLessOrEqual;
				default: HlOp.JumpEqual;
			};
			fusedPendingA = leftReg;
			fusedPendingB = rightReg;
		}
	}

	/** Emits the jump taken when a comparison holds to `target`. */
	static function emitComparisonJump(instructions:HlBodyBuilder, operation:Int, leftNull:Bool, rightNull:Bool,
			leftReg:Int, rightReg:Int, target:Int):Void {
		if (operation == 2 && (leftNull || rightNull)) {
			instructions.emit(HlOp.JumpNull, leftNull ? rightReg : leftReg, target);
			return;
		}
		var op:HlOp = switch operation {
			case 0: HlOp.JumpSignedLess;
			case 1: HlOp.JumpSignedLessOrEqual;
			default: HlOp.JumpEqual;
		};
		instructions.emit(op, leftReg, rightReg, target);
	}

	/**
	 * Emits the jump taken exactly when the fused comparison is not, to `target`. Floats (`float`) use the VM's "not" jumps,
	 * taken on NaN too; the VM compares those as floats only, so integers use the signed complements.
	 */
	static function emitComplementJump(instructions:HlBodyBuilder, op:HlOp, left:Int, right:Int, target:Int,
			float:Bool):Void
		switch op {
			case HlOp.JumpSignedLess:
				instructions.emit(float ? HlOp.JumpNotLess : HlOp.JumpSignedGreaterOrEqual, left, right, target);
			// !(left <= right) is !(right >= left), and for integers left > right
			case HlOp.JumpSignedLessOrEqual:
				if (float)
					instructions.emit(HlOp.JumpNotGreaterOrEqual, right, left, target);
				else
					instructions.emit(HlOp.JumpSignedGreater, left, right, target);
			case HlOp.JumpNull:
				instructions.emit(HlOp.JumpNotNull, left, target);
			case HlOp.JumpTrue:
				instructions.emit(HlOp.JumpFalse, left, target);
			case HlOp.JumpFalse:
				instructions.emit(HlOp.JumpTrue, left, target);
			case HlOp.JumpEqual:
				instructions.emit(HlOp.JumpNotEqual, left, right, target);
			default:
				throw new InternalError("Not a comparison jump");
		}

	static function isFloat(type:IrType):Bool
		return switch type {
			case F32 | F64: true;
			default: false;
		};

	static function emitFusedJump(instructions:HlBodyBuilder, op:HlOp, left:Int, right:Int, target:Int):Void
		switch op {
			case HlOp.JumpSignedLess, HlOp.JumpSignedLessOrEqual, HlOp.JumpEqual:
				instructions.emit(op, left, right, target);
			case HlOp.JumpNull, HlOp.JumpTrue, HlOp.JumpFalse:
				instructions.emit(op, left, target);
			default:
				throw new InternalError("Not a comparison jump");
		}

	function lowerComparison(output:IrValueId, left:IrValueId, right:IrValueId, operation:Int, leftNull:Bool,
			rightNull:Bool, registers:Array<Int>, registerTypes:Array<Int>, instructions:HlBodyBuilder):Void {
		var destination = defineRegister(output, registers, registerTypes);
		var leftReg = requireRegister(left, registers),
			rightReg = requireRegister(right, registers);
		var trueLabel = freshLabel(),
			endLabel = freshLabel();
		emitComparisonJump(instructions, operation, leftNull, rightNull, leftReg, rightReg, trueLabel);
		instructions.emit(HlOp.LoadBool, destination, 0);
		instructions.emit(HlOp.Jump, endLabel);
		instructions.emit(HlOp.Label, trueLabel);
		instructions.emit(HlOp.LoadBool, destination, 1);
		instructions.emit(HlOp.Label, endLabel);
	}

	/**
	 * An `I32` or `I64` read as unsigned, as a Float. The VM's unsigned conversion reads only an `I32` as unsigned, so an `I64`
	 * converts its two halves, each exactly, and adds them: one rounding, as a native unsigned conversion makes.
	 */
	function lowerUnsignedToFloat(output:IrValueId, value:IrValueId, registers:Array<Int>, registerTypes:Array<Int>,
			instructions:HlBodyBuilder):Void {
		var body = requireBody(), source = requireRegister(value, registers);
		if (!body.valueType(value).match(I64)) {
			instructions.emit(HlOp.ToUFloat, defineRegister(output, registers, registerTypes), source);
			return;
		}
		var count = temporaryRegister(IrType.I64, registerTypes),
			highWide = temporaryRegister(IrType.I64, registerTypes),
			high = temporaryRegister(IrType.I32, registerTypes),
			low = temporaryRegister(IrType.I32, registerTypes),
			highFloat = temporaryRegister(IrType.F64, registerTypes),
			lowFloat = temporaryRegister(IrType.F64, registerTypes),
			scale = temporaryRegister(IrType.F64, registerTypes);
		instructions.emit(HlOp.LoadInt, count, internInt(32));
		instructions.emit(HlOp.UnsignedShiftRight, highWide, source, count);
		instructions.emit(HlOp.ToInt, high, highWide);
		instructions.emit(HlOp.ToInt, low, source);
		instructions.emit(HlOp.ToUFloat, highFloat, high);
		instructions.emit(HlOp.ToUFloat, lowFloat, low);
		instructions.emit(HlOp.LoadFloat, scale, internFloat(4294967296.0));
		instructions.emit(HlOp.Mul, highFloat, highFloat, scale);
		instructions.emit(HlOp.Add, defineRegister(output, registers, registerTypes), highFloat, lowFloat);
	}

	/** A label of the function being lowered that no block has: block `b` is label `b`. */
	function freshLabel():Int
		return nextLabel++;

	/**
	 * The pointer offsets of `fn` read only as the address of loads and stores, by output id. HashLink's memory opcodes take a
	 * byte offset register, so such an address is never made: each access takes the offset's pointer and byte offset itself.
	 * `uses` counts every read of a value; a debug binding keeps the offset, so a debugger can show it.
	 */
	function foldPointerOffsets(uses:Array<Int>):Void {
		var body = requireBody();
		var limit = body.valueLimit(),
			pointers = compiler.ir.IrPassScratch.filledInts(scratch.foldedPointers, limit, -1),
			offsets = compiler.ir.IrPassScratch.filledInts(scratch.foldedOffsets, limit, -1),
			addressUses = compiler.ir.IrPassScratch.filledInts(scratch.addressUses, limit, 0);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.PointerOffset:
						pointers[body.output(row)] = body.operand(row, 0);
						offsets[body.output(row)] = body.operand(row, 1);
					case IrOpcode.MemoryLoad, IrOpcode.MemoryStore:
						addressUses[body.operand(row, 0)]++;
					default:
				}
				row = body.nextRow(row);
			}
		}
		for (index in 0...body.bindingCount())
			pointers[body.bindingValue(index)] = -1;
		var any = false;
		for (id in 0...limit)
			if (pointers[id] >= 0) {
				if (addressUses[id] == 0 || addressUses[id] != uses[id])
					pointers[id] = -1;
				else
					any = true;
			}
		hasFoldedAddresses = any;
	}

	/** Whether pointer offset `value` is folded into the loads and stores that read it (`foldPointerOffsets`). */
	inline function folded(value:IrValueId):Bool
		return hasFoldedAddresses && scratch.foldedPointers[value] >= 0;

	/**
	 * The byte offset register of the address `pointer` for a memory access, with its base register in `memoryBase`: a folded
	 * offset's pointer and byte offset, or `pointer` itself at a zero offset.
	 */
	function memoryAddress(pointer:IrValueId, instructions:HlBodyBuilder, registers:Array<Int>,
			registerTypes:Array<Int>):Int {
		if (folded(pointer)) {
			memoryBase = requireRegister(IrValueId.of(scratch.foldedPointers[pointer]), registers);
			return requireRegister(IrValueId.of(scratch.foldedOffsets[pointer]), registers);
		}
		var zeroOffset = temporaryRegister(IrType.I32, registerTypes);
		instructions.emit(HlOp.LoadInt, zeroOffset, internInt(0));
		memoryBase = requireRegister(pointer, registers);
		return zeroOffset;
	}

	/** Whether the function being lowered has folded pointer offsets, and the base register `memoryAddress` gave last. */
	var hasFoldedAddresses = false;

	var memoryBase = 0;

	function defineRegister(value:IrValueId, registers:Array<Int>, types:Array<Int>):Int {
		var body = requireBody();
		if (registers[value] >= 0)
			return registers[value];
		var index = types.length;
		registers[value] = index;
		types.push(internTypeId(body.valueTypeId(value)));
		return index;
	}

	/**
	 * A HashLink String is an object carrying its UTF-16 data and length. A literal reads a global holding one String
	 * created when the module loads, or, for a literal a patch introduces, when the patch is applied; evaluating it
	 * allocates nothing.
	 */
	function lowerStringLiteral(destination:Int, value:String, registerTypes:Array<Int>,
			instructions:HlBodyBuilder):Void
		instructions.emit(HlOp.GlobalGet, destination, internStringLiteral(value));

	/**
	 * A constructor without fields denotes one value, so it is made the first time it is evaluated and kept in a global;
	 * every later evaluation is a global load. Making it on first use needs no initialization order, and a global a patch
	 * adds simply starts out null.
	 */
	function lowerEnumConstant(destination:Int, typeName:String, constructor:Int,
			instructions:HlBodyBuilder):Void {
		var global = internEnumValue(typeName, constructor),
			make = freshLabel(),
			done = freshLabel();
		instructions.emit(HlOp.GlobalGet, destination, global);
		instructions.emit(HlOp.JumpNull, destination, make);
		instructions.emit(HlOp.Jump, done);
		instructions.emit(HlOp.Label, make);
		instructions.emit(HlOp.MakeEnum, destination, constructor, instructions.pool.length, 0);
		instructions.emit(HlOp.GlobalSet, global, destination);
		instructions.emit(HlOp.Label, done);
	}

	/** The array bounds proved and validated in the block being lowered, and the loops' proofs of the function. */
	final arrayBounds:HlArrayBounds;

	/**
	 * The byte-offset register of every array and index pair accessed so far in the block being lowered, by its number
	 * (`HlArrayBounds.pair`). The offset depends only on the index, so it stays valid however much code runs in between.
	 * Read validation is recorded separately, since fused reads no longer need an offset register.
	 */
	final elementOffsets:Map<Int, Int> = [];

	/** By block id, the offsets known where the block ends, three numbers each: the array, the index and the register. */
	final exitOffsets:Map<Int, Array<Int>> = [];

	/** The value array each array value's header leads to, resolved in the block being lowered (`valueArrayView`). */
	final valueArrayViews:Map<Int, ValueArrayView> = [];

	final valueArrayAccesses = new ValueArrayAccessSymbols();

	/** The array values of the function being lowered that have inline accesses, and their views resolved where defined. */
	final viewedArrays:Map<Int, Bool> = [];

	final definedViews:Map<Int, ValueArrayView> = [];

	var hasViewedArrays = false;

	/**
	 * The native that reads a `SpanGet`'s element (HashLink's `span_get_*`), by its size and signedness and the type the
	 * value is held in. HashLink's x86-64 JIT reads a 32-bit or double element inline, as it does an array's.
	 */
	static function spanNative(body:IrBody, row:Int):{symbol:String, result:IrType} {
		var size = body.aux(row) >> 1, signed = body.aux(row) & 1 == 1, type = body.valueType(body.output(row));
		return switch size {
			case 1: {symbol: signed ? "span_get_i8" : "span_get_u8", result: IrType.I32};
			case 2: {symbol: signed ? "span_get_i16" : "span_get_u16", result: IrType.I32};
			case 4 if (type.match(F32)): {symbol: "span_get_f32", result: IrType.F32};
			case 4: {symbol: "span_get_i32", result: IrType.I32};
			case 8 if (type.match(F64)): {symbol: "span_get_f64", result: IrType.F64};
			case 8: {symbol: "span_get_i64", result: IrType.I64};
			default: throw new InternalError('Unsupported span element size $size');
		};
	}

	/**
	 * An Int or Float array write: an unchecked write (proved by BCE or an earlier in-block access with nothing that may
	 * shrink the array in between) skips the bounds test via `RefData` + `SetMem`; a checked write emits `OSetArray`
	 * (whose x86-64 JIT fuses the unsigned bounds check via `OJitArrayCheck` and never lengthens the array, ADR 0031)
	 * and proves the `(array, index)` pair for subsequent writes in the same block.
	 */
	function lowerRawArrayWrite(array:IrValueId, index:IrValueId, source:Int, unchecked:Bool,
			instructions:HlBodyBuilder, registers:Array<Int>, registerTypes:Array<Int>):Void {
		var body = requireBody();
		var arrayType = body.valueType(array), elementShift = rawArrayShift(arrayType);
		if (elementShift == null)
			throw new InternalError("Inline array access requires an Int or Float array");
		var arrayRegister = requireRegister(array, registers),
			indexRegister = requireRegister(index, registers);
		if (unchecked)
			arrayBounds.prove(array, index);
		else if (!arrayBounds.isProven(array, index)) {
			instructions.emit(HlOp.ArraySet, arrayRegister, indexRegister, source);
			arrayBounds.prove(array, index);
			return;
		}
		var key = arrayBounds.pair(array, index), offset = elementOffsets.get(key);
		if (offset == null) {
			var shift = temporaryRegister(IrType.I32, registerTypes);
			offset = temporaryRegister(IrType.I32, registerTypes);
			instructions.emit(HlOp.LoadInt, shift, internInt(elementShift));
			instructions.emit(HlOp.ShiftLeft, offset, indexRegister, shift);
			elementOffsets.set(key, offset);
		}
		var data = temporaryRegister(IrType.Bytes, registerTypes);
		instructions.emit(HlOp.RefData, data, arrayRegister);
		instructions.emit(HlOp.SetMem, data, offset, source);
	}

	/** The two references a reference-identity test compares, as raw pointers. */
	function identityPointers(row:Int, instructions:HlBodyBuilder, registers:Array<Int>,
			registerTypes:Array<Int>):Array<Int> {
		var body = requireBody();
		var pointers = scratch.identityPointers;
		pointers.truncate(0);
		for (index in 0...body.operandCount(row)) {
			var source = requireRegister(body.operand(row, index), registers);
			var pointer = temporaryRegister(IrType.RawPtr, registerTypes);
			instructions.emit(HlOp.UnsafeCast, pointer, source);
			pointers.push(pointer);
		}
		return pointers;
	}

	/** An array push or byte read or write: the common case inline, the native on the slow path. */
	function lowerRuntimeFastPath(row:Int, output:IrValueId, name:String, kind:HlCallKind,
			instructions:HlBodyBuilder, registers:Array<Int>, registerTypes:Array<Int>):Void {
		var body = requireBody();
		var push = kind == ArrayPush, get = kind == BytesGet;
		var destination = defineRegister(output, registers, registerTypes);
		var args = operandRegisters(row, 0, registers);
		var slow = freshLabel(),
			done = freshLabel();
		var size = temporaryRegister(IrType.I32, registerTypes);
		// The array was checked before the row (`HlLoweringDecisions.receiverOf`); null bytes take the native.
		if (!push)
			instructions.emit(HlOp.JumpNull, args[0], slow);
		// The header is read through an object type laid out like it: one field access per header field. The fast path falls
		// through; the slow path is the native, which keeps allocation and error behavior.
		var header = temporaryRegisterType(internRuntimeHeader(push ? ArrayHeader : BytesHeader), registerTypes);
		instructions.emit(HlOp.UnsafeCast, header, args[0]);
		if (push) {
			var capacity = temporaryRegister(IrType.I32, registerTypes);
			var one = temporaryRegister(IrType.I32, registerTypes);
			instructions.emit(HlOp.FieldGet, size, header, 1);
			instructions.emit(HlOp.FieldGet, capacity, header, 2);
			instructions.emit(HlOp.JumpUnsignedGreaterOrEqual, size, capacity, slow);
			instructions.emit(HlOp.LoadInt, one, internInt(1));
			instructions.emit(HlOp.Add, destination, size, one);
			instructions.emit(HlOp.FieldSet, header, 1, destination);
			var data = temporaryRegister(IrType.RawPtr, registerTypes);
			instructions.emit(HlOp.RefData, data, args[0]);
			var parts = IrArrayNatives.parse(name);
			switch parts == null ? null : parts.element {
				// An 8- or 16-bit element is written at its byte offset; it holds no reference to record.
				case I8 | U8:
					instructions.emit(HlOp.SetI8, data, size, args[1]);
				case I16 | U16:
					var offset = temporaryRegister(IrType.I32, registerTypes);
					instructions.emit(HlOp.Add, offset, size, size);
					instructions.emit(HlOp.SetI16, data, offset, args[1]);
				default:
					// OSetref performs the managed store/write barrier without OSetArray's native bounds helper.
					var slot = temporaryRegisterType(internReference(body.valueType(body.operand(row, 1))),
						registerTypes);
					instructions.emit(HlOp.UnsafeCast, slot, data);
					instructions.emit(HlOp.RefOffset, slot, slot, size);
					instructions.emit(HlOp.Setref, slot, args[1]);
			}
		} else {
			var data = temporaryRegister(IrType.RawPtr, registerTypes);
			instructions.emit(HlOp.FieldGet, size, header, 1);
			instructions.emit(HlOp.JumpUnsignedGreaterOrEqual, args[1], size, slow);
			instructions.emit(HlOp.FieldGet, data, header, 0);
			if (get)
				instructions.emit(HlOp.GetI8, destination, data, args[1]);
			else {
				instructions.emit(HlOp.SetI8, data, args[1], args[2]);
				instructions.emit(HlOp.LoadBool, destination, 1);
			}
		}
		instructions.emit(HlOp.Jump, done);
		instructions.emit(HlOp.Label, slow);
		if (args.length == 2)
			instructions.emit(HlOp.Call2, destination, requireFunction(name), args[0], args[1]);
		else
			instructions.emitPool(HlOp.CallN, destination, requireFunction(name), args);
		instructions.emit(HlOp.Label, done);
	}

	function temporaryRegister(type:IrType, types:Array<Int>):Int {
		var index = types.length;
		types.push(internType(type));
		return index;
	}

	function temporaryRegisterType(type:Int, types:Array<Int>):Int {
		var index = types.length;
		types.push(type);
		return index;
	}

	function requireRegister(value:IrValueId, registers:Array<Int>):Int {
		var register = (value:Int) >= 0 && (value:Int) < registers.length ? registers[value] : -1;
		if (register < 0)
			throw new InternalError('IR value ${(value : Int)} is used before definition');
		return register;
	}

	// Everything below that asks the symbol tables or the function layout for an index also notes the question and the answer, when
	// the function being lowered is recorded: those requests are what lets another build give the function other indices.
	function internInt(value:Int):Int {
		var local = overlay;
		if (local != null) {
			var index = local.internInt(value);
			var reqLog = requestLog;
			if (reqLog != null)
				reqLog.recordConstInt(value, index);
			return index;
		}
		var index = symbols.internInt(value), keys = recordedKeys;
		if (keys != null)
			requestKeys.recordConstInt(value, index, keys, recordedAnswers);
		return index;
	}

	function internFloat(value:Float):Int {
		var local = overlay;
		if (local != null) {
			var index = local.internFloat(value);
			var reqLog = requestLog;
			if (reqLog != null)
				reqLog.recordConstFloat(value, index);
			return index;
		}
		var index = symbols.internFloat(value), keys = recordedKeys;
		if (keys != null)
			requestKeys.recordConstFloat(value, index, keys, recordedAnswers);
		return index;
	}

	function internString(value:String):Int {
		var local = overlay;
		if (local != null) {
			var index = local.internString(value);
			var reqLog = requestLog;
			if (reqLog != null)
				reqLog.recordConstString(value, index);
			return index;
		}
		var index = symbols.internString(value), keys = recordedKeys;
		if (keys != null)
			requestKeys.recordConstString(value, index, keys, recordedAnswers);
		return index;
	}

	function internType(type:IrType):Int
		return internTypeId(IrTypeIds.id(type));

	/**
	 * `internType` of the type with id `id`. The symbol table and the request numbers keep both answers by id, so a register's type
	 * is two array reads.
	 */
	function internTypeId(id:Int):Int {
		var local = overlay;
		if (local != null) {
			var index = local.internTypeId(id);
			var reqLog = requestLog;
			if (reqLog != null)
				reqLog.recordType(id, index);
			return index;
		}
		var index = symbols.internTypeId(id), keys = recordedKeys;
		if (keys != null)
			requestKeys.recordType(id, index, keys, recordedAnswers);
		return index;
	}

	/** The type of the interface `name`, which type tests name (`HlSymbolTable.interfaceType`). */
	function interfaceType(name:String):Int {
		var index = symbols.interfaceType(name), reqLog = requestLog;
		if (reqLog != null)
			reqLog.recordInterfaceType(name, index);
		var keys = recordedKeys;
		if (keys != null)
			requestKeys.recordInterfaceType(name, index, keys, recordedAnswers);
		return index;
	}

	function internFunctionType(arguments:Array<IrType>, result:IrType):Int
		return internType(IrType.Function(arguments, result));

	function internReference(type:IrType):Int {
		var id = IrTypeIds.id(type), local = overlay;
		if (local != null) {
			var index = local.internReferenceId(id);
			var reqLog = requestLog;
			if (reqLog != null)
				reqLog.recordRefTo(id, index);
			return index;
		}
		var index = symbols.internReferenceId(id), keys = recordedKeys;
		if (keys != null)
			requestKeys.recordRefTo(id, index, keys, recordedAnswers);
		return index;
	}

	/** An object type laid out like the runtime header `kind` (`HlSymbolTable.internRuntimeHeader`). */
	function internRuntimeHeader(kind:HlRuntimeHeader):Int {
		var local = overlay;
		if (local != null) {
			var index = local.internRuntimeHeader(kind);
			var reqLog = requestLog;
			if (reqLog != null)
				reqLog.recordRuntimeHeader(kind, index);
			return index;
		}
		var index = symbols.internRuntimeHeader(kind);
		if (recordedKeys != null)
			record(RuntimeHeader(kind, index));
		return index;
	}

	/**
	 * Whether a field stored as `layout` is narrower than a register of `type`, so a read extends it and a write truncates
	 * it; a field of the register's width only names its value kind, and its register reads and writes it as it is.
	 */
	static function narrowerThanRegister(type:IrType, layout:Null<compiler.ir.Ir.IrScalarStorage>):Bool
		return layout != null && layout.size < (type.match(I64) ? 8 : 4);

	function internNativeStorage(type:IrType, layout:Null<compiler.ir.Ir.IrScalarStorage>):Null<Int> {
		var local = overlay;
		if (local != null) {
			var index = local.internNarrowStorage(type, layout);
			var reqLog = requestLog;
			if (reqLog != null && layout != null)
				reqLog.recordNativeStorage(type, layout, index);
			return index;
		}
		var index = symbols.internNarrowStorage(type, layout);
		if (recordedKeys != null && layout != null)
			record(NativeStorage(type, layout, index));
		return index;
	}

	function internGlobalSlot(name:String, type:IrType):Int {
		var local = overlay;
		if (local != null) {
			var index = local.internGlobal(name, type);
			var reqLog = requestLog;
			if (reqLog != null)
				reqLog.recordGlobalSlot(name, type, index);
			return index;
		}
		var index = symbols.internGlobal(name, type);
		if (recordedKeys != null)
			record(GlobalSlot(name, type, index));
		return index;
	}

	function requireGlobal(name:String):Int {
		var index = symbols.requireGlobalIndex(name), reqLog = requestLog;
		if (reqLog != null)
			reqLog.recordGlobalByName(name, index);
		var keys = recordedKeys;
		if (keys != null)
			requestKeys.recordGlobalByName(name, index, keys, recordedAnswers);
		return index;
	}

	function internStringLiteral(value:String):Int {
		var local = overlay;
		if (local != null) {
			var index = local.internStringConstant(value);
			var reqLog = requestLog;
			if (reqLog != null)
				reqLog.recordStringLiteral(value, index);
			return index;
		}
		var index = symbols.internStringConstant(value), keys = recordedKeys;
		if (keys != null)
			requestKeys.recordStringLiteral(value, index, keys, recordedAnswers);
		return index;
	}

	function internEnumValue(enumName:String, constructor:Int):Int {
		var local = overlay;
		if (local != null) {
			var index = local.internEnumConstant(enumName, constructor);
			var reqLog = requestLog;
			if (reqLog != null)
				reqLog.recordEnumValue(enumName, constructor, index);
			return index;
		}
		var index = symbols.internEnumConstant(enumName, constructor), keys = recordedKeys;
		if (keys != null)
			requestKeys.recordEnumValue(enumName, constructor, index, keys, recordedAnswers);
		return index;
	}

	/**
	 * The type index of object `name`. An object the program no longer has can still be named by a function the module keeps
	 * for the running program's closures (`HlModuleAssembler.dropGuards`), such as a lambda an edit deleted or whose captures
	 * changed, with its environment. A resident session reuses that function's lowered code, but a resumed one lowers it again
	 * from its IR, so such an object resolves to the type the running module has (`publishedObjectType`).
	 */
	function requireObjectType(name:String, ?id:SymbolId):Int {
		var byId = objectTypeIndicesById;
		var index = id != null && !id.isNone() && byId != null ? byId.get(id) : objectTypeIndices.get(name);
		if (index == null)
			index = publishedObjectType(name);
		if (index == null)
			throw new HlMissingEntity('Unknown IR object "$name"');
		var reqLog = requestLog;
		if (reqLog != null)
			reqLog.recordType(IrTypeIds.id(IrType.Obj(SymbolTable.intern(name))), index);
		var keys = recordedKeys;
		if (keys != null)
			requestKeys.recordType(IrTypeIds.id(IrType.Obj(SymbolTable.intern(name))), index, keys, recordedAnswers);
		return index;
	}

	/** The published type index of object `name` when the program does not declare it, else null (see `requireObjectType`). */
	function publishedObjectType(name:String):Null<Int> {
		if (view.shape(name) != null)
			return null;
		var published = symbols.objectDefinition(name);
		return published == null ? null : published.index;
	}

	/** HashLink's index of field `name` in published object `typeName`, declared by it or one of its published bases. */
	function publishedFieldIndex(typeName:String, name:String):Null<{index:Int, owner:String}> {
		var owner:Null<String> = typeName;
		while (owner != null) {
			var index = symbols.objectFieldIndex(owner, name),
				published = symbols.objectDefinition(owner);
			if (index != null)
				return {index: index, owner: owner};
			owner = published == null ? null : switch published.definition {
				case Object(_, base, _, _, _, _, _, _) if (base >= 0):
					switch symbols.types[base] {
						case Object(baseName, _, _, _, _, _, _, _): symbols.string(baseName);
						default: null;
					}
				default: null;
			};
		}
		return null;
	}

	function requireEnumConstructor(typeName:String, type:IrType, constructor:Int, ?id:SymbolId):Int {
		var name = switch type {
			case Enum(valueSym): valueSym.name();
			default: throw new InternalError('IR value is not an enum');
		};
		if (name != typeName)
			throw new InternalError('IR enum constructor type mismatch');
		var byId = enumTypeIndicesById;
		var known = id != null && !id.isNone() && byId != null ? byId.exists(id) : enumTypeIndices.exists(name);
		if (!known)
			throw new InternalError('Unknown IR enum "$name"');
		if (constructor < 0)
			throw new InternalError('Invalid IR enum constructor $constructor');
		return constructor;
	}

	function requireObjectField(objectType:IrType, object:IrValueId, fieldSym:IrSymbol):Int {
		var typeName = switch objectType {
			case Obj(valueSym): valueSym.name();
			default: throw new InternalError('IR value ${(object : Int)} is not an object');
		};
		return requireObjectFieldByType(requireBody().valueSymbolId(object), typeName, fieldSym);
	}

	/**
	 * The field's index in the type this build publishes. A live patch keeps every field where the running module has it,
	 * moves none, and gives added ones reserved slots, so the index comes from the type, not from the field's position in
	 * the IR: the IR declares the field's owner, the type its slot.
	 */
	function requireObjectFieldByType(typeId:SymbolId, typeName:String, fieldSym:IrSymbol):Int {
		var name = fieldSym.name,
			fieldId = fieldSym.id,
			byField = fieldSlots.get(typeId),
			cached = byField == null ? null : byField.get(fieldId);
		if (cached != null) {
			var reqLog = requestLog;
			if (reqLog != null)
				reqLog.recordFieldSlot(cached.owner, name, cached.index);
			var keys = recordedKeys;
			if (keys != null)
				requestKeys.recordFieldSlot(cached.owner, name, cached.index, keys, recordedAnswers);
			return cached.index;
		}
		var owner = typeName, ownerId = typeId;
		while (true) {
			var descriptor = view.shapeById(ownerId);
			if (descriptor == null) {
				// An object only a function the program no longer has names: its fields are where the running module has them.
				var published:Null<{index:Int, owner:String}> = null;
				if (owner == typeName && publishedObjectType(typeName) != null)
					published = publishedFieldIndex(typeName, name);
				if (published != null) {
					if (byField == null) {
						byField = [];
						fieldSlots.set(typeId, byField);
					}
					byField.set(fieldId, published);
					var reqLog = requestLog;
					if (reqLog != null)
						reqLog.recordFieldSlot(published.owner, name, published.index);
					var keys = recordedKeys;
					if (keys != null)
						requestKeys.recordFieldSlot(published.owner, name, published.index, keys, recordedAnswers);
					return published.index;
				}
				throw new HlMissingEntity('Unknown IR object "$owner"');
			}
			if (view.field(ownerId, name) != null)
				break;
			if (descriptor.base == null)
				throw new HlMissingEntity('Unknown IR field "$typeName.$name"');
			owner = Std.string(descriptor.base);
			ownerId = SymbolTable.intern(owner);
		}
		var index = symbols.objectFieldIndex(owner, name);
		if (index == null)
			throw new InternalError('IR field "$owner.$name" has no slot in its HashLink type');
		var resolved:Int = index;
		if (byField == null) {
			byField = [];
			fieldSlots.set(typeId, byField);
		}
		byField.set(fieldId, {index: resolved, owner: owner});
		var reqLog = requestLog;
		if (reqLog != null)
			reqLog.recordFieldSlot(owner, name, resolved);
		var keys = recordedKeys;
		if (keys != null)
			requestKeys.recordFieldSlot(owner, name, resolved, keys, recordedAnswers);
		return resolved;
	}

	/**
	 * A live build reserves slots in every object a patch can add fields to: not value objects, which other objects hold
	 * inline, not objects natives lay out, and not closure environments, whose captures a patch cannot change.
	 */
	function reservedSlots(object:IrObject):Int {
		if (fieldReserve <= 0
			|| object.isValue
			|| object.nativeLayout != null
			|| object.name.startsWith(compiler.semantic.LambdaName.ENVIRONMENT_PREFIX)
			|| {
				var id = SymbolTable.known(object.name);
				!id.isNone() && nativeVisible.exists(id);
			})
				return 0;
		for (field in object.fields)
			if (field.nativeLayout != null)
				return 0;
		return fieldReserve;
	}

	/**
	 * The objects a native's arguments or result reach. HashLink checks a native's signature when it loads a module, and
	 * the signature spells out every field of an object it reaches, through bases, fields, nullables and functions
	 * (`append_type` in module.c), so reserved slots there would not match the library's declared signature.
	 */
	public static function nativeVisibleObjects(objects:Array<IrObject>,
			natives:Array<Array<IrNative>>):SymbolMap<Bool> {
		var byId = new SymbolMap<IrObject>(),
			visible = new SymbolMap<Bool>(),
			pending:Array<IrType> = [];
		for (object in objects)
			byId.set(SymbolTable.intern(object.name), object);
		for (group in natives)
			for (native in group) {
				for (argument in native.arguments)
					pending.push(argument);
				pending.push(native.result);
			}
		while (pending.length > 0) {
			var type = pending.pop();
			switch type {
				case Obj(id):
					var object = id.isNone() ? null : byId.get(id);
					while (object != null && !visible.exists(id)) {
						visible.set(id, true);
						for (field in object.fields)
							pending.push(field.type);
						var base = object.base;
						if (base == null)
							object = null;
						else {
							id = SymbolTable.known(base);
							object = id.isNone() ? null : byId.get(id);
						}
					}
				case Nullable(element):
					pending.push(element);
				case Function(arguments, result):
					for (argument in arguments)
						pending.push(argument);
					pending.push(result);
				default:
			}
		}
		return visible;
	}

	function objectFieldNativeLayout(objectType:IrType, object:IrValueId,
			name:String):Null<compiler.ir.Ir.IrScalarStorage> {
		var typeName = switch objectType {
			case Obj(valueSym): valueSym.name();
			default: return null;
		};
		return objectFieldNativeLayoutForType(typeName, name, requireBody().valueSymbolId(object));
	}

	function objectFieldNativeLayoutForType(typeName:String, name:String,
			?typeId:SymbolId):Null<compiler.ir.Ir.IrScalarStorage> {
		var id = typeId ?? SymbolTable.intern(typeName), descriptor = view.shapeById(id);
		if (descriptor == null)
			return null;
		var field = view.field(id, name);
		if (field != null)
			return compiler.ir.IrFieldStorage.scalar(field.type, field.nativeLayout);
		return descriptor.base == null ? null : objectFieldNativeLayoutForType(Std.string(descriptor.base), name);
	}

	/**
	 * Lowers a conversion from `sourceReg` (whose IR type is `sourceType`) to a `Dynamic` register `dstReg`.
	 * HashLink's JIT (`jit_emit.c`) lowers `OToDyn` on already-dynamic types (`hl_is_dynamic`) to a bare
	 * `STORE(dst, LOAD(src))` without emitting an `einstr`, leaving `current_block->start_pos == emit_pos - 1`; if that
	 * block then falls through to a forward-jump arrival point or `OLabel`, `split_block` refuses to split and merges
	 * predecessors directly into it, letting the `OToDyn` write clobber `dst` across every incoming edge. Emit `Move`
	 * (same `Dyn` register type) or `UnsafeCast` (other dynamic pointer types) instead, both of which emit a `MOV`
	 * `einstr` (coalesced by `jit_regs.c` when unneeded), while keeping `ToDyn` for types that require boxing.
	 */
	function emitToDyn(target:HlBodyBuilder, dstReg:Int, sourceReg:Int, sourceType:IrType,
			registerTypes:Array<Int>):Void {
		if (isDynamicHlSource(sourceType)) {
			if (registerTypes[dstReg] == registerTypes[sourceReg])
				target.emit(HlOp.Move, dstReg, sourceReg);
			else
				target.emit(HlOp.UnsafeCast, dstReg, sourceReg);
		} else
			target.emit(HlOp.ToDyn, dstReg, sourceReg);
	}

	function isDynamicHlSource(type:IrType):Bool
		return switch type {
			case Dyn, SharedRef, Virtual(_), Structure(_), Bytes, Array(_), Enum(_), Function(_, _), Nullable(_):
				true;
			case Obj(nameSym):
				var descriptor = view.shapeById(nameSym);
				descriptor == null || !descriptor.isValue;
			default:
				false;
		};

	/** The string literal defining `value`, or null. */
	inline function constStringOf(body:IrBody, value:IrValueId):Null<String> {
		var def = body.definingRow(value);
		return def >= 0 && body.opcode(def) == IrOpcode.ConstString ? body.string(def) : null;
	}

	/**
	 * Lowers `__string_equal` producing a `Bool` register: specializes against `ConstString` operands (skipping their
	 * null checks and loading their compile-time UTF-8 byte length as an immediate, with a zero-call fast path for `""`)
	 * and skips operand null checks when `IrNonNullFacts` proved both operands non-null.
	 */
	function lowerStringEqual(row:Int, output:IrValueId, functionName:String, registers:Array<Int>,
			registerTypes:Array<Int>, instructions:HlBodyBuilder,
			nonNull:compiler.ir.IrPassScratch.IrValueMarks):Void {
		var body = requireBody(),
			leftVal = body.operand(row, 0),
			rightVal = body.operand(row, 1),
			leftConst = constStringOf(body, leftVal),
			rightConst = constStringOf(body, rightVal),
			result = defineRegister(output, registers, registerTypes);
		if (leftConst != null && rightConst != null) {
			instructions.emit(HlOp.LoadBool, result, leftConst == rightConst ? 1 : 0);
			return;
		}
		var left = requireRegister(leftVal, registers),
			right = requireRegister(rightVal, registers),
			bothNonNull = nonNull.has(row);
		if (leftConst != null || rightConst != null) {
			var literal:String = leftConst != null ? leftConst : (rightConst != null ? rightConst : ""),
				varReg = leftConst != null ? right : left,
				byteLen = compiler.backend.hl.incremental.HlSymbolTable.utf8ByteLength(literal),
				varHeader = temporaryRegisterType(internRuntimeHeader(StringHeader), registerTypes),
				varLength = temporaryRegister(IrType.I32, registerTypes),
				done = freshLabel();
			if (byteLen == 0) {
				instructions.emit(HlOp.LoadBool, result, 0);
				if (!bothNonNull)
					instructions.emit(HlOp.JumpNull, varReg, done);
				instructions.emit(HlOp.UnsafeCast, varHeader, varReg);
				instructions.emit(HlOp.FieldGet, varLength, varHeader,
					compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
				instructions.emit(HlOp.JumpNotEqual, varLength, constantRegister(0, instructions, registerTypes), done);
				instructions.emit(HlOp.LoadBool, result, 1);
				instructions.emit(HlOp.Label, done);
				return;
			}
			var pointers = identityPointers(row, instructions, registers, registerTypes);
			instructions.emit(HlOp.LoadBool, result, 1);
			instructions.emit(HlOp.JumpEqual, pointers[0], pointers[1], done);
			instructions.emit(HlOp.LoadBool, result, 0);
			if (!bothNonNull)
				instructions.emit(HlOp.JumpNull, varReg, done);
			instructions.emit(HlOp.UnsafeCast, varHeader, varReg);
			instructions.emit(HlOp.FieldGet, varLength, varHeader,
				compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
			instructions.emit(HlOp.JumpNotEqual, varLength, constantRegister(byteLen, instructions, registerTypes),
				done);
			instructions.emit(HlOp.Call2, result, requireFunction(functionName), left, right);
			instructions.emit(HlOp.Label, done);
			return;
		}
		var pointers = identityPointers(row, instructions, registers, registerTypes),
			leftHeader = temporaryRegisterType(internRuntimeHeader(StringHeader), registerTypes),
			rightHeader = temporaryRegisterType(internRuntimeHeader(StringHeader), registerTypes),
			leftLength = temporaryRegister(IrType.I32, registerTypes),
			rightLength = temporaryRegister(IrType.I32, registerTypes),
			done = freshLabel();
		instructions.emit(HlOp.LoadBool, result, 1);
		instructions.emit(HlOp.JumpEqual, pointers[0], pointers[1], done);
		instructions.emit(HlOp.LoadBool, result, 0);
		if (!bothNonNull) {
			instructions.emit(HlOp.JumpNull, left, done);
			instructions.emit(HlOp.JumpNull, right, done);
		}
		instructions.emit(HlOp.UnsafeCast, leftHeader, left);
		instructions.emit(HlOp.UnsafeCast, rightHeader, right);
		instructions.emit(HlOp.FieldGet, leftLength, leftHeader,
			compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
		instructions.emit(HlOp.FieldGet, rightLength, rightHeader,
			compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
		instructions.emit(HlOp.JumpNotEqual, leftLength, rightLength, done);
		instructions.emit(HlOp.Call2, result, requireFunction(functionName), left, right);
		instructions.emit(HlOp.Label, done);
	}

	/**
	 * Lowers `__string_equal` fused directly into a `Branch(cond, yes, no)` terminator (`yes != no`), jumping straight
	 * to `yes`/`no` without materializing intermediate `LoadBool` values or a merge label.
	 */
	function lowerStringEqualBranch(row:Int, yes:Int, no:Int, fallsThroughTo:Int, registers:Array<Int>,
			registerTypes:Array<Int>, instructions:HlBodyBuilder,
			nonNull:compiler.ir.IrPassScratch.IrValueMarks):Void {
		var body = requireBody(),
			functionName = body.symbol(row).name,
			leftVal = body.operand(row, 0),
			rightVal = body.operand(row, 1),
			leftConst = constStringOf(body, leftVal),
			rightConst = constStringOf(body, rightVal);
		if (leftConst != null && rightConst != null) {
			// Keep both branch edges live in HL bytecode: emitting an unconditional Jump (or fall-through) here
			// would strand the untaken IR successor as unreachable bytecode without an arrival point, which
			// HashLink's SSA JIT merges into the preceding block and corrupts its register state.
			var result = defineRegister(body.output(row), registers, registerTypes);
			instructions.emit(HlOp.LoadBool, result, leftConst == rightConst ? 1 : 0);
			if (yes == fallsThroughTo) {
				instructions.emit(HlOp.JumpFalse, result, no);
			} else {
				instructions.emit(HlOp.JumpTrue, result, yes);
				if (no != fallsThroughTo)
					instructions.emit(HlOp.Jump, no);
			}
			return;
		}
		var left = requireRegister(leftVal, registers),
			right = requireRegister(rightVal, registers),
			bothNonNull = nonNull.has(row);
		if (leftConst != null || rightConst != null) {
			var literal:String = leftConst != null ? leftConst : (rightConst != null ? rightConst : ""),
				varReg = leftConst != null ? right : left,
				byteLen = compiler.backend.hl.incremental.HlSymbolTable.utf8ByteLength(literal),
				varHeader = temporaryRegisterType(internRuntimeHeader(StringHeader), registerTypes),
				varLength = temporaryRegister(IrType.I32, registerTypes);
			if (byteLen == 0) {
				if (!bothNonNull)
					instructions.emit(HlOp.JumpNull, varReg, no);
				instructions.emit(HlOp.UnsafeCast, varHeader, varReg);
				instructions.emit(HlOp.FieldGet, varLength, varHeader,
					compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
				var zero = constantRegister(0, instructions, registerTypes);
				if (yes == fallsThroughTo) {
					instructions.emit(HlOp.JumpNotEqual, varLength, zero, no);
				} else {
					instructions.emit(HlOp.JumpEqual, varLength, zero, yes);
					if (no != fallsThroughTo)
						instructions.emit(HlOp.Jump, no);
				}
				return;
			}
			var pointers = identityPointers(row, instructions, registers, registerTypes),
				result = defineRegister(body.output(row), registers, registerTypes);
			instructions.emit(HlOp.JumpEqual, pointers[0], pointers[1], yes);
			if (!bothNonNull)
				instructions.emit(HlOp.JumpNull, varReg, no);
			instructions.emit(HlOp.UnsafeCast, varHeader, varReg);
			instructions.emit(HlOp.FieldGet, varLength, varHeader,
				compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
			instructions.emit(HlOp.JumpNotEqual, varLength, constantRegister(byteLen, instructions, registerTypes), no);
			instructions.emit(HlOp.Call2, result, requireFunction(functionName), left, right);
			if (yes == fallsThroughTo) {
				instructions.emit(HlOp.JumpFalse, result, no);
			} else {
				instructions.emit(HlOp.JumpTrue, result, yes);
				if (no != fallsThroughTo)
					instructions.emit(HlOp.Jump, no);
			}
			return;
		}
		var pointers = identityPointers(row, instructions, registers, registerTypes),
			leftHeader = temporaryRegisterType(internRuntimeHeader(StringHeader), registerTypes),
			rightHeader = temporaryRegisterType(internRuntimeHeader(StringHeader), registerTypes),
			leftLength = temporaryRegister(IrType.I32, registerTypes),
			rightLength = temporaryRegister(IrType.I32, registerTypes),
			result = defineRegister(body.output(row), registers, registerTypes);
		instructions.emit(HlOp.JumpEqual, pointers[0], pointers[1], yes);
		if (!bothNonNull) {
			instructions.emit(HlOp.JumpNull, left, no);
			instructions.emit(HlOp.JumpNull, right, no);
		}
		instructions.emit(HlOp.UnsafeCast, leftHeader, left);
		instructions.emit(HlOp.UnsafeCast, rightHeader, right);
		instructions.emit(HlOp.FieldGet, leftLength, leftHeader,
			compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
		instructions.emit(HlOp.FieldGet, rightLength, rightHeader,
			compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
		instructions.emit(HlOp.JumpNotEqual, leftLength, rightLength, no);
		instructions.emit(HlOp.Call2, result, requireFunction(functionName), left, right);
		if (yes == fallsThroughTo) {
			instructions.emit(HlOp.JumpFalse, result, no);
		} else {
			instructions.emit(HlOp.JumpTrue, result, yes);
			if (no != fallsThroughTo)
				instructions.emit(HlOp.Jump, no);
		}
	}

	/**
	 * Whether field `fieldId` on `ownerId` (or an ancestor) is declared with a non-nullable value-object type, stored
	 * inline as `HlType.Packed` (`&owner->field`): reading it from a non-null owner can never produce null.
	 */
	function isPackedValueField(ownerId:SymbolId, fieldId:SymbolId, outId:SymbolId):Bool {
		var outShape = outId.isNone() ? null : view.shapeById(outId);
		if (outShape == null || !outShape.isValue)
			return false;
		var fieldName = fieldId.name(), current = ownerId;
		while (!current.isNone()) {
			var declared = view.field(current, fieldName);
			if (declared != null) {
				return switch declared.type {
					case Obj(valueId):
						var valueShape = valueId.isNone() ? null : view.shapeById(valueId);
						valueShape != null && valueShape.isValue;
					default:
						false;
				};
			}
			var shape = view.shapeById(current), base = shape == null ? null : shape.base;
			if (base == null)
				return false;
			current = SymbolTable.known(base);
		}
		return false;
	}

	/** Whether `name`, the type of `value`, is a value object: one other objects hold inline, not a reference. */
	function isValueObject(value:IrValueId, name:String):Bool {
		var descriptor = view.shapeById(requireBody().valueSymbolId(value));
		return descriptor != null && descriptor.isValue;
	}

	/** The implementing function of `name` when `value` is an instance of a value class, whose methods are not virtual. */
	function valueMethodFunction(valueType:IrType, object:IrValueId, name:String):Null<String> {
		if (!valueType.match(Obj(_)))
			return null;
		var descriptor = view.shapeById(requireBody().valueSymbolId(object));
		if (descriptor == null || !descriptor.isValue)
			return null;
		for (method in descriptor.methods)
			if (method.name == name)
				return method.functionName.name;
		return null;
	}

	/**
	 * The implementing function of `name` on `value`'s object type when the published prototype has no slot for it: a
	 * method a live patch added. The patch planner lets one in only when nothing overrides it and it overrides nothing, so
	 * a direct call reaches the method every receiver has.
	 */
	function addedMethodFunction(valueType:IrType, name:String):Null<String> {
		var typeName = switch valueType {
			case Obj(objectSym): objectSym.name();
			default: return null;
		};
		var slots = symbols.objectMethodSlots(typeName), reqLog = requestLog;
		if (reqLog != null)
			reqLog.recordMethodSlotKnown(typeName, name, HlRemap.methodSlotAnswer(symbols, typeName, name));
		var keys = recordedKeys;
		if (keys != null)
			requestKeys.recordMethodSlotKnown(typeName, name, HlRemap.methodSlotAnswer(symbols, typeName, name), keys,
				recordedAnswers);
		var nameId = SymbolTable.known(name);
		if (slots == null || (!nameId.isNone() && slots.exists(nameId)))
			return null;
		var owner:Null<String> = typeName;
		while (owner != null) {
			var descriptor = view.shape(owner);
			if (descriptor == null)
				return null;
			for (method in descriptor.methods)
				if (method.name == name)
					return method.functionName.name;
			owner = descriptor.base == null ? null : Std.string(descriptor.base);
		}
		return null;
	}

	function requireObjectMethod(valueType:IrType, value:IrValueId, name:String):Int {
		var typeName = switch valueType {
			case Obj(valueSym): valueSym.name();
			case Virtual(interfaceSym):
				throw new InternalError('The interface call ${interfaceSym.name()}.$name reached HashLink: it calls its dispatch entry (IrInterfaceDispatch)');
			default: throw new InternalError('IR value ${(value : Int)} is not an object');
		};
		var slot = symbols.requireObjectMethodIndex(typeName, name), reqLog = requestLog;
		if (reqLog != null)
			reqLog.recordMethodSlot(typeName, name, slot);
		var keys = recordedKeys;
		if (keys != null)
			requestKeys.recordMethodSlot(typeName, name, slot, keys, recordedAnswers);
		return slot;
	}

	/**
	 * Every interface `object` implements, directly or through interface bases, that its base class does not already provide: what its
	 * type lists for the runtime's reflective test (`hx_implements` walks the bases for theirs).
	 */
	function implementedInterfaces(object:IrObject):Array<String> {
		var inherited = new SymbolMap<Bool>();
		var baseName = object.base == null ? "" : Std.string(object.base);
		while (!baseName.isEmpty() && view.hasObject(baseName)) {
			var base = view.object(baseName);
			if (base == null)
				break;
			for (name in closeInterfaces(base.interfaces))
				inherited.set(SymbolTable.intern(name), true);
			baseName = base.base == null ? "" : Std.string(base.base);
		}
		return [
			for (name in closeInterfaces(object.interfaces))
				if (!inherited.exists(SymbolTable.intern(name))) name
		];
	}

	function closeInterfaces(names:Array<String>):Array<String> {
		var result:Array<String> = [], seen = new SymbolMap<Bool>();
		function visit(name:String):Void {
			var id = SymbolTable.intern(name);
			if (seen.exists(id))
				return;
			seen.set(id, true);
			result.push(name);
			var bases = interfaceBases.get(name);
			if (bases != null)
				for (base in bases)
					visit(base);
		}
		for (name in names)
			visit(name);
		return result;
	}

	/** Records `request` of the function being lowered, when lowering records them. */
	function record(request:HlSymbolRequest):Void {
		var keys = recordedKeys;
		if (keys != null)
			requestKeys.record(request, keys, recordedAnswers);
	}

	function addFunctionName(name:String, index:Int):Void {
		if (functionIndices.exists(name))
			throw new InternalError('Duplicate IR function "$name"');
		functionIndices.set(name, index);
	}

	function requireFunction(name:String):Int {
		var index = functionIndices.get(name);
		if (index == null)
			throw new InternalError('Unknown IR function "$name"');
		var reqLog = requestLog;
		if (reqLog != null)
			reqLog.recordFunctionRef(name, index);
		var keys = recordedKeys;
		if (keys != null)
			requestKeys.recordFunctionRef(name, index, keys, recordedAnswers);
		return index;
	}

	/** Fast `IrSymbol.id` lookup of a function index (zero string hashing when `functionIndicesBySymbolId` is populated). */
	function requireFunctionBySymbol(sym:IrSymbol):Int {
		var byId = functionIndicesBySymbolId;
		var index = byId != null ? byId.get(sym.id) : functionIndices.get(sym.name);
		if (index == null)
			index = functionIndices.get(sym.name);
		if (index == null)
			throw new InternalError('Unknown IR function "${sym.name}"');
		var reqLog = requestLog;
		if (reqLog != null)
			reqLog.recordFunctionRef(sym.name, index);
		var keys = recordedKeys;
		if (keys != null)
			requestKeys.recordFunctionRef(sym.name, index, keys, recordedAnswers);
		return index;
	}
}

/** The call an element's check makes when it fails: the row checked, the native it calls and the register for what that gives. */
private typedef ElementFailure = {
	final label:Int;
	final row:Int;
	final native:Int;
	final result:Int;
}

/** A value array as raw memory (null for a header that is no value array's) and its stride in bytes. */
private typedef ValueArrayView = {
	final array:Int;
	final strideBytes:Int;
}
