package compiler.ir.passes;

import compiler.core.ErrorStream;
import compiler.core.HostEnv;
import compiler.core.InternalError;
import compiler.ir.analysis.IrEffectQueries;
import compiler.ir.analysis.IrEffectQueries.IrHeldEffect;
import compiler.ir.analysis.IrFunctionEffects.IrCalleeEffects;
import compiler.ir.analysis.IrLoopBounds;
import compiler.ir.analysis.IrLoopBounds.IrLoopBoundsTables;
import compiler.ir.analysis.IrLoopForest;
import compiler.ir.analysis.IrNonNullFacts;
import compiler.ir.IrBodyGraph;
import compiler.ir.Ir;
import compiler.core.RuntimeNativeFlags;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrPassScratch.IrValueMarks;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;

/**
 * Sound intra-procedural Loop-Invariant Code Motion (LICM).
 *
 * Hoists provably loop-invariant, non-trapping instructions out of natural loops into a strict
 * single preheader block (the unique outside-loop predecessor of the loop header, dominating the
 * header and terminating with an unconditional `Jump` to the header).
 *
 * Soundness invariants:
 * 1. Functions with exception handlers (`graph.hasTry`) are skipped completely.
 * 2. Loops without a strict single `Jump` preheader are skipped (no CFG edits, no speculative
 *    execution on non-loop paths).
 * 3. Only guaranteed non-trapping pure instructions (numeric `Add`/`Sub`/`Mul`, safe constant-divisor
 *    `Div`/`Mod`/`UnsignedDiv`/`UnsignedMod` and float `Div`/`Mod`, bitwise, shifts, non-branch-fused
 *    pure comparisons and `ExactTypeTest`, non-throwing numeric conversions, `Upcast`, plus
 *    zero-operand constants like `Const*`/`TypeValue`/`TypeDescriptor`/`StaticDataAddress`/`StaticClosure`
 *    hoisted on demand when used by a hoisted instruction), immutable reads of an object's header (`EnumIndex`/`EnumField`,
 *    and `ClassId`, which every backend reads through its operand, so it traps on null like them),
 *    pure runtime calls (`__bytes_length`/`__string_equal`/scalar math), `ArraySize`,
 *    `FieldGet`, and `GlobalGet` are eligible. Potentially-trapping divisions, `FloatToInt`, `SafeCast`,
 *    `ExactCast`, `ToDyn`, `ToVirtual`, and all other calls/allocations are never hoisted.
 * 4. `ArraySize(arr)` is hoisted only when `arr` is loop-invariant, nothing in the loop can resize
 *    any array (no calls other than whitelisted length-preserving runtime helpers, no unchecked `ArraySet`),
 *    and either `arr` is provably non-null at the preheader or the `ArraySize` executes unconditionally on
 *    entering the loop (`runsOnEntry`) before any trapping or side-effecting instruction.
 * 5. `FieldGet(obj, f)` is hoisted only when `obj` is loop-invariant, neither `obj` nor the output
 *    is an inline value object, `f` is not the receiver-check pseudo-field, nothing in the loop
 *    can write field `f` (no `FieldSet` of `f`, no non-whitelisted calls, no `MemoryStore`, no unknown writes),
 *    and either `obj` is provably non-null at the preheader or the `FieldGet` executes
 *    unconditionally on entering the loop before any trapping or side-effecting instruction.
 * 6. `GlobalGet(g)` is hoisted only when nothing in the loop can write global `g` (no `GlobalSet` of `g`,
 *    no unknown writes/calls, and if the output is an object type, no `FieldSet` in the loop).
 * 7. `__bytes_held(bytes, end)`, which answers null rather than trap, is hoisted only when nothing in the loop can give the
 *    memory back (`IrEffectQueries.heldEffect`): a call not known better may. What throws on a null answer stays in the loop.
 *    Where something may collect, it is hoisted only if the answer is compared to null and never read through: the pointer
 *    does not keep the memory's owner, whose finalizer frees it.
 *
 * In 4 to 7, a call of a function of the program does what its summary says (`IrFunctionEffects`), when there is one: a helper
 * that resizes and writes nothing keeps lengths and fields as a whitelisted runtime call does. The call itself is never hoisted.
 */
@:allow(compiler.ir.passes.IrBodyLicm)
@:allow(compiler.ir.passes.cleanup.IrPostInlineCleanup)
class IrLicm extends IrFunctionPass {
	public static inline final STAGE = "licm";
	public static inline final DEFAULT_FLOAT_LOAD_BUDGET = IrBodyLicm.FLOAT_LOAD_BUDGET;

	static inline final OBJECT_IS_VALUE = 0;
	static inline final METHOD_RECEIVER = 1;

	@:processWide("per-thread IrBodyLicm scratch for parallel IR stages")
	static final threadWorker = new std.thread.ThreadLocal<Null<IrBodyLicm>>();

	static function worker():IrBodyLicm {
		var current = threadWorker.value;
		if (current == null) {
			current = new IrBodyLicm();
			threadWorker.value = current;
		}
		return current;
	}

	/** Releases the calling thread's cached LICM scratch buffers. */
	public static function releaseThreadScratch():Void
		threadWorker.value = null;

	/** Pipeline stage factory (`IrPipeline.target`). */
	public static function stage(program:IrProgram, context:IrPipelineContext):IrFunctionPass {
		var objects = context.scalarObjects;
		if (objects == null)
			objects = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		var stats = HostEnv.variable("HAXEON_IR_LICM_STATS");
		var statsEnabled = stats != null && !stats.isEmpty() && stats != "0";
		return new IrLicm(objects, context.passScratch, context.stageMemos, context.stageMemos == null, statsEnabled,
			program, context.capabilities.floatLoadHoistBudget);
	}

	/** Runs LICM on `body` in place. Returns the number of hoisted instructions. */
	public static function runBody(body:IrBody, ?objects:IrObjectTable, ?scratch:IrPassScratch,
			floatLoadBudget:Int = DEFAULT_FLOAT_LOAD_BUDGET):Int {
		var localScratch = scratch != null ? scratch : IrPassScratch.worker();
		var engine = worker();
		var count = engine.analyze(body, localScratch.bodyGraph, objects, null, false, floatLoadBudget);
		if (count == 0) {
			engine.releaseLargeBuffers();
			return 0;
		}
		engine.applyMoves(body, localScratch.bodyGraph);
		engine.releaseLargeBuffers();
		return count;
	}

