package compiler.backend.hl.lower;

import std.time.Clock;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrSymbol;
import compiler.core.InternalError;
import compiler.backend.hl.lower.HlLoweringDecisions.ValueArrayAccessSymbols;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.backend.hl.HlCode;
import compiler.backend.hl.HlBody;
import compiler.backend.hl.HlFunction;
import compiler.backend.hl.HlFunction.HlDebugLocation;
import compiler.backend.hl.incremental.HlSymbolTable;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrCNative;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.IrVerifier;
import compiler.backend.hl.incremental.HlSymbolRequest;
import compiler.backend.hl.incremental.HlSymbolRequest.HlRemap;
import compiler.core.AllocationMeter;
import compiler.core.AllocationMeter.PhaseAllocation;
import compiler.backend.hl.lower.HlLowerOverlay.HlWorkerFactLog;
import compiler.backend.hl.lower.HlLowerOverlay.HlWorkerRequestLog;
import compiler.backend.hl.lower.HlArrayLower.ElementFailure;
import compiler.backend.hl.lower.HlArrayLower.ValueArrayView;
import runtime.ValueText;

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

/**
 * Lowers verified SSA IR into indexed HashLink types, registers, and opcodes.
 *
 * This class holds the state of one lowering, the program's or one worker's, and its entry points. The steps are static
 * functions of the other `Hl*Lower` modules, which take the lowering they work on as `lower`.
 */
@:allow(compiler.backend.hl.lower)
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
	 * When true, only declarations/types/globals/natives/function-slot skeletons are lowered; bytecode bodies, register
	 * allocation, debug sections, and relocations are skipped (used by the C backend, which lowers directly from IR).
	 */
	final layoutOnly:Bool;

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

	/** Runtime natives inlined directly in `lowerCall` (`__bytes_held`, `__array_get_any`, `__reflect_field`), by name symbol id. */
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
			?programChange:compiler.ir.pipeline.IrFunctionStages.ProgramChange,
			layoutOnly:Bool = false):MeasuredHlCode {
		var startedAt = Clock.unixTime() * 1000.0;
		var allocationAtStart = AllocationMeter.sample();
		var affected = regenerated;
		var cacheEmpty = published == null || !published.entries.iterator().hasNext();
		// A build's final IR is verified where it is made (`IrPipeline.target`), once, whatever the backend, and so are the adapters
		// the assembler makes for retired slots (`HlModuleAssembler.moveChangedSignatures`).
		if (!irVerified && !layoutOnly)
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
		var verifiedAt = Clock.unixTime() * 1000.0,
			allocationAfterVerification = AllocationMeter.sample(),
			relocatable = !trustCache && !layoutOnly && (queries != null || checkReuse),
			lowerer = new HlLower(program, symbols, indices, affected, runtimeNatives, fieldReserve,
				developmentMetadata, published, trustCache, frozen, checkReuse, sources, relocatable,
				liveChain, queries, previousTables, !layoutOnly, null, manifestInputs, false, false, layoutOnly);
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
			relocatableWorker:Bool = false, recordFacts:Bool = false, layoutOnly:Bool = false) {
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
		this.layoutOnly = isWorker ? false : layoutOnly;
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
			? HlNativeLower.discoverRuntimeNatives(program) : preparedRuntimeNatives.copy();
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
		for (native in HlNativeLower.discoverCNatives(program))
			cCallNatives.push(native);
		HlProgramLower.lowerProgramWithNatives(this, program, runtimeNatives);
		return code;
	}

	/** What a function's code names is what its requests answer in the tables it was lowered into. */
	function verifyAnswers(entry:compiler.backend.hl.incremental.HlLoweredFunction):Void {
		var current = answers;
		if (current == null)
			throw new InternalError("HashLink lowering: checking answers without them");
		var made = entry.requests, count = made.length;
		for (index in 0...count)
			if (current.answer(made.key(index)) != made.answer(index, count))
				throw new InternalError('--check-reuse: ${entry.name} recorded request ${ValueText.of(requestKeys.request(made.key(index)))} with answer ${made.answer(index, count)}, the tables answer ${current.answer(made.key(index))}');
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
			fresh = HlFunctionLower.lowerFunction(this, loweringBody(fn), fn.symbol.symbolId())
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

	/** Whether the function being lowered has a try. */
	var hasTry = false;

	/** The failures of the element checks lowered so far in the function (`requireElement`). */
	final elementFailures:Array<ElementFailure> = [];

	/** The row a lowering error was raised in, with its opcode and output type, as text to put after the function's name. */
	function failingRow():String {
		var current = body, row = loweringRow;
		loweringRow = -1;
		if (current == null || row < 0)
			return "";
		var output = current.output(row);
		return ' at row $row (${current.opcode(row).name()}${output.exists() ? " -> " + current.valueType(output) : ""})';
	}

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

	/** The comparison `lowerRow` made of the row that ends its block and feeds its branch, and whether it compares floats. */
	var fusedPendingOp = -1;

	var fusedPendingA = 0;
	var fusedPendingB = 0;
	var fusedPendingFloat = false;

	/** `SafeCast` rows already fused into a preceding constant-name `__reflect_field` (`ODynGet`). */
	final fusedDynGetCasts:Array<Int> = [];

	/** A register for a value of type `type` that no IR value has, in the function being lowered (`allocateRegister`). */
	function allocateTemporary(type:IrType):Int
		return HlSymbolLower.temporaryRegister(this, type, scratch.registerTypes);

	static final generatedDebugLocation:HlDebugLocation = HlDebugLocation.inFile("<generated>", 1, 1, 1, 1, -1, -1, 1);

	// The position the last location was made from, and that location: consecutive instructions mostly share their source.
	var lastPosition = -1;
	var lastLocation = generatedDebugLocation;

	/** Whether the function being lowered has folded pointer offsets, and the base register `memoryAddress` gave last. */
	var hasFoldedAddresses = false;

	var memoryBase = 0;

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

	/** Records `request` of the function being lowered, when lowering records them. */
	function record(request:HlSymbolRequest):Void {
		var keys = recordedKeys;
		if (keys != null)
			requestKeys.record(request, keys, recordedAnswers);
	}
}
