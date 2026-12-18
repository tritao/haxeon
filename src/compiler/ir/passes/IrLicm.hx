package compiler.ir.passes;

import compiler.core.InternalError;
import compiler.ir.analysis.IrLoopBounds;
import compiler.ir.analysis.IrLoopBounds.IrLoopBoundsTables;
import compiler.ir.analysis.IrLoopForest;
import compiler.ir.analysis.IrNonNullFacts;
import compiler.ir.IrBodyGraph;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrPassScratch.IrValueMarks;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import compiler.ir.IrReceiverCheck;
import compiler.ir.passes.arrays.IrBoundsCheckElimination;
import compiler.ir.passes.scalars.IrScalarWordBits;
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
 *    pure runtime calls (`__string_length`/`__bytes_length`/`__string_equal`/scalar math), `ArraySize`,
 *    `FieldGet`, and `GlobalGet` are eligible. Potentially-trapping divisions, `FloatToInt`, `SafeCast`,
 *    `ExactCast`, `ToDyn`, `ToVirtual`, and all other calls/allocations are never hoisted.
 * 4. `ArraySize(arr)` is hoisted only when `arr` is loop-invariant, nothing in the loop can resize
 *    any array (no calls other than whitelisted length-preserving runtime helpers, no unchecked `ArraySet`),
 *    and either `arr` is provably non-null at the preheader or the `ArraySize` executes unconditionally in
 *    the loop header before any trapping or side-effecting instruction.
 * 5. `FieldGet(obj, f)` is hoisted only when `obj` is loop-invariant, neither `obj` nor the output
 *    is an inline value object, `f` is not the receiver-check pseudo-field, nothing in the loop
 *    can write field `f` (no `FieldSet` of `f`, no non-whitelisted calls, no `MemoryStore`, no unknown writes),
 *    and either `obj` is provably non-null at the preheader or the `FieldGet` executes
 *    unconditionally in the loop header before any trapping or side-effecting instruction.
 * 6. `GlobalGet(g)` is hoisted only when nothing in the loop can write global `g` (no `GlobalSet` of `g`,
 *    no unknown writes/calls, and if the output is an object type, no `FieldSet` in the loop).
 */
@:allow(compiler.ir.passes.IrBodyLicm)
@:allow(compiler.ir.passes.cleanup.IrPostInlineCleanup)
class IrLicm extends IrFunctionPass {
	public static inline final STAGE = "licm";

	static inline final OBJECT_IS_VALUE = 0;
	static inline final METHOD_RECEIVER = 1;

	@:processWide("per-thread IrBodyLicm scratch for parallel IR stages")
	static final threadWorker = new sys.thread.Tls<IrBodyLicm>();

	static function worker():IrBodyLicm {
		var current = threadWorker.value;
		if (current == null) {
			current = new IrBodyLicm();
			threadWorker.value = current;
		}
		return current;
	}

	/** Pipeline stage factory (`IrPipeline.target`). */
	public static function stage(program:IrProgram, context:IrPipelineContext):IrFunctionPass {
		var objects = context.scalarObjects;
		if (objects == null)
			objects = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		var stats = Sys.getEnv("HAXEON_IR_LICM_STATS");
		var statsEnabled = stats != null && stats.length > 0 && stats != "0";
		return new IrLicm(objects, context.passScratch, context.stageMemos, context.stageMemos == null, statsEnabled,
			program);
	}

	/** Runs LICM on `body` in place. Returns the number of hoisted instructions. */
	public static function runBody(body:IrBody, ?objects:IrObjectTable, ?scratch:IrPassScratch):Int {
		var localScratch = scratch != null ? scratch : IrPassScratch.worker();
		var engine = worker();
		var count = engine.analyze(body, localScratch.bodyGraph, objects);
		if (count == 0) {
			engine.releaseLargeBuffers();
			return 0;
		}
		engine.applyMoves(body, localScratch.bodyGraph);
		engine.releaseLargeBuffers();
		return count;
	}