	/** Rewrites `fn` if any loop-invariant instructions can be hoisted; returns `fn` unchanged otherwise. */
	public static function rewriteBody(fn:IrFunction, scratch:IrPassScratch, ?objects:IrObjectTable,
			?callees:IrCalleeEffects, floatLoadBudget:Int = DEFAULT_FLOAT_LOAD_BUDGET):IrFunction {
		var body = fn.encodedBody();
		if (body.blockCount() <= 1 || !body.mayContain(IrOpcode.Jump))
			return fn;
		var engine = worker();
		var count = engine.analyze(body, scratch.bodyGraph, objects, callees, false, floatLoadBudget);
		if (count == 0) {
			engine.releaseLargeBuffers();
			return fn;
		}
		var edit = IrBodyEdit.open(body, scratch.bodyBuilder);
		var edited = edit.acquire(scratch.bodyBuilder);
		if (edited != body && body.edited)
			engine.analyze(edited, scratch.bodyGraph, objects, callees, false, floatLoadBudget);
		engine.applyMoves(edited, scratch.bodyGraph);
		engine.releaseLargeBuffers();
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take(), fn);
	}

	final objects:Null<IrObjectTable>;
	final scratch:IrPassScratch;
	final memos:Null<IrStageMemos>;
	final parallelTransform:Bool;
	final statsEnabled:Bool;
	final program:Null<IrProgram>;
	final floatLoadBudget:Int;

	var hoistedPure = 0;
	var hoistedArraySize = 0;
	var hoistedFieldGet = 0;
	var hoistedFunctions = 0;

	public function new(objects:Null<IrObjectTable>, scratch:IrPassScratch, ?memos:IrStageMemos,
			parallelTransform:Bool = false, statsEnabled:Bool = false, ?program:IrProgram,
			floatLoadBudget:Int = DEFAULT_FLOAT_LOAD_BUDGET) {
		this.objects = objects;
		this.scratch = scratch;
		this.memos = memos;
		this.parallelTransform = parallelTransform;
		this.statsEnabled = statsEnabled;
		this.program = program;
		this.floatLoadBudget = floatLoadBudget;
	}

	override public function parallel():Bool
		return parallelTransform && !statsEnabled;

	override public function hasSummary():Bool
		return false;

	override public function hasPrepare():Bool
		return false;

	override public function usesParallelIndex():Bool
		return false;

	override public function makesRequests():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {}

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool {
		var p = program;
		return p != null && stage.sameObjects(p.objects);
	}

	override public function fact(kind:Int, key:String):Int {
		var table = objects;
		if (table == null)
			return 0;
		return switch kind {
			case OBJECT_IS_VALUE:
				evalObjectIsValue(table, key);
			case METHOD_RECEIVER:
				evalMethodReceiver(table, key);
			default:
				0;
		};
	}

	/** What `mayWrite` has the writes it answers for itself added to, so nothing is. */
	@:processWide("never written")
	static final NOTHING_NAMED:Array<Int> = [];

	/** Whether `row` may write a field, a global or raw memory; a call, by the names known alone. */
	public static function mayWrite(body:IrBody, row:Int):Bool
		return switch body.opcode(row) {
			case IrOpcode.FieldSet, IrOpcode.GlobalSet: true;
			// An array of value objects holds their fields, and which objects are values is not known here.
			case IrOpcode.ArraySet if (body.valueType(body.operand(row, 2)).match(Obj(_) | Nullable(Obj(_)))): true;
			default: IrBodyLicm.recordFieldEffect(body, row, null, NOTHING_NAMED, NOTHING_NAMED, null);
		};

	static function evalObjectIsValue(table:IrObjectTable, key:String):Int {
		var obj = table.get(key);
		return obj == null ? 0 : (obj.isValue ? 1 : 2);
	}

	static function evalMethodReceiver(table:IrObjectTable, key:String):Int {
		var parts = key.splitOnce("\n");
		if (parts == null)
			return 0;
		var obj = table.get(parts.before);
		if (obj == null || obj.isValue)
			return 0;
		return IrObjectTable.hasReceiver(obj, parts.after) ? 1 : 0;
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		var body = fn.encodedBody();
		if (body.blockCount() <= 1 || !body.mayContain(IrOpcode.Jump))
			return fn;
		var localScratch = parallel() ? IrPassScratch.worker() : scratch;
		var engine = worker();
		if (memos != null && objects != null
			&& (body.mayContain(IrOpcode.FieldGet) || body.mayContain(IrOpcode.FieldSet)
			|| body.mayContain(IrOpcode.ArraySet)))
			recordObjectFacts(body, reader);
		var count = engine.analyze(body, localScratch.bodyGraph, objects, null, false, floatLoadBudget);
		if (count == 0) {
			engine.releaseLargeBuffers();
			return fn;
		}
		var edit = IrBodyEdit.open(body, localScratch.bodyBuilder);
		var edited = edit.acquire(localScratch.bodyBuilder);
		if (edited != body && body.edited)
			engine.analyze(edited, localScratch.bodyGraph, objects, null, false, floatLoadBudget);
		engine.applyMoves(edited, localScratch.bodyGraph);
		engine.releaseLargeBuffers();
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		if (statsEnabled) {
			hoistedPure += engine.lastPure;
			hoistedArraySize += engine.lastArraySize;
			hoistedFieldGet += engine.lastFieldGet;
			hoistedFunctions++;
		}
		return IrFunction.ofOwnedBody(edit.take(), fn);
	}

	static function recordObjectFacts(body:IrBody, reader:IrFactReader, objectIsValueKind:Int = OBJECT_IS_VALUE,
			methodReceiverKind:Int = METHOD_RECEIVER):Void {
		var receiverClass = IrNonNullFacts.receiverClass(body);
		if (receiverClass != null)
			reader.read(methodReceiverKind, receiverClass + "\n" + body.name);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.FieldGet:
						switch body.valueType(body.operand(row, 0)) {
							case Obj(nameSym): var name = nameSym.name();
								reader.read(objectIsValueKind, name);
							default:
						}
						var out = body.output(row);
						if (out.exists()) {
							switch body.valueType(out) {
								case Obj(nameSym): var name = nameSym.name();
									reader.read(objectIsValueKind, name);
								default:
							}
						}
					case IrOpcode.FieldSet:
						switch body.valueType(body.operand(row, 0)) {
							case Obj(nameSym): var name = nameSym.name();
								reader.read(objectIsValueKind, name);
							default:
						}
						switch body.valueType(body.operand(row, 1)) {
							case Obj(nameSym): var name = nameSym.name();
								reader.read(objectIsValueKind, name);
							default:
						}
					case IrOpcode.ArraySet:
						switch body.valueType(body.operand(row, 2)) {
							case Obj(nameSym): var name = nameSym.name();
								reader.read(objectIsValueKind, name);
							default:
						}
					default:
				}
				row = body.nextRow(row);
			}
		}
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		throw new InternalError("LICM asks for no helper");

	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		if (statsEnabled) {
			var total = hoistedPure + hoistedArraySize + hoistedFieldGet;
			ErrorStream.write('IR_LICM total=$total pure=$hoistedPure array_size=$hoistedArraySize field_get=$hoistedFieldGet functions=$hoistedFunctions\n');
		}
		return functions;
	}
}

/**
 * Per-thread reusable analysis & rewrite engine for `IrLicm`.
 * Performs a read-only analysis over `IrBody` first so functions with no hoistable instructions
 * never allocate or thaw a copy of the body.
 */
@:allow(compiler.ir.passes.IrLicm)
@:allow(compiler.ir.passes.cleanup.IrPostInlineCleanup)
class IrBodyLicm {
	static inline final KIND_NONE = 0;
	static inline final KIND_PURE = 1;
	static inline final KIND_ARRAY_SIZE = 2;
	static inline final KIND_FIELD_GET = 3;
	static inline final MAX_RETAINED_LEN = 2048;

	var rpoRank:Array<Int> = [];
	var origBlockIdx:Array<Int> = [];
	var currentBlock:Array<Int> = [];
	var hoistedKind:Array<Int> = [];
	var loopBlocks:Array<Int> = [];
	var writtenFields:Array<Int> = [];
	var writtenGlobals:Array<Int> = [];
	var dirtyPreheaderMark:Array<Int> = [];
	var moveRow:Array<Int> = [];
	var moveDest:Array<Int> = [];
	final checkFieldSymbol:Int;

	// Estimate register pressure at the loop header. Eight is the number of general
	// scratch registers available to the SysV x64 JIT (leave saved registers for
	// temporaries and values that must survive calls); keep a symmetric budget for
	// floating-point values, and avoid hoisting cheap float loads across loops that
	// execute a call (all XMM registers are caller-saved on SysV x64, so a hoisted
	// float field load trades `[obj + off]` for a preheader spill and per-iteration
	// stack reload while inflating registers and Wasm-GC locals).
	static inline final INTEGER_LIVE_BUDGET = 8;
	static inline final FLOAT_LIVE_BUDGET = 8;
	// A float load is cheap to repeat, so it stops earlier and leaves registers to the loop body's temporaries: past this the
	// x86-64 JIT spills the values the loop carries (nbody's velocities), which costs more than the loads did. Measured on
	// nbody, x86-64: 7 or 8 costs the JIT about 11% more cycles, and AOT runs the same either way.
	static inline final FLOAT_LOAD_BUDGET = 6;
	static inline final REF_TO_DYN_BUDGET = 4;
	var floatLoadBudget = FLOAT_LOAD_BUDGET;
	var seen = new IrValueMarks();
	var reads:Array<Int> = [];
	var liveInts = 0;
	var liveFloats = 0;
	var hoistedRefToDyn = 0;
	var loopCalls = 0;

	/** The most any instruction of the loop may do to memory `__bytes_held` answered for; -1 until one is asked about. */
	var loopHeldEffect = -1;
	var products:Array<Int> = [];
	final loopTables = new IrLoopBoundsTables([]);

	/** What the functions the analyzed body calls do; null where only the calls known by name are. */
	var callees:Null<IrCalleeEffects> = null;

	var dirtyStamp = 0;

	public var lastPure = 0;
	public var lastArraySize = 0;
	public var lastFieldGet = 0;

	public function new() {
		this.checkFieldSymbol = IrSymbol.of(IrSymbol.CHECK_FIELD).id;
	}

	public function releaseLargeBuffers():Void {
		callees = null;
		if (products.length > MAX_RETAINED_LEN)
			products = [];
		if (reads.length > MAX_RETAINED_LEN) {
			reads = [];
			seen = new IrValueMarks();
		}
		if (origBlockIdx.length > MAX_RETAINED_LEN)
			origBlockIdx = [];
		if (currentBlock.length > MAX_RETAINED_LEN)
			currentBlock = [];
		if (hoistedKind.length > MAX_RETAINED_LEN)
			hoistedKind = [];
		if (rpoRank.length > MAX_RETAINED_LEN)
			rpoRank = [];
		if (dirtyPreheaderMark.length > MAX_RETAINED_LEN) {
			dirtyPreheaderMark = [];
			dirtyStamp = 0;
		}
		if (moveRow.length > MAX_RETAINED_LEN) {
			moveRow = [];
			moveDest = [];
		}
	}

	/**
	 * Read-only analysis of `body`. Populates `moveRow` / `moveDest` / `currentBlock`
	 * with rows to hoist, and returns the total number of hoisted rows. With `graphReady`, `graph` is the body's already.
	 */
	public function analyze(body:IrBody, graph:IrBodyGraph, objects:Null<IrObjectTable>,
			?callees:IrCalleeEffects, graphReady:Bool = false,
			floatLoadBudget:Int = FLOAT_LOAD_BUDGET):Int {
		this.callees = callees;
		this.floatLoadBudget = floatLoadBudget;
		lastPure = 0;
		lastArraySize = 0;
		lastFieldGet = 0;
		moveRow.truncate(0);
		moveDest.truncate(0);

		if (body.blockCount() <= 1 || !body.mayContain(IrOpcode.Jump))
			return 0;

		if (!graphReady)
			graph.reset(body);
		// Conservative on exception handlers: exceptional edges can bypass normal dominance.
		if (graph.hasTry)
			return 0;

		// Fast DAG pre-check: if no edge goes to an earlier-or-equal RPO block, there are zero loops.
		var maxBlockId = 0;
		for (id in graph.order)
			if (id >= maxBlockId)
				maxBlockId = id + 1;
		IrPassScratch.filledInts(rpoRank, maxBlockId, -1);
		for (i in 0...graph.order.length)
			rpoRank[graph.order[i]] = i;

		var hasBackEdge = false;
		for (i in 0...graph.order.length) {
			var from = graph.order[i];
			for (s in 0...graph.successorCount(from)) {
				var to = graph.successor(from, s);
				if (rpoRank[to] <= i) {
					hasBackEdge = true;
					break;
				}
			}
			if (hasBackEdge)
				break;
		}
		if (!hasBackEdge)
			return 0;

		var loops = graph.loopForest();
		if (loops.count() == 0)
			return 0;

		// Prepare per-row and per-block scratch tables.
		if (reads.length < body.valueLimit())
			reads.resize(body.valueLimit());
		var rowLimit = body.rowLimit();
		IrPassScratch.filledInts(origBlockIdx, rowLimit, -1);
		IrPassScratch.filledInts(currentBlock, rowLimit, -1);
		IrPassScratch.filledInts(hoistedKind, rowLimit, KIND_NONE);
		for (block in 0...body.blockCount()) {
			var id = body.blockId(block);
			var row = body.firstRow(block);
			while (row >= 0) {
				origBlockIdx[row] = block;
				currentBlock[row] = id;
				row = body.nextRow(row);
			}
		}

		dirtyStamp++;
		if (dirtyPreheaderMark.length < maxBlockId)
			IrPassScratch.filledInts(dirtyPreheaderMark, maxBlockId, 0);

		var receiverClass = IrNonNullFacts.receiverClass(body);
		var isReceiver = receiverClass != null && objects != null
			&& IrNonNullFacts.isMethodReceiver(body, objects.get(receiverClass));
		var entryId = body.blockId(0);

		// Process loops innermost to outermost so values hoisted to an inner preheader
		// can cascade into an enclosing outer loop's preheader.
		var bounds = new IrLoopBounds(loopTables, body, graph, loops);
		var loopIdx = loops.count() - 1;
		while (loopIdx >= 0) {
			if (!bounds.atMostOneIteration(loopIdx))
				processLoop(body, graph, loops, loopIdx, entryId, objects, isReceiver);
			loopIdx--;
		}

		return lastPure + lastArraySize + lastFieldGet;
	}