	/** Rewrites `fn` if any loop-invariant instructions can be hoisted; returns `fn` unchanged otherwise. */
	public static function rewriteBody(fn:IrFunction, scratch:IrPassScratch, ?objects:IrObjectTable):IrFunction {
		var body = fn.encodedBody();
		if (body.blockCount() <= 1 || !body.mayContain(IrOpcode.Jump))
			return fn;
		var engine = worker();
		var count = engine.analyze(body, scratch.bodyGraph, objects);
		if (count == 0) {
			engine.releaseLargeBuffers();
			return fn;
		}
		var edited = body.forEditing(scratch.bodyBuilder), before = edited.edits;
		if (edited != body && body.edited)
			engine.analyze(edited, scratch.bodyGraph, objects);
		engine.applyMoves(edited, scratch.bodyGraph);
		engine.releaseLargeBuffers();
		if (edited.edits == before)
			return fn;
		return IrFunction.ofOwnedBody(edited, fn);
	}

	final objects:Null<IrObjectTable>;
	final scratch:IrPassScratch;
	final memos:Null<IrStageMemos>;
	final parallelTransform:Bool;
	final statsEnabled:Bool;
	final program:Null<IrProgram>;

	var hoistedPure = 0;
	var hoistedArraySize = 0;
	var hoistedFieldGet = 0;
	var hoistedFunctions = 0;