	/** Applies all recorded hoists to `edited` (which shares row indices with the analyzed body). */
	public function applyMoves(edited:IrBody, graph:IrBodyGraph):Void {
		for (k in 0...moveRow.length) {
			var row = moveRow[k];
			var destId = moveDest[k];
			if (currentBlock[row] == destId) {
				var destIdx = graph.indexOf(destId);
				var destTerm = edited.terminatorRow(destIdx);
				edited.removeRow(origBlockIdx[row], row);
				edited.linkBefore(destIdx, destTerm, row);
			}
		}
	}

	function processLoop(body:IrBody, graph:IrBodyGraph, loops:IrLoopForest, loop:Int, entryId:Int,
			objects:Null<IrObjectTable>, isReceiver:Bool):Void {
		var header = loops.header(loop);
		if (header == entryId)
			return;

		// Require a strict single preheader: unique reachable outside-loop predecessor of `header`
		// that dominates `header` and terminates with an unconditional `Jump(header)`.
		var preheader = -1;
		var outsideCount = 0;
		for (i in 0...graph.predecessorCount(header)) {
			var pred = graph.predecessor(header, i);
			if (!graph.isReachable(pred))
				continue;
			if (!loops.contains(loop, pred)) {
				outsideCount++;
				if (outsideCount > 1)
					return;
				preheader = pred;
			}
		}
		if (outsideCount != 1 || preheader < 0 || !graph.dominates(preheader, header))
			return;

		var preheaderTerm = body.terminatorRow(graph.indexOf(preheader));
		if (preheaderTerm < 0 || body.opcode(preheaderTerm) != IrOpcode.Jump
			|| body.aux(preheaderTerm) != header)
			return;

		// Collect blocks in this loop in RPO order.
		loopBlocks.truncate(0);
		for (id in graph.order)
			if (loops.contains(loop, id))
				loopBlocks.push(id);

		products.truncate(0);
		seen.clear();
		liveInts = 0;
		liveFloats = 0;
		hoistedRefToDyn = 0;
		loopCalls = 0;
		loopHeldEffect = -1;
		// Summarize loop memory effects across all rows currently in the loop.
		var arraysStable = true;
		var hasUnknownFieldWrite = false;
		// A callee is asked about only where a load could move for its answer.
		var lengthCallees = body.mayContain(IrOpcode.ArraySize) ? callees : null,
			fieldCallees = body.mayContain(IrOpcode.FieldGet) || body.mayContain(IrOpcode.GlobalGet) ? callees : null;
		writtenFields.truncate(0);
		writtenGlobals.truncate(0);

		for (id in loopBlocks) {
			var blockIdx = graph.indexOf(id);
			var row = body.firstRow(blockIdx);
			while (row >= 0) {
				if (currentBlock[row] == id) {
					countLoopInputs(body, loops, loop, row, id == header);
					if (isLoopCall(body, row))
						loopCalls++;
					if (arraysStable && !IrEffectQueries.keepsArrayLengths(body, row, false, false, lengthCallees))
						arraysStable = false;
					if (!hasUnknownFieldWrite && recordFieldEffect(body, row, objects, writtenFields, writtenGlobals,
						fieldCallees))
						hasUnknownFieldWrite = true;
				}
				row = body.nextRow(row);
			}
			if (dirtyPreheaderMark[id] == dirtyStamp) {
				for (k in 0...moveRow.length) {
					if (moveDest[k] == id) {
						var hRow = moveRow[k];
						if (currentBlock[hRow] == id) {
							countLoopInputs(body, loops, loop, hRow, false);
							if (isLoopCall(body, hRow))
								loopCalls++;
							if (arraysStable && !IrEffectQueries.keepsArrayLengths(body, hRow, false, false,
								lengthCallees))
								arraysStable = false;
							if (!hasUnknownFieldWrite
								&& recordFieldEffect(body, hRow, objects, writtenFields, writtenGlobals, fieldCallees))
								hasUnknownFieldWrite = true;
						}
					}
				}
			}
		}

		// Give independent integer multiplies first use of scarce slots. Their
		// latency is generally higher than a shift, add or bitwise operation.
		// The normal scan below still finds products exposed by later hoists.
		for (row in products) {
			var id = currentBlock[row];
			var kind = classifyHoistable(body, graph, loops, loop, header, preheader, id, row, true,
				arraysStable, hasUnknownFieldWrite, objects, isReceiver);
			if (kind != KIND_NONE)
				hoistWithConstOperands(body, loops, loop, row, preheader, kind);
		}

		// Fixpoint: hoisting an instruction may make dependent instructions loop-invariant.
		var changed = true;
		while (changed) {
			changed = false;
			for (id in loopBlocks) {
				var blockIdx = graph.indexOf(id);
				var term = body.terminatorRow(blockIdx);
				var row = body.firstRow(blockIdx);
				while (row >= 0 && row != term) {
					if (currentBlock[row] == id) {
						var kind = classifyHoistable(body, graph, loops, loop, header, preheader, id, row, true,
							arraysStable, hasUnknownFieldWrite, objects, isReceiver);
						if (kind != KIND_NONE) {
							hoistWithConstOperands(body, loops, loop, row, preheader, kind);
							changed = true;
						}
					}
					row = body.nextRow(row);
				}
				if (dirtyPreheaderMark[id] == dirtyStamp) {
					var len = moveRow.length;
					for (k in 0...len) {
						if (moveDest[k] == id) {
							var hRow = moveRow[k];
							if (currentBlock[hRow] == id) {
								var kind = classifyHoistable(body, graph, loops, loop, header, preheader, id, hRow,
									false, arraysStable, hasUnknownFieldWrite, objects, isReceiver);
								if (kind != KIND_NONE) {
									hoistWithConstOperands(body, loops, loop, hRow, preheader, kind);
									changed = true;
								}
							}
						}
					}
				}
			}
		}
	}

	static inline function integerValue(body:IrBody, value:IrValueId):Bool
		return switch body.valueType(value) {
			case I32, I64, Bool, EnumTag(_): true;
			default: false;
		};

	static inline function floatValue(body:IrBody, value:IrValueId):Bool
		return switch body.valueType(value) {
			case F64, F32: true;
			default: false;
		};

	/** Whether `row` leaves the loop's code for a callee, which keeps no float register for the caller. */
	static inline function isLoopCall(body:IrBody, row:Int):Bool
		return switch body.opcode(row) {
			case IrOpcode.Call:
				!body.symbol(row).hasNativeFlag(RuntimeNativeFlags.INLINE_SCALAR_MATH);
			case IrOpcode.CNativeCall | IrOpcode.MethodCall | IrOpcode.CallClosure:
				true;
			default:
				false;
		};

	/** Count each scalar live-in once. Header phis replace their initial inputs on the back edge. */
	function countLoopInputs(body:IrBody, loops:IrLoopForest, loop:Int, row:Int, header:Bool):Void {
		if (body.opcode(row) == IrOpcode.Mul && integerValue(body, body.output(row)))
			products.push(row);
		if (header && body.opcode(row) == IrOpcode.Phi) {
			var out = body.output(row);
			if (integerValue(body, out))
				liveInts++;
			else if (floatValue(body, out))
				liveFloats++;
			return;
		}
		for (i in 0...body.operandCount(row)) {
			var value = body.operand(row, i);
			if (seen.add(value)) {
				reads[value] = 0;
				var def = body.definingRow(value);
				if (def < 0 || (!loops.contains(loop, currentBlock[def]) && !isConstOpcode(body.opcode(def)))) {
					if (integerValue(body, value))
						liveInts++;
					else if (floatValue(body, value))
						liveFloats++;
				}
			}
			reads[value]++;
		}
	}

	/** An invariant chain can reuse its input's slot when this is its last use in the loop. */
	function consumesLiveInt(body:IrBody, row:Int):Bool {
		for (i in 0...body.operandCount(row)) {
			var value = body.operand(row, i), def = body.definingRow(value);
			if (reads[value] == 1 && (def < 0 || !isConstOpcode(body.opcode(def))) && integerValue(body, value))
				return true;
		}
		return false;
	}

	function consumesLiveFloat(body:IrBody, row:Int):Bool {
		for (i in 0...body.operandCount(row)) {
			var value = body.operand(row, i), def = body.definingRow(value);
			if (reads[value] == 1 && (def < 0 || !isConstOpcode(body.opcode(def))) && floatValue(body, value))
				return true;
		}
		return false;
	}

	function exceedsLiveBudget(body:IrBody, row:Int, out:IrValueId, cheapLoad:Bool):Bool {
		if (integerValue(body, out))
			return liveInts >= INTEGER_LIVE_BUDGET && !consumesLiveInt(body, row);
		if (floatValue(body, out)) {
			if (cheapLoad && loopCalls > 0)
				return true;
			return liveFloats >= (cheapLoad ? floatLoadBudget : FLOAT_LIVE_BUDGET) && !consumesLiveFloat(body, row);
		}
		return false;
	}

	function hoistWithConstOperands(body:IrBody, loops:IrLoopForest, loop:Int, row:Int, preheader:Int,
			kind:Int):Void {
		for (i in 0...body.operandCount(row)) {
			var operand = body.operand(row, i);
			var defRow = body.definingRow(operand);
			if (--reads[operand] == 0 && (defRow < 0 || !isConstOpcode(body.opcode(defRow)))) {
				if (integerValue(body, operand))
					liveInts--;
				else if (floatValue(body, operand))
					liveFloats--;
			}
			if (defRow >= 0 && loops.contains(loop, currentBlock[defRow]) && isConstOpcode(body.opcode(defRow)))
				recordHoist(defRow, preheader, KIND_PURE);
		}
		if (body.opcode(row) == IrOpcode.ToDyn) {
			var src = body.operand(row, 0);
			var srcDef = body.definingRow(src);
			var reusedLiveRef = reads[src] == 0 && (srcDef < 0 || !isConstOpcode(body.opcode(srcDef)));
			if (!reusedLiveRef)
				hoistedRefToDyn++;
		}
		var out = body.output(row);
		if (integerValue(body, out))
			liveInts++;
		else if (floatValue(body, out))
			liveFloats++;
		if (isLoopCall(body, row))
			loopCalls--;
		recordHoist(row, preheader, kind);
	}

	function recordHoist(row:Int, preheader:Int, kind:Int):Void {
		currentBlock[row] = preheader;
		dirtyPreheaderMark[preheader] = dirtyStamp;
		moveRow.push(row);
		moveDest.push(preheader);
		if (hoistedKind[row] == KIND_NONE) {
			hoistedKind[row] = kind;
			switch kind {
				case KIND_PURE: lastPure++;
				case KIND_ARRAY_SIZE: lastArraySize++;
				case KIND_FIELD_GET: lastFieldGet++;
				default:
			}
		}
	}