	public function new(objects:Null<IrObjectTable>, scratch:IrPassScratch, ?memos:IrStageMemos,
			parallelTransform:Bool = false, statsEnabled:Bool = false, ?program:IrProgram) {
		this.objects = objects;
		this.scratch = scratch;
		this.memos = memos;
		this.parallelTransform = parallelTransform;
		this.statsEnabled = statsEnabled;
		this.program = program;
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

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageMemos.IrStageQueries,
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

	static function evalObjectIsValue(table:IrObjectTable, key:String):Int {
		var obj = table.get(key);
		return obj == null ? 0 : (obj.isValue ? 1 : 2);
	}

	static function evalMethodReceiver(table:IrObjectTable, key:String):Int {
		var sep = key.indexOf("\n");
		if (sep < 0)
			return 0;
		var className = key.substr(0, sep);
		var fnName = key.substr(sep + 1);
		var obj = table.get(className);
		if (obj == null || obj.isValue)
			return 0;
		if (fnName == className + ".new")
			return 1;
		for (method in obj.methods)
			if (method.functionName.name == fnName)
				return 1;
		return 0;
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
		var count = engine.analyze(body, localScratch.bodyGraph, objects);
		if (count == 0) {
			engine.releaseLargeBuffers();
			return fn;
		}
		var edited = body.forEditing(localScratch.bodyBuilder), before = edited.edits;
		if (edited != body && body.edited)
			engine.analyze(edited, localScratch.bodyGraph, objects);
		engine.applyMoves(edited, localScratch.bodyGraph);
		engine.releaseLargeBuffers();
		if (edited.edits == before)
			return fn;
		if (statsEnabled) {
			hoistedPure += engine.lastPure;
			hoistedArraySize += engine.lastArraySize;
			hoistedFieldGet += engine.lastFieldGet;
			hoistedFunctions++;
		}
		return IrFunction.ofOwnedBody(edited, fn);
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
			Sys.stderr()
				.writeString('IR_LICM total=$total pure=$hoistedPure array_size=$hoistedArraySize field_get=$hoistedFieldGet functions=$hoistedFunctions\n');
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

	// Estimate integer register pressure at the loop header. Eight is the number of
	// general scratch registers available to the SysV x64 JIT. Leave the saved
	// registers for temporaries and values that must survive calls.
	static inline final INTEGER_LIVE_BUDGET = 8;
	var seen = new IrValueMarks();
	var reads:Array<Int> = [];
	var liveInts = 0;
	var products:Array<Int> = [];
	final loopTables = new IrLoopBoundsTables([]);

	var dirtyStamp = 0;

	public var lastPure = 0;
	public var lastArraySize = 0;
	public var lastFieldGet = 0;

	public function new() {
		this.checkFieldSymbol = IrSymbol.of(IrReceiverCheck.CHECK_FIELD).id;
	}

	public function releaseLargeBuffers():Void {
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
	 * with rows to hoist, and returns the total number of hoisted rows.
	 */
	public function analyze(body:IrBody, graph:IrBodyGraph, objects:Null<IrObjectTable>):Int {
		lastPure = 0;
		lastArraySize = 0;
		lastFieldGet = 0;
		moveRow.truncate(0);
		moveDest.truncate(0);

		if (body.blockCount() <= 1 || !body.mayContain(IrOpcode.Jump))
			return 0;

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

		var loops = new IrLoopForest(body, graph);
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
		// Summarize loop memory effects across all rows currently in the loop.
		var arraysStable = true;
		var hasUnknownFieldWrite = false;
		writtenFields.truncate(0);
		writtenGlobals.truncate(0);

		for (id in loopBlocks) {
			var blockIdx = graph.indexOf(id);
			var row = body.firstRow(blockIdx);
			while (row >= 0) {
				if (currentBlock[row] == id) {
					countLoopInputs(body, loops, loop, row, id == header);
					if (arraysStable && !keepsArrayLengths(body, row))
						arraysStable = false;
					if (!hasUnknownFieldWrite && recordFieldEffect(body, row, objects, writtenFields, writtenGlobals))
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
							if (arraysStable && !keepsArrayLengths(body, hRow))
								arraysStable = false;
							if (!hasUnknownFieldWrite
								&& recordFieldEffect(body, hRow, objects, writtenFields, writtenGlobals))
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

	/** Count each integer live-in once. Header phis replace their initial inputs on the back edge. */
	function countLoopInputs(body:IrBody, loops:IrLoopForest, loop:Int, row:Int, header:Bool):Void {
		if (body.opcode(row) == IrOpcode.Mul && integerValue(body, body.output(row)))
			products.push(row);
		if (header && body.opcode(row) == IrOpcode.Phi) {
			if (integerValue(body, body.output(row)))
				liveInts++;
			return;
		}
		for (i in 0...body.operandCount(row)) {
			var value = body.operand(row, i);
			if (seen.add(value)) {
				reads[value] = 0;
				var def = body.definingRow(value);
				if ((def < 0 || !loops.contains(loop, currentBlock[def]) && !isConstOpcode(body.opcode(def)))
					&& integerValue(body, value))
					liveInts++;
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

	function hoistWithConstOperands(body:IrBody, loops:IrLoopForest, loop:Int, row:Int, preheader:Int,
			kind:Int):Void {
		for (i in 0...body.operandCount(row)) {
			var operand = body.operand(row, i);
			var defRow = body.definingRow(operand);
			if (--reads[operand] == 0 && (defRow < 0 || !isConstOpcode(body.opcode(defRow)))
				&& integerValue(body, operand))
				liveInts--;
			if (defRow >= 0 && loops.contains(loop, currentBlock[defRow]) && isConstOpcode(body.opcode(defRow)))
				recordHoist(defRow, preheader, KIND_PURE);
		}
		if (integerValue(body, body.output(row)))
			liveInts++;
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
			if (op == IrOpcode.Equal) {
				if (!isPureEqual(body, row))
					return KIND_NONE;
			} else if (isBinaryScalarOp(op)
				&& !(isScalar(body.valueType(body.operand(row, 0))) && isScalar(body.valueType(body.operand(row, 1)))))
				{
				return KIND_NONE;
			}
			// Preserve fused comparison+Branch in HlLower (hoisting a branch condition breaks fused jumps
			// and forces a live Bool register across the entire loop).
			if (isOriginalInBlock && isComparison(op)) {
				var term = body.terminatorRow(graph.indexOf(blockId));
				if (term >= 0 && body.opcode(term) == IrOpcode.Branch && body.operand(term, 0) == out)
					return KIND_NONE;
			}
			if (!allOperandsInvariant(body, graph, loops, loop, preheader, row))
				return KIND_NONE;
			if (liveInts >= INTEGER_LIVE_BUDGET && integerValue(body, out) && !consumesLiveInt(body, row))
				return KIND_NONE;
			return KIND_PURE;
		}

		if (op == IrOpcode.Div || op == IrOpcode.Mod || op == IrOpcode.UnsignedDiv || op == IrOpcode.UnsignedMod) {
			if (!isSafeNonTrappingDivMod(body, row, op))
				return KIND_NONE;
			if (!allOperandsInvariant(body, graph, loops, loop, preheader, row))
				return KIND_NONE;
			if (liveInts >= INTEGER_LIVE_BUDGET && integerValue(body, out) && !consumesLiveInt(body, row))
				return KIND_NONE;
			return KIND_PURE;
		}

		// Reads through operand 0, so it traps on null: hoisted only where that operand is known non-null or the read ran anyway.
		if (op == IrOpcode.EnumIndex || op == IrOpcode.ClassId) {
			if (!allOperandsInvariant(body, graph, loops, loop, preheader, row))
				return KIND_NONE;
			var object = body.operand(row, 0);
			if (isNonNullAtPreheader(body, graph, object, preheader, isReceiver)
				|| (blockId == header && isOriginalInBlock
				&& isUnconditionalInHeader(body, graph, header, row)))
				return KIND_PURE;
			return KIND_NONE;
		}

		// EnumField also requires the enum tag to match its constructor; only hoist when unconditional in the header.
		if (op == IrOpcode.EnumField) {
			if (!allOperandsInvariant(body, graph, loops, loop, preheader, row))
				return KIND_NONE;
			if (blockId == header && isOriginalInBlock && isUnconditionalInHeader(body, graph, header, row))
				return KIND_PURE;
			return KIND_NONE;
		}

		if (op == IrOpcode.Call) {
			var sym = body.symbol(row);
			if ((sym.hasFlag(IrSymbol.FLAG_STRING_LENGTH) || sym.name == "__bytes_length")
				&& body.operandCount(row) == 1) {
				if (!allOperandsInvariant(body, graph, loops, loop, preheader, row))
					return KIND_NONE;
				var arg = body.operand(row, 0);
				if (isNonNullAtPreheader(body, graph, arg, preheader, isReceiver)
					|| (blockId == header && isOriginalInBlock
					&& isUnconditionalInHeader(body, graph, header, row)))
					return KIND_PURE;
				return KIND_NONE;
			}
			if (sym.hasFlag(IrSymbol.FLAG_STRING_EQUAL) || isPureScalarMathCall(body, row, sym.name)) {
				if (!allOperandsInvariant(body, graph, loops, loop, preheader, row))
					return KIND_NONE;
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
			return KIND_FIELD_GET;
		}

		if (op == IrOpcode.ArraySize) {
			if (!arraysStable)
				return KIND_NONE;
			if (!allOperandsInvariant(body, graph, loops, loop, preheader, row))
				return KIND_NONE;
			var arr = body.operand(row, 0);
			if (isNonNullAtPreheader(body, graph, arr, preheader, isReceiver)
				|| (blockId == header && isOriginalInBlock
				&& isUnconditionalInHeader(body, graph, header, row)))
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
			var obj = body.operand(row, 0);
			if (isValueObject(body, obj, objects) || isValueObject(body, out, objects))
				return KIND_NONE;
			if (isNonNullAtPreheader(body, graph, obj, preheader, isReceiver)
				|| (blockId == header && isOriginalInBlock
				&& isUnconditionalInHeader(body, graph, header, row)))
				return KIND_FIELD_GET;
			return KIND_NONE;
		}

		return KIND_NONE;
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
	 * Checks whether `targetRow` (an original row in `header`) executes unconditionally upon
	 * entering `header` with zero prior trapping or side-effecting instructions.
	 */
	function isUnconditionalInHeader(body:IrBody, graph:IrBodyGraph, header:Int, targetRow:Int):Bool {
		var row = body.firstRow(graph.indexOf(header));
		while (row >= 0 && row != targetRow) {
			if (currentBlock[row] == header) {
				var op = body.opcode(row);
				if (op != IrOpcode.Phi && !isConstOpcode(op)
					&& (!isPureNonTrapping(op) || (op == IrOpcode.Equal && !isPureEqual(body, row))))
					return false;
			}
			row = body.nextRow(row);
		}
		return row == targetRow;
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
				case IrOpcode.NewObject, IrOpcode.ValueInit, IrOpcode.StaticClosure, IrOpcode.InstanceClosure,
					IrOpcode.ConstString, IrOpcode.MakeEnum, IrOpcode.TypeValue, IrOpcode.TypeDescriptor,
					IrOpcode.StaticDataAddress:
					return true;
				case IrOpcode.Call if (body.symbol(def)
					.hasFlag(IrSymbol.FLAG_ALLOCATES_ARRAY | IrSymbol.FLAG_NON_NULL_RETURN)):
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
			if (a == value && isConstNull(body, b))
				return true;
			if (b == value && isConstNull(body, a))
				return true;
		} else if (op == IrOpcode.ExactTypeTest && !negated && body.operandCount(condRow) == 2
			&& body.operand(condRow, 0) == value) {
			return true;
		}
		return false;
	}

	static inline function isConstNull(body:IrBody, value:IrValueId):Bool {
		var def = body.definingRow(value);
		return def >= 0 && body.opcode(def) == IrOpcode.ConstNull;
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

	static inline function isComparison(op:IrOpcode):Bool
		return switch op {
			case IrOpcode.Less, IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual, IrOpcode.Equal,
				IrOpcode.ExactTypeTest:
				true;
			default:
				false;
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
				IrOpcode.UnsignedToFloat, IrOpcode.FloatToFloat, IrOpcode.Upcast, IrOpcode.ExactTypeTest:
				true;
			default:
				false;
		};

	static inline function isBinaryScalarOp(op:IrOpcode):Bool
		return switch op {
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.BitAnd, IrOpcode.BitXor, IrOpcode.BitOr,
				IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less,
				IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual:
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

	static inline function isScalar(type:IrType):Bool
		return switch type {
			case F64, F32, I32, I64, Bool, EnumTag(_): true;
			default: false;
		};

	/** Whether `IrOpcode.Equal` between values of `type` cannot invoke user code (`__compare` / `hl_dyn_compare`). */
	static function isPureEqualType(type:IrType):Bool
		return switch type {
			case F64, F32, I32, I64, Bool, EnumTag(_), Bytes, ManagedBytes, RawPtr, TypeRef, Array(_), Enum(_): true;
			case Nullable(inner):
				switch inner {
					case F64, F32, I32, I64, Bool, EnumTag(_), Bytes, ManagedBytes, RawPtr, TypeRef, Array(_),
						Enum(_): true;
					default: false;
				}
			default: false;
		};

	static function isPureEqual(body:IrBody, row:Int):Bool {
		if (body.operandCount(row) != 2)
			return false;
		var a = body.operand(row, 0), b = body.operand(row, 1);
		return isConstNull(body, a) || isConstNull(body, b)
			|| (isPureEqualType(body.valueType(a)) && isPureEqualType(body.valueType(b)));
	}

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

	static function isPureScalarMathCall(body:IrBody, row:Int, name:String):Bool {
		switch name {
			case "__math_sqrt", "__math_abs", "__math_floor", "__math_ceil", "__math_min", "__math_max",
				"__math_is_finite", "__math_is_nan", "__math_fmod", "__std_int_f64":
				var out = body.output(row);
				if (out.exists() && !isScalar(body.valueType(out)))
					return false;
				for (i in 0...body.operandCount(row))
					if (!isScalar(body.valueType(body.operand(row, i))))
						return false;
				return true;
			default:
				return false;
		}
	}

	/**
	 * `haxeon_runtime` C helpers guaranteed to run no user code, resize no existing array,
	 * and write no Haxe object fields or globals.
	 */
	static function isLengthPreservingRuntimeCall(name:String):Bool {
		if (name.length < 7 || StringTools.fastCodeAt(name, 0) != 95 || StringTools.fastCodeAt(name, 1) != 95)
			return false;
		if (StringTools.startsWith(name, "__string_"))
			return switch name {
				case "__string_length", "__string_equal", "__string_compare_full", "__string_hash",
					"__string_index_of", "__string_index_of_from", "__string_last_index_of",
					"__string_last_index_of_from", "__string_substring", "__string_substr", "__string_byte_slice",
					"__string_from_char_code", "__string_char_at", "__string_char_code_at", "__string_concat",
					"__string_concat3", "__string_concat4", "__string_concat5", "__string_concat6",
					"__string_concat7", "__string_concat8", "__string_from_int", "__string_from_f64",
					"__string_to_lower_case", "__string_to_upper_case", "__string_ltrim", "__string_rtrim",
					"__string_trim", "__string_replace", "__string_split", "__string_from_bytes", "__string_bytes",
					"__string_buffer_new", "__string_buffer_add", "__string_buffer_add_char",
					"__string_buffer_add_sub", "__string_buffer_to_string", "__string_buffer_length":
					true;
				default:
					false;
			};
		if (StringTools.startsWith(name, "__bytes_"))
			return switch name {
				case "__bytes_length", "__bytes_get", "__bytes_get_data", "__bytes_get_i32", "__bytes_get_float",
					"__bytes_get_double", "__bytes_try_set", "__bytes_try_set_i32", "__bytes_try_set_float",
					"__bytes_try_set_double", "__bytes_try_blit", "__bytes_compare", "__bytes_to_string",
					"__bytes_alloc", "__bytes_of_string", "__bytes_sub", "__bytes_get_string", "__bytes_of_data":
					true;
				default:
					false;
			};
		return false;
	}

	/**
	 * `haxeon_runtime` array C helpers that may resize arrays (so NOT safe for `ArraySize` hoisting),
	 * but run no user code and never write Haxe object fields or globals.
	 */
	static function isFieldPreservingArrayCall(name:String):Bool {
		if (!StringTools.startsWith(name, "__array_"))
			return false;
		return StringTools.startsWith(name, "__array_push_")
			|| StringTools.startsWith(name, "__array_pop_")
			|| StringTools.startsWith(name, "__array_resize_")
			|| StringTools.startsWith(name, "__array_copy_")
			|| StringTools.startsWith(name, "__array_slice_")
			|| StringTools.startsWith(name, "__array_concat_")
			|| StringTools.startsWith(name, "__array_splice_")
			|| StringTools.startsWith(name, "__array_shift_")
			|| StringTools.startsWith(name, "__array_unshift_")
			|| StringTools.startsWith(name, "__array_reverse_")
			|| StringTools.startsWith(name, "__array_insert_")
			|| StringTools.startsWith(name, "__array_get_")
			|| StringTools.startsWith(name, "__array_set_");
	}

	static function readsValueArray(sym:compiler.ir.IrSymbol):Bool {
		if (IrScalarWordBits.isTransport(sym.intrinsic()))
			return true;
		var name = sym.name;
		return StringTools.startsWith(name, "__value_array_read_") || name == "__value_array_validate"
			|| name == "__value_array_check_index" || name == "__value_array_is_initialized";
	}

	/**
	 * Returns true ONLY if `row` cannot run arbitrary user code and cannot resize (shrink OR grow) any array.
	 * Notably, unchecked `ArraySet` (`aux == 0`) can grow a Haxe array, so only BCE-proven in-bounds
	 * `ArraySet` (`aux == UNCHECKED_AUX`) is considered length-preserving.
	 */
	static function keepsArrayLengths(body:IrBody, row:Int):Bool
		return switch body.opcode(row) {
			case IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
				IrOpcode.ConstString, IrOpcode.ConstBool, IrOpcode.ConstNull, IrOpcode.TypeValue,
				IrOpcode.StaticDataAddress, IrOpcode.PointerOffset, IrOpcode.MemoryLoad, IrOpcode.SpanGet,
				IrOpcode.ToDyn, IrOpcode.IntToFloat, IrOpcode.IntToInt64, IrOpcode.Int64ToInt, IrOpcode.Int64ToFloat,
				IrOpcode.UnsignedToFloat, IrOpcode.FloatToInt, IrOpcode.FloatToFloat, IrOpcode.Upcast,
				IrOpcode.ExactCast, IrOpcode.ClassId, IrOpcode.ExactTypeTest, IrOpcode.GlobalGet,
				IrOpcode.TypeDescriptor, IrOpcode.GlobalSet,
				IrOpcode.StaticClosure, IrOpcode.InstanceClosure, IrOpcode.NewObject, IrOpcode.ValueInit,
				IrOpcode.FieldGet, IrOpcode.StructureGet, IrOpcode.StructureSet, IrOpcode.ArrayGet, IrOpcode.ArraySize,
				IrOpcode.MakeEnum, IrOpcode.EnumIndex, IrOpcode.EnumField, IrOpcode.BeginTry,
				IrOpcode.EndTry, IrOpcode.Catch, IrOpcode.Unreachable, IrOpcode.Return, IrOpcode.Throw,
				IrOpcode.Rethrow, IrOpcode.Jump, IrOpcode.Branch, IrOpcode.Switch:
				true;
			case IrOpcode.ArraySet:
				IrBoundsCheckElimination.unchecked(body.aux(row));
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd, IrOpcode.BitXor,
				IrOpcode.BitOr, IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less,
				IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual,
				IrOpcode.UnsignedDiv, IrOpcode.UnsignedMod:
				isScalar(body.valueType(body.operand(row, 0))) && isScalar(body.valueType(body.operand(row, 1)));
			case IrOpcode.Equal:
				isPureEqual(body, row);
			case IrOpcode.FieldSet:
				switch body.valueType(body.operand(row, 0)) {
					case Obj(_), Nullable(Obj(_)): true;
					default: false;
				}
			case IrOpcode.Call:
				var sym = body.symbol(row);
				sym.hasFlag(IrSymbol.FLAG_RECEIVER_CHECK | IrSymbol.FLAG_REFERENCE_IDENTITY
					| IrSymbol.FLAG_ALLOCATES_ARRAY | IrSymbol.FLAG_STRING_LENGTH | IrSymbol.FLAG_STRING_EQUAL)
					|| isPureScalarMathCall(body, row, sym.name)
					|| readsValueArray(sym)
					|| isLengthPreservingRuntimeCall(sym.name);
			default:
				false;
		};

	/**
	 * Records field and global writes of `row`: adds `FieldSet` symbol to `written`, `GlobalSet` symbol
	 * to `writtenGlobals`, or returns `true` for any instruction that could write an arbitrary object field
	 * or global.
	 */
	static function recordFieldEffect(body:IrBody, row:Int, objects:Null<IrObjectTable>, written:Array<Int>,
			writtenGlobals:Array<Int>):Bool {
		switch body.opcode(row) {
			case IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
				IrOpcode.ConstString, IrOpcode.ConstBool, IrOpcode.ConstNull, IrOpcode.TypeValue,
				IrOpcode.StaticDataAddress, IrOpcode.PointerOffset, IrOpcode.MemoryLoad, IrOpcode.SpanGet,
				IrOpcode.IntToFloat, IrOpcode.IntToInt64, IrOpcode.Int64ToInt, IrOpcode.Int64ToFloat,
				IrOpcode.UnsignedToFloat, IrOpcode.FloatToInt, IrOpcode.FloatToFloat, IrOpcode.Upcast,
				IrOpcode.ExactCast, IrOpcode.ClassId, IrOpcode.ExactTypeTest, IrOpcode.GlobalGet,
				IrOpcode.TypeDescriptor,
				IrOpcode.StaticClosure, IrOpcode.InstanceClosure, IrOpcode.NewObject, IrOpcode.ValueInit,
				IrOpcode.StructureGet, IrOpcode.ArraySize, IrOpcode.MakeEnum,
				IrOpcode.EnumIndex, IrOpcode.EnumField, IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.Catch,
				IrOpcode.Unreachable, IrOpcode.Return, IrOpcode.Throw, IrOpcode.Rethrow, IrOpcode.Jump,
				IrOpcode.Branch, IrOpcode.Switch:
				return false;
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd, IrOpcode.BitXor,
				IrOpcode.BitOr, IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less,
				IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual,
				IrOpcode.UnsignedDiv, IrOpcode.UnsignedMod:
				return !(isScalar(body.valueType(body.operand(row, 0)))
					&& isScalar(body.valueType(body.operand(row, 1))));
			case IrOpcode.Equal:
				return !isPureEqual(body, row);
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
				if (sym.hasFlag(IrSymbol.FLAG_RECEIVER_CHECK | IrSymbol.FLAG_REFERENCE_IDENTITY
					| IrSymbol.FLAG_ALLOCATES_ARRAY | IrSymbol.FLAG_STRING_LENGTH | IrSymbol.FLAG_STRING_EQUAL)
					|| isPureScalarMathCall(body, row, sym.name)
					|| readsValueArray(sym)
					|| isLengthPreservingRuntimeCall(sym.name)
					|| isFieldPreservingArrayCall(sym.name))
					return false;
				return true;
			default:
				return true;
		}
	}
}