	function classifyHoistable(body:IrBody, graph:IrBodyGraph, loops:IrLoopForest, loop:Int, header:Int,
			preheader:Int, blockId:Int, row:Int, isOriginalInBlock:Bool, arraysStable:Bool,
			hasUnknownFieldWrite:Bool, objects:Null<IrObjectTable>, isReceiver:Bool):Int {
		var op = body.opcode(row);
		if (op == IrOpcode.Phi || op.isTerminator())
			return KIND_NONE;
		var out = body.output(row);
		if (!out.exists())
			return KIND_NONE;

		if (isPureNonTrapping(op)) {
			if (op == IrOpcode.StringByteAt
				&& compiler.ir.passes.arrays.IrBoundsCheckElimination.unchecked(body.aux(row)))
				return KIND_NONE;
			if (op == IrOpcode.Equal) {
				if (!IrEffectQueries.isPureEqual(body, row))
					return KIND_NONE;
			} else if (IrEffectQueries.isScalarBinary(op)
				&& !(IrEffectQueries.isScalar(body.valueType(body.operand(row, 0)))
				&& IrEffectQueries.isScalar(body.valueType(body.operand(row, 1))))) {
				return KIND_NONE;
			}
			// Preserve fused comparison+Branch in HlLower (hoisting a branch condition breaks fused jumps
			// and forces a live Bool register across the entire loop).
			if (isOriginalInBlock && IrEffectQueries.isComparison(op)) {
				var term = body.terminatorRow(graph.indexOf(blockId));
				if (term >= 0 && body.opcode(term) == IrOpcode.Branch && body.operand(term, 0) == out)
					return KIND_NONE;
			}
			if (!allOperandsInvariant(body, graph, loops, loop, preheader, row))
				return KIND_NONE;
			if (exceedsLiveBudget(body, row, out, false))
				return KIND_NONE;
			return KIND_PURE;
		}

		if (op == IrOpcode.ToDyn) {
			var src = body.operand(row, 0);
			if (!isReferenceForToDyn(body, src, objects))
				return KIND_NONE;
			if (!allOperandsInvariant(body, graph, loops, loop, preheader, row))
				return KIND_NONE;
			var srcDef = body.definingRow(src);
			var reusesLiveRef = reads[src] == 1 && (srcDef < 0 || !isConstOpcode(body.opcode(srcDef)));
			if (!reusesLiveRef && hoistedRefToDyn >= REF_TO_DYN_BUDGET)
				return KIND_NONE;
			return KIND_PURE;
		}

		if (op == IrOpcode.Div || op == IrOpcode.Mod || op == IrOpcode.UnsignedDiv || op == IrOpcode.UnsignedMod) {
			if (!isSafeNonTrappingDivMod(body, row, op))
				return KIND_NONE;
			if (!allOperandsInvariant(body, graph, loops, loop, preheader, row))
				return KIND_NONE;
			if (exceedsLiveBudget(body, row, out, false))
				return KIND_NONE;
			return KIND_PURE;
		}

		// Reads through operand 0, so it traps on null: hoisted only where that operand is known non-null or the read ran anyway.
		if (op == IrOpcode.EnumIndex || op == IrOpcode.ClassId) {
			if (!allOperandsInvariant(body, graph, loops, loop, preheader, row))
				return KIND_NONE;
			var object = body.operand(row, 0);
			if (isNonNullAtPreheader(body, graph, object, preheader, isReceiver)
				|| (isOriginalInBlock && runsOnEntry(body, graph, header, blockId, row)))
				return KIND_PURE;
			return KIND_NONE;
		}

		// EnumField also requires the enum tag to match its constructor; only hoist when unconditional in the header.
		if (op == IrOpcode.EnumField) {
			if (!allOperandsInvariant(body, graph, loops, loop, preheader, row))
				return KIND_NONE;
			if (isOriginalInBlock && runsOnEntry(body, graph, header, blockId, row))
				return KIND_PURE;
			return KIND_NONE;
		}

		if (op == IrOpcode.Call) {
			var sym = body.symbol(row);
			if (sym.hasNativeFlag(RuntimeNativeFlags.BYTES_LENGTH) && body.operandCount(row) == 1) {
				if (!allOperandsInvariant(body, graph, loops, loop, preheader, row))
					return KIND_NONE;
				var arg = body.operand(row, 0);
				if (isNonNullAtPreheader(body, graph, arg, preheader, isReceiver)
					|| (isOriginalInBlock && runsOnEntry(body, graph, header, blockId, row)))
					return KIND_PURE;
				return KIND_NONE;
			}
			if (sym.hasFlag(IrSymbol.FLAG_STRING_EQUAL)
				|| IrEffectQueries.isPureScalarMathSymbol(body, row, sym)) {
				if (!allOperandsInvariant(body, graph, loops, loop, preheader, row))
					return KIND_NONE;
				return KIND_PURE;
			}
			if (IrEffectQueries.isBytesHeld(body, row)) {
				if (!allOperandsInvariant(body, graph, loops, loop, preheader, row))
					return KIND_NONE;
				if (loopHeldEffect < 0)
					loopHeldEffect = summarizeHeldEffect(body, graph, objects);
				if (loopHeldEffect == IrHeldEffect.Keeps
					|| (loopHeldEffect == IrHeldEffect.Collects && isOnlyComparedToNull(body, out)))
					return KIND_PURE;
			}
			return KIND_NONE;
		}

		if (op == IrOpcode.GlobalGet) {
			if (hasUnknownFieldWrite || isGlobalWritten(body.aux(row)))
				return KIND_NONE;
			switch body.valueType(out) {
				case Obj(_):
					if (writtenFields.length > 0)
						return KIND_NONE;
				default:
			}
			if (exceedsLiveBudget(body, row, out, true))
				return KIND_NONE;
			return KIND_FIELD_GET;
		}

		if (op == IrOpcode.ArraySize) {
			if (!arraysStable)
				return KIND_NONE;
			if (!allOperandsInvariant(body, graph, loops, loop, preheader, row))
				return KIND_NONE;
			if (exceedsLiveBudget(body, row, out, true))
				return KIND_NONE;
			var arr = body.operand(row, 0);
			if (isNonNullAtPreheader(body, graph, arr, preheader, isReceiver)
				|| (isOriginalInBlock && runsOnEntry(body, graph, header, blockId, row)))
				return KIND_ARRAY_SIZE;
			return KIND_NONE;
		}

		if (op == IrOpcode.FieldGet) {
			if (hasUnknownFieldWrite)
				return KIND_NONE;
			var fieldSym = body.aux(row);
			if (fieldSym == checkFieldSymbol || isFieldWritten(fieldSym))
				return KIND_NONE;
			if (!allOperandsInvariant(body, graph, loops, loop, preheader, row))
				return KIND_NONE;
			if (exceedsLiveBudget(body, row, out, true))
				return KIND_NONE;
			var obj = body.operand(row, 0);
			if (isValueObject(body, obj, objects) || isValueObject(body, out, objects))
				return KIND_NONE;
			if (isNonNullAtPreheader(body, graph, obj, preheader, isReceiver)
				|| (isOriginalInBlock && runsOnEntry(body, graph, header, blockId, row)))
				return KIND_FIELD_GET;
			return KIND_NONE;
		}

		return KIND_NONE;
	}

	/** The most any instruction now in the loop may do to memory `__bytes_held` answered for. */
	function summarizeHeldEffect(body:IrBody, graph:IrBodyGraph, objects:Null<IrObjectTable>):Int {
		var most:Int = IrHeldEffect.Keeps;
		for (id in loopBlocks) {
			var row = body.firstRow(graph.indexOf(id));
			while (row >= 0) {
				if (currentBlock[row] == id) {
					var effect:Int = IrEffectQueries.heldEffect(body, row, objects, callees);
					if (effect > most)
						most = effect;
				}
				row = body.nextRow(row);
			}
			if (dirtyPreheaderMark[id] == dirtyStamp)
				for (k in 0...moveRow.length)
					if (moveDest[k] == id && currentBlock[moveRow[k]] == id) {
						var effect:Int = IrEffectQueries.heldEffect(body, moveRow[k], objects, callees);
						if (effect > most)
							most = effect;
					}
			if (most == IrHeldEffect.Ends)
				break;
		}
		return most;
	}

	/** Whether every use of `value` compares it to null. */
	static function isOnlyComparedToNull(body:IrBody, value:IrValueId):Bool {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				for (i in 0...body.operandCount(row))
					if (body.operand(row, i) == value && (body.opcode(row) != IrOpcode.Equal
						|| !IrEffectQueries.isConstNull(body, body.operand(row, 1 - i))))
						return false;
				row = body.nextRow(row);
			}
		}
		return true;
	}

	function allOperandsInvariant(body:IrBody, graph:IrBodyGraph, loops:IrLoopForest, loop:Int, preheader:Int,
			row:Int):Bool {
		for (i in 0...body.operandCount(row)) {
			var operand = body.operand(row, i);
			var defRow = body.definingRow(operand);
			if (defRow >= 0) {
				var defBlock = currentBlock[defRow];
				if (defBlock < 0)
					return false;
				if (loops.contains(loop, defBlock)) {
					if (!isConstOpcode(body.opcode(defRow)))
						return false;
				} else if (!graph.dominates(defBlock, preheader)) {
					return false;
				}
			}
		}
		return true;
	}

	/**
	 * Checks whether `targetRow`, an original row of `target`, executes unconditionally upon entering `header` with no
	 * trapping or side-effecting instruction before it: `target` is the header, or follows it through jumps to blocks
	 * nothing else reaches, as a loop condition does where the header only joins the loop's values.
	 */
	function runsOnEntry(body:IrBody, graph:IrBodyGraph, header:Int, target:Int, targetRow:Int):Bool {
		var block = header;
		while (true) {
			var blockIdx = graph.indexOf(block), term = body.terminatorRow(blockIdx), row = body.firstRow(blockIdx);
			while (row >= 0 && row != term && row != targetRow) {
				if (currentBlock[row] == block) {
					var op = body.opcode(row);
					if (op != IrOpcode.Phi && !isConstOpcode(op)
						&& (!isPureNonTrapping(op)
						|| (op == IrOpcode.Equal && !IrEffectQueries.isPureEqual(body, row))))
						return false;
				}
				row = body.nextRow(row);
			}
			if (row == targetRow)
				return block == target;
			if (block == target || term < 0 || body.opcode(term) != IrOpcode.Jump)
				return false;
			var next = body.aux(term);
			// A block with one predecessor cannot lead back to the header, so the walk ends.
			if (next == header || graph.predecessorCount(next) != 1)
				return false;
			block = next;
		}
		return false;
	}

	/**
	 * Proves `value` is guaranteed non-null at the terminator of `preheader`.
	 */
	function isNonNullAtPreheader(body:IrBody, graph:IrBodyGraph, value:IrValueId, preheader:Int,
			isReceiver:Bool):Bool {
		if (isReceiver && body.argumentCount() > 0 && value == body.argument(0))
			return true;

		// Direct non-null definitions (allocations, strings, closures, upcasts/exact-casts of non-null).
		var current = value;
		var steps = 0;
		while (steps < 8) {
			steps++;
			var def = body.definingRow(current);
			if (def < 0)
				break;
			switch body.opcode(def) {
				case IrOpcode.NewObject, IrOpcode.NewArray, IrOpcode.ValueInit, IrOpcode.StaticClosure,
					IrOpcode.InstanceClosure,
					IrOpcode.ConstString, IrOpcode.MakeEnum, IrOpcode.TypeValue, IrOpcode.TypeDescriptor,
					IrOpcode.StaticDataAddress:
					return true;
				case IrOpcode.Call if (body.symbol(def).hasFlag(IrSymbol.FLAG_NON_NULL_RETURN)):
					return true;
				case IrOpcode.Upcast, IrOpcode.ExactCast:
					current = body.operand(def, 0);
					if (isReceiver && body.argumentCount() > 0 && current == body.argument(0))
						return true;
				default:
					break;
			}
		}

		// Walk the dominator chain from `preheader` up to entry:
		// 1. Any prior checked dereference of `value` in a dominating block proves non-nullness.
		// 2. Any single-entry dominating branch edge proving `value != null` or exact-class test proves non-nullness.
		var block = preheader;
		while (block >= 0) {
			var blockIdx = graph.indexOf(block);
			var term = body.terminatorRow(blockIdx);
			var row = body.firstRow(blockIdx);
			while (row >= 0 && row != term) {
				if (currentBlock[row] == block && IrNonNullFacts.checkedRow(body, row) == value)
					return true;
				row = body.nextRow(row);
			}
			if (dirtyPreheaderMark[block] == dirtyStamp) {
				for (k in 0...moveRow.length) {
					if (moveDest[k] == block) {
						var hRow = moveRow[k];
						if (currentBlock[hRow] == block && IrNonNullFacts.checkedRow(body, hRow) == value)
							return true;
					}
				}
			}

			var idom = graph.immediateDominator(block);
			if (idom < 0 || idom == block)
				break;
			if (dominatingBranchProvesNonNull(body, graph, idom, block, value))
				return true;
			block = idom;
		}
		return false;
	}

	function dominatingBranchProvesNonNull(body:IrBody, graph:IrBodyGraph, guard:Int, target:Int,
			value:IrValueId):Bool {
		var termRow = body.terminatorRow(graph.indexOf(guard));
		if (termRow < 0 || body.opcode(termRow) != IrOpcode.Branch)
			return false;
		var yes = body.successor(termRow, 0), no = body.successor(termRow, 1);
		if (yes == no)
			return false;
		var negated:Bool;
		if (target == yes)
			negated = false;
		else if (target == no)
			negated = true;
		else
			return false;
		for (i in 0...graph.predecessorCount(target)) {
			var pred = graph.predecessor(target, i);
			if (!graph.isReachable(pred))
				continue;
			if (pred != guard && !graph.dominates(target, pred))
				return false;
		}
		var condRow = body.definingRow(body.operand(termRow, 0));
		return condRow >= 0 && branchProvesNonNull(body, condRow, value, negated);
	}

	function branchProvesNonNull(body:IrBody, condRow:Int, value:IrValueId, negated:Bool):Bool {
		var op = body.opcode(condRow);
		if (op == IrOpcode.Equal && negated && body.operandCount(condRow) == 2) {
			var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
			if (a == value && IrEffectQueries.isConstNull(body, b))
				return true;
			if (b == value && IrEffectQueries.isConstNull(body, a))
				return true;
		} else if (op == IrOpcode.ExactTypeTest && !negated && body.operandCount(condRow) == 2
			&& body.operand(condRow, 0) == value) {
			return true;
		}
		return false;
	}

	function isFieldWritten(fieldSym:Int):Bool {
		for (sym in writtenFields)
			if (sym == fieldSym)
				return true;
		return false;
	}

	function isGlobalWritten(globalSym:Int):Bool {
		for (sym in writtenGlobals)
			if (sym == globalSym)
				return true;
		return false;
	}

	static inline function isReferenceForToDyn(body:IrBody, value:IrValueId, objects:Null<IrObjectTable>):Bool
		return switch body.valueType(value) {
			case Obj(_): !isValueObject(body, value, objects);
			case Array(_), Function(_, _), Virtual(_), Bytes, Enum(_), Dyn, SharedRef, Structure(_): true;
			default: false;
		};

	static inline function isValueObject(body:IrBody, value:IrValueId, objects:Null<IrObjectTable>):Bool
		return switch body.valueType(value) {
			case Obj(_):
				if (objects == null)
					false;
				else {
					var descriptor = objects.getById(body.valueSymbolId(value));
					descriptor != null && descriptor.isValue;
				}
			default: false;
		};

	static function isConstOpcode(op:IrOpcode):Bool
		return switch op {
			case IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat, IrOpcode.ConstBool,
				IrOpcode.ConstNull, IrOpcode.ConstString, IrOpcode.TypeValue, IrOpcode.TypeDescriptor,
				IrOpcode.StaticDataAddress, IrOpcode.StaticClosure:
				true;
			default:
				false;
		};

	/** Pure non-constant instructions that never trap, never throw, never read or write mutable memory, and never depend on path-sensitive verifier facts. */
	static function isPureNonTrapping(op:IrOpcode):Bool
		return switch op {
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.BitAnd, IrOpcode.BitXor, IrOpcode.BitOr,
				IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less,
				IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual, IrOpcode.Equal,
				IrOpcode.IntToFloat, IrOpcode.IntToInt64, IrOpcode.Int64ToInt, IrOpcode.Int64ToFloat,
				IrOpcode.UnsignedToFloat, IrOpcode.FloatToFloat, IrOpcode.Upcast, IrOpcode.ExactTypeTest,
				IrOpcode.Select, IrOpcode.FloatUnary, IrOpcode.RefEqual, IrOpcode.BitCast, IrOpcode.StringLength,
				IrOpcode.StringByteAt, IrOpcode.PointerOffset:
				true;
			default:
				false;
		};

	static inline function plainObject(type:IrType):Bool
		return switch type {
			case Obj(_), Nullable(Obj(_)): true;
			default: false;
		};

	static inline function plainArray(type:IrType):Bool
		return switch type {
			case Array(_), Nullable(Array(_)): true;
			default: false;
		};

	/** Whether `Div`/`Mod`/`UnsignedDiv`/`UnsignedMod` is guaranteed not to trap (float, or non-zero/non--1 constant divisor). */
	static function isSafeNonTrappingDivMod(body:IrBody, row:Int, op:IrOpcode):Bool {
		if (body.operandCount(row) != 2)
			return false;
		var leftType = body.valueType(body.operand(row, 0));
		var rightType = body.valueType(body.operand(row, 1));
		switch [leftType, rightType] {
			case [F64 | F32, F64 | F32]:
				return true;
			case [I32, I32] | [I64, I64]:
				var divDef = body.definingRow(body.operand(row, 1));
				if (divDef < 0)
					return false;
				var divOp = body.opcode(divDef);
				var unsigned = op == IrOpcode.UnsignedDiv || op == IrOpcode.UnsignedMod;
				if (divOp == IrOpcode.ConstInt) {
					var v = body.aux(divDef);
					return v != 0 && (unsigned || v != -1);
				}
				if (divOp == IrOpcode.ConstInt64) {
					var hi = body.auxInt(divDef, 0);
					var lo = body.auxInt(divDef, 1);
					var isZero = hi == 0 && lo == 0;
					var isNegOne = hi == -1 && lo == -1;
					return !isZero && (unsigned || !isNegOne);
				}
				return false;
			default:
				return false;
		}
	}

	/**
	 * Records field and global writes of `row`: adds `FieldSet` symbol to `written`, `GlobalSet` symbol
	 * to `writtenGlobals`, or returns `true` for any instruction that could write an arbitrary object field
	 * or global.
	 */
	static function recordFieldEffect(body:IrBody, row:Int, objects:Null<IrObjectTable>, written:Array<Int>,
			writtenGlobals:Array<Int>, callees:Null<IrCalleeEffects>):Bool {
		switch body.opcode(row) {
			case IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
				IrOpcode.ConstString, IrOpcode.ConstBool, IrOpcode.ConstNull, IrOpcode.TypeValue,
				IrOpcode.StaticDataAddress, IrOpcode.PointerOffset, IrOpcode.MemoryLoad, IrOpcode.SpanGet,
				IrOpcode.IntToFloat, IrOpcode.IntToInt64, IrOpcode.Int64ToInt, IrOpcode.Int64ToFloat,
				IrOpcode.UnsignedToFloat, IrOpcode.FloatToInt, IrOpcode.FloatToFloat, IrOpcode.Upcast,
				IrOpcode.ExactCast, IrOpcode.ClassId, IrOpcode.ExactTypeTest, IrOpcode.NullCheck, IrOpcode.Select,
				IrOpcode.FloatUnary, IrOpcode.RefEqual, IrOpcode.BitCast, IrOpcode.StringLength, IrOpcode.StringByteAt,
				IrOpcode.GlobalGet,
				IrOpcode.TypeDescriptor,
				IrOpcode.StaticClosure, IrOpcode.InstanceClosure, IrOpcode.NewObject, IrOpcode.NewArray,
				IrOpcode.ValueInit,
				IrOpcode.StructureGet, IrOpcode.ArraySize, IrOpcode.MakeEnum,
				IrOpcode.EnumIndex, IrOpcode.EnumField, IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.Catch,
				IrOpcode.Unreachable, IrOpcode.Return, IrOpcode.Throw, IrOpcode.Rethrow, IrOpcode.Jump,
				IrOpcode.Branch, IrOpcode.Switch:
				return false;
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd, IrOpcode.BitXor,
				IrOpcode.BitOr, IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less,
				IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual,
				IrOpcode.UnsignedDiv, IrOpcode.UnsignedMod:
				return !(IrEffectQueries.isScalar(body.valueType(body.operand(row, 0)))
					&& IrEffectQueries.isScalar(body.valueType(body.operand(row, 1))));
			case IrOpcode.Equal:
				return !IrEffectQueries.isPureEqual(body, row);
			case IrOpcode.FieldGet:
				return !plainObject(body.valueType(body.operand(row, 0)));
			case IrOpcode.ArrayGet:
				return !plainArray(body.valueType(body.operand(row, 0)));
			case IrOpcode.ArraySet:
				return !plainArray(body.valueType(body.operand(row, 0)))
					|| isValueObject(body, body.operand(row, 2), objects);
			case IrOpcode.FieldSet:
				var obj = body.operand(row, 0);
				var val = body.operand(row, 1);
				if (!plainObject(body.valueType(obj)) || isValueObject(body, obj, objects)
					|| isValueObject(body, val, objects))
					return true;
				var sym = body.aux(row);
				for (existing in written)
					if (existing == sym)
						return false;
				written.push(sym);
				return false;
			case IrOpcode.GlobalSet:
				var sym = body.aux(row);
				for (existing in writtenGlobals)
					if (existing == sym)
						return false;
				writtenGlobals.push(sym);
				return false;
			case IrOpcode.Call:
				var sym = body.symbol(row);
				if (sym.hasFlag(IrSymbol.FLAG_STRING_EQUAL)
					|| sym.hasNativeFlag(RuntimeNativeFlags.READS_VALUE_ARRAY
					| RuntimeNativeFlags.LENGTH_PRESERVING
					| RuntimeNativeFlags.FIELD_PRESERVING_ARRAY)
					|| IrEffectQueries.isPureScalarMathSymbol(body, row, sym))
					return false;
				return callees == null || callees.mayWrite(body, row);
			default:
				return true;
		}
	}
}
