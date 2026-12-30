package compiler.ir.passes.arrays;

import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrPosition;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrFunctionEffects.IrCalleeEffects;
import compiler.ir.analysis.IrLoopBounds;
import compiler.ir.analysis.IrLoopForest;
import compiler.ir.passes.arrays.IrBoundsCheckElimination.IrBodyBoundsCheckElimination;

/**
 * Sound counted-loop bounds versioning (`for (i in 0...N)` / nested loops with loop-invariant bounds `N`).
 *
 * When a small, stable counted loop accesses loop-invariant arrays through checked `ArrayGet`/`ArraySet` whose
 * upper bound `N` is not already known to be `<= array.length`, this pass emits a null-safe preheader guard chain:
 *
 *   1. If `N <= start` (zero iterations), jump to `slow_loop` (avoids dereferencing potentially null arrays).
 *   2. For each candidate array `a_k`:
 *      - If not proven non-null at the preheader, check `a_k == null` -> `slow_loop` (preserves exact `NullAccess`).
 *      - Read `len_k = ArraySize(a_k)`.
 *      - Check `N <= len_k - M_k` (for required margin `M_k >= 0`) -> if false, jump to `slow_loop` (preserves
 *        partial side effects, early `break`s, and exact `IndexOutOfBounds` behavior).
 *   3. If all guards succeed, jump to `fast_loop` (cloned copy of the loop).
 *
 * This pass never sets `UNCHECKED_AUX` directly: re-running `IrBoundsCheckElimination` after versioning proves and
 * marks every qualifying `ArrayGet`/`ArraySet` in `fast_loop` from the dominating preheader guards, and downstream
 * `IrNonNullFacts` elides redundant null checks in `fast_loop`.
 *
 * Skips functions with `try` regions, irreducible loops, unstable loops, loops exceeding the size budget, and loops
 * with live-out values that cannot be cleanly merged at a single all-in-loop-predecessor exit block.
 */
@:allow(compiler.ir.passes.cleanup.IrPostInlineCleanup)
class IrLoopBoundsVersioning {
	static inline final INT32_MAX = 0x7FFFFFFF;
	static inline final MAX_LOOP_BLOCKS = 8;
	static inline final MAX_LOOP_ROWS = 64;
	static inline final MAX_TOTAL_CLONED_ROWS = 192;
	static inline final MAX_GUARDS_PER_LOOP = 6;
	static inline final MAX_MARGIN = 1024;

	@:processWide("per-thread IrLoopBoundsVersioning scratch for parallel IR stages")
	static final threadWorker = new std.thread.ThreadLocal<IrLoopBoundsVersioning>();

	public static function worker():IrLoopBoundsVersioning {
		var current = threadWorker.value;
		if (current == null) {
			current = new IrLoopBoundsVersioning();
			threadWorker.value = current;
		}
		return current;
	}

	/** Standalone entry point (mainly for unit tests). Returns the number of versioned loops. */
	public static function runBody(body:IrBody, allArrayTypes:Bool = true, ?callees:IrCalleeEffects):Int {
		var graph = new IrBodyGraph().reset(body);
		var engine = worker();
		engine.run(body, graph, allArrayTypes, callees, () -> body);
		return engine.lastVersioned;
	}

	final rowBlocks:Array<Int> = [];
	final inLoopMark:Array<Int> = [];
	final seenValues:Array<Int> = [];

	var graph:IrBodyGraph = new IrBodyGraph();
	var rowsFound = false;
	var stamp = 0;
	var markStamp = 0;

	/** Induction variable match scratch. */
	var startValue = IrValueId.of(-1);

	var startOffset = 0;
	var stepSize = 1;

	public var lastVersioned = 0;

	public function new() {}

	/**
	 * Attempts to version qualifying counted loops in `body`. Calls `edit()` lazily only when a loop qualifies.
	 * Returns the edited `IrBody` if any loop was versioned, or `null` if unchanged.
	 * When non-null is returned, `shared` is left reset on the edited body.
	 */
	public function run(body:IrBody, shared:IrBodyGraph, allArrayTypes:Bool, callees:Null<IrCalleeEffects>,
			edit:() -> IrBody):Null<IrBody> {
		graph = shared;
		lastVersioned = 0;
		rowsFound = false;

		if (body.blockCount() < 2)
			return null;
		if (!body.mayContain(IrOpcode.Jump)
			|| (!body.mayContain(IrOpcode.ArrayGet) && !body.mayContain(IrOpcode.ArraySet)))
			return null;

		if (!graph.holds(body))
			graph.reset(body);
		if (graph.hasTry)
			return null;

		var loops = graph.loopForest();
		if (loops.count() == 0)
			return null;

		// Snapshot original loop headers in outer-to-inner order so we never revisit slow/fast copies.
		var origHeaders = [for (i in 0...loops.count()) loops.header(i)];
		var handledHeaders:Map<Int, Bool> = [];
		var edited:Null<IrBody> = null;
		var current = body;
		var totalClonedRows = 0;

		for (headerId in origHeaders) {
			if (handledHeaders.exists(headerId))
				continue;
			var loop = findLoopByHeader(loops, headerId);
			if (loop < 0)
				continue;

			var plan = analyzeLoop(current, loops, loop, allArrayTypes, callees, totalClonedRows);
			if (plan == null)
				continue;

			// Mark this loop and all nested loops inside it as handled before mutating.
			handledHeaders.set(headerId, true);
			for (l in 0...loops.count()) {
				var h = loops.header(l);
				if (loops.contains(loop, h))
					handledHeaders.set(h, true);
			}

			if (edited == null) {
				edited = edit();
				if (edited != current && current.edited) {
					graph.reset(edited);
					loops = graph.loopForest();
					rowsFound = false;
					loop = findLoopByHeader(loops, headerId);
					if (loop < 0)
						continue;
					plan = analyzeLoop(edited, loops, loop, allArrayTypes, callees, totalClonedRows);
					if (plan == null)
						continue;
				}
				current = edited;
			}

			applyPlan(current, loops, loop, plan);
			totalClonedRows += plan.rowCount;
			lastVersioned++;

			graph.reset(current);
			loops = graph.loopForest();
			rowsFound = false;
		}

		return edited;
	}

	static function findLoopByHeader(loops:IrLoopForest, headerId:Int):Int {
		for (i in 0...loops.count())
			if (loops.header(i) == headerId)
				return i;
		return -1;
	}

	function homeOf(body:IrBody, row:Int):Int {
		if (!rowsFound) {
			IrPassScratch.filledInts(rowBlocks, body.rowLimit(), -1);
			for (block in 0...body.blockCount()) {
				var id = body.blockId(block), at = body.firstRow(block);
				while (at >= 0) {
					rowBlocks[at] = id;
					at = body.nextRow(at);
				}
			}
			rowsFound = true;
		}
		return row >= 0 && row < rowBlocks.length ? rowBlocks[row] : -1;
	}

	function markLoopBlocks(loopBlocks:Array<Int>):Void {
		markStamp++;
		for (id in loopBlocks) {
			while (inLoopMark.length <= id)
				inLoopMark.push(0);
			inLoopMark[id] = markStamp;
		}
	}

	inline function isMarkedInLoop(id:Int):Bool
		return id >= 0 && id < inLoopMark.length && inLoopMark[id] == markStamp;

	function analyzeLoop(body:IrBody, loops:IrLoopForest, loop:Int, allArrayTypes:Bool,
			callees:Null<IrCalleeEffects>, totalClonedRows:Int):Null<VersionPlan> {
		var header = loops.header(loop);

		// 1. Collect reachable blocks in `loop` and enforce size budget + natural-loop invariants.
		var loopBlocks:Array<Int> = [];
		var rowCount = 0;
		for (id in graph.order) {
			if (!loops.contains(loop, id))
				continue;
			loopBlocks.push(id);
			if (loopBlocks.length > MAX_LOOP_BLOCKS)
				return null;
			var row = body.firstRow(graph.indexOf(id));
			while (row >= 0) {
				rowCount++;
				if (rowCount > MAX_LOOP_ROWS || totalClonedRows + rowCount > MAX_TOTAL_CLONED_ROWS)
					return null;
				var op = body.opcode(row);
				if (op == IrOpcode.BeginTry || op == IrOpcode.EndTry || op == IrOpcode.Catch)
					return null;
				if (!IrBodyBoundsCheckElimination.keepsArraysWithCallees(body, row, callees))
					return null;
				row = body.nextRow(row);
			}
		}
		if (loopBlocks.length == 0)
			return null;

		markLoopBlocks(loopBlocks);

		// Verify no non-header block has an entry from outside the loop.
		for (id in loopBlocks) {
			if (id == header)
				continue;
			for (i in 0...graph.predecessorCount(id)) {
				var pred = graph.predecessor(id, i);
				if (graph.isReachable(pred) && !isMarkedInLoop(pred))
					return null;
			}
		}

		// 2. Require a single outside predecessor `preheader` ending in `Jump(header)` or single-arm `Branch`.
		var preheader = -1;
		for (i in 0...graph.predecessorCount(header)) {
			var pred = graph.predecessor(header, i);
			if (!graph.isReachable(pred) || isMarkedInLoop(pred))
				continue;
			if (preheader >= 0)
				return null;
			preheader = pred;
		}
		if (preheader < 0)
			return null;
		var preTerm = body.terminatorRow(graph.indexOf(preheader));
		if (preTerm < 0)
			return null;
		var preOp = body.opcode(preTerm);
		if (preOp == IrOpcode.Jump) {
			if (body.successor(preTerm, 0) != header)
				return null;
		} else if (preOp == IrOpcode.Branch) {
			var yes = body.successor(preTerm, 0), no = body.successor(preTerm, 1);
			if ((yes == header) == (no == header))
				return null;
		} else {
			return null;
		}
		// Defensive: ensure preheader is not a successor of any block inside `loop`.
		for (id in loopBlocks) {
			for (s in 0...graph.successorCount(id))
				if (graph.successor(id, s) == preheader)
					return null;
		}

		// 3. Extract ascending constant-step IVs for `loop` and any nested loops inside `loop`.
		var loopIvs:Array<CountedIv> = [];
		var outerIv:Null<CountedIv> = null;
		for (sub in 0...loops.count()) {
			var subHeader = loops.header(sub);
			if (!isMarkedInLoop(subHeader))
				continue;
			var iv = findCountedIv(body, loops, loop, sub);
			if (iv != null) {
				loopIvs.push(iv);
				if (sub == loop)
					outerIv = iv;
			}
		}
		if (outerIv == null)
			return null;

		// 4. Collect candidate checked `ArrayGet`/`ArraySet` accesses inside `loop` that versioning will prove.
		var guards:Array<ArrayGuard> = [];
		for (id in loopBlocks) {
			var row = body.firstRow(graph.indexOf(id));
			while (row >= 0) {
				var op = body.opcode(row);
				if (op == IrOpcode.ArrayGet || op == IrOpcode.ArraySet) {
					if (!IrBoundsCheckElimination.unchecked(body.aux(row))) {
						var arr = body.operand(row, 0);
						var idx = body.operand(row, 1);
						if ((allArrayTypes || isRawArrayType(body.valueType(arr)))
							&& isDefinedOutsideLoop(body, arr)
							&& isInt(body, idx)) {
							matchCandidateAccess(body, loops, id, arr, idx, loopIvs, guards);
						}
					}
				}
				row = body.nextRow(row);
			}
		}
		if (guards.length == 0 || guards.length > MAX_GUARDS_PER_LOOP)
			return null;

		// 5. Find all exit blocks of `loop` and validate live-out values for SSA soundness.
		var exits:Array<Int> = [];
		var exitAllPredsInLoop:Map<Int, Bool> = [];
		for (id in loopBlocks) {
			for (s in 0...graph.successorCount(id)) {
				var succ = graph.successor(id, s);
				if (!isMarkedInLoop(succ) && !exitAllPredsInLoop.exists(succ)) {
					exits.push(succ);
					var allIn = true;
					for (p in 0...graph.predecessorCount(succ)) {
						var pred = graph.predecessor(succ, p);
						if (graph.isReachable(pred) && !isMarkedInLoop(pred)) {
							allIn = false;
							break;
						}
					}
					exitAllPredsInLoop.set(succ, allIn);
				}
			}
		}

		// Scan every reachable block outside `loop` for uses of values defined inside `loop`.
		var liveOutList:Array<IrValueId> = [];
		var liveOutExit:Map<Int, Int> = [];
		var liveOutUses:Map<Int, Array<UseSite>> = [];

		for (id in graph.order) {
			if (isMarkedInLoop(id))
				continue;
			var row = body.firstRow(graph.indexOf(id));
			while (row >= 0) {
				var op = body.opcode(row);
				var opCount = body.operandCount(row);
				for (opIdx in 0...opCount) {
					var v = body.operand(row, opIdx);
					var defRow = body.definingRow(v);
					if (defRow < 0)
						continue;
					var defBlock = homeOf(body, defRow);
					if (!isMarkedInLoop(defBlock))
						continue;
					// Existing Phi input coming directly from an in-loop predecessor is updated by addPhiInput.
					if (op == IrOpcode.Phi && isMarkedInLoop(body.auxInt(row, opIdx)))
						continue;
					var useBlock = op == IrOpcode.Phi ? body.auxInt(row, opIdx) : id;
					if (op == IrOpcode.Phi && !graph.isReachable(useBlock))
						continue;
					var chosenExit = -1;
					for (e in exits) {
						if (exitAllPredsInLoop.get(e) == true && graph.dominates(e, useBlock)) {
							chosenExit = e;
							break;
						}
					}
					if (chosenExit < 0)
						return null;
					var vId:Int = v;
					var existingExit = liveOutExit.get(vId);
					if (existingExit != null) {
						if (existingExit != chosenExit)
							return null;
					} else {
						liveOutList.push(v);
						liveOutExit.set(vId, chosenExit);
						liveOutUses.set(vId, []);
					}
					var uses = liveOutUses.get(vId);
					if (uses == null) {
						uses = [];
						liveOutUses.set(vId, uses);
					}
					uses.push({row: row, operandIndex: opIdx});
				}
				row = body.nextRow(row);
			}
		}

		return {
			header: header,
			preheader: preheader,
			loopBlocks: loopBlocks,
			rowCount: rowCount,
			outerIv: outerIv,
			guards: guards,
			exits: exits,
			liveOuts: liveOutList,
			liveOutExit: liveOutExit,
			liveOutUses: liveOutUses
		};
	}

	function isDefinedOutsideLoop(body:IrBody, value:IrValueId):Bool {
		var defRow = body.definingRow(value);
		return defRow < 0 || !isMarkedInLoop(homeOf(body, defRow));
	}

	function findCountedIv(body:IrBody, loops:IrLoopForest, outerLoop:Int, subLoop:Int):Null<CountedIv> {
		var subHeader = loops.header(subLoop);
		for (id in graph.order) {
			if (!loops.contains(subLoop, id))
				continue;
			var termRow = body.terminatorRow(graph.indexOf(id));
			if (termRow < 0 || body.opcode(termRow) != IrOpcode.Branch)
				continue;
			var yes = body.successor(termRow, 0), no = body.successor(termRow, 1);
			if (yes == no)
				continue;
			var inLoopArm:Int;
			var negated:Bool;
			if (loops.contains(subLoop, yes) && !loops.contains(subLoop, no)) {
				inLoopArm = yes;
				negated = false;
			} else if (loops.contains(subLoop, no) && !loops.contains(subLoop, yes)) {
				inLoopArm = no;
				negated = true;
			} else {
				continue;
			}
			if (inLoopArm == subHeader)
				continue;
			if (IrLoopBounds.dominatingBranchEdgeOf(body, graph, id, inLoopArm) == null)
				continue;
			if (!IrLoopBounds.dominatesAllBackEdgesOf(graph, subHeader, inLoopArm))
				continue;

			var condRow = body.definingRow(body.operand(termRow, 0));
			if (condRow < 0 || body.operandCount(condRow) != 2)
				continue;
			var op = body.opcode(condRow);
			var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
			if (!isInt(body, a) || !isInt(body, b))
				continue;

			var iv = IrValueId.of(-1);
			var limit = IrValueId.of(-1);
			if (!negated) {
				if (op == IrOpcode.Less || op == IrOpcode.UnsignedLess) {
					iv = a;
					limit = b;
				}
			} else {
				if (op == IrOpcode.LessEqual || op == IrOpcode.UnsignedLessEqual) {
					iv = b;
					limit = a;
				}
			}
			if (!iv.exists() || !limit.exists())
				continue;
			// Limit must be invariant with respect to the outer versioned loop.
			if (!isDefinedOutsideLoop(body, limit))
				continue;
			// Skip obviously empty constant loops.
			var cLim = constInt(body, limit);
			if (cLim != null && cLim <= 0)
				continue;

			if (!matchInduction(body, loops, iv, subLoop))
				continue;
			var sv = startValue, so = startOffset, step = stepSize;
			stamp++;
			if (!startsNonnegative(body, loops, sv, so, subHeader))
				continue;

			return {
				loop: subLoop,
				iv: iv,
				startValue: sv,
				startOffset: so,
				step: step,
				limit: limit,
				guardArm: inLoopArm
			};
		}
		return null;
	}

	function matchCandidateAccess(body:IrBody, loops:IrLoopForest, accessBlock:Int, arr:IrValueId, idx:IrValueId,
			loopIvs:Array<CountedIv>, guards:Array<ArrayGuard>):Void {
		// Check direct `idx == iv`, `idx == Add(iv, delta)`, or `idx == Sub(iv, k)`.
		var base = idx;
		var delta = 0;
		var def = body.definingRow(idx);
		if (def >= 0) {
			var op = body.opcode(def);
			if (op == IrOpcode.Add) {
				var c1 = constInt(body, body.operand(def, 1));
				var c0 = constInt(body, body.operand(def, 0));
				if (c1 != null && c1 >= 1 && c1 <= MAX_MARGIN) {
					base = body.operand(def, 0);
					delta = c1;
				} else if (c0 != null && c0 >= 1 && c0 <= MAX_MARGIN) {
					base = body.operand(def, 1);
					delta = c0;
				}
			} else if (op == IrOpcode.Sub) {
				var c1 = constInt(body, body.operand(def, 1));
				if (c1 != null && c1 >= 1 && c1 <= MAX_MARGIN) {
					base = body.operand(def, 0);
					delta = -c1;
				}
			}
		}

		for (info in loopIvs) {
			if (!loops.contains(info.loop, accessBlock) || !graph.dominates(info.guardArm, accessBlock))
				continue;
			var matched = false;
			var margin = 0;
			if (idx == info.iv) {
				matched = true;
				margin = info.step - 1;
			} else if (delta > 0 && base == info.iv) {
				matched = true;
				margin = delta > info.step - 1 ? delta : info.step - 1;
			} else if (delta < 0 && base == info.iv) {
				var k = -delta;
				if (startsAtLeast(body, info.startValue, info.startOffset, k)) {
					matched = true;
					margin = info.step - 1;
				}
			}
			if (!matched)
				continue;
			// Skip if limit is already `ArraySize(arr)` with margin 0 (BCE would already eliminate it if provable).
			if (margin == 0 && isArraySizeOf(body, info.limit, arr))
				return;
			var cLim = constInt(body, info.limit);
			if (cLim != null && cLim > INT32_MAX - margin)
				return;
			addGuard(guards, arr, info.limit, margin);
			return;
		}
	}

	static function addGuard(guards:Array<ArrayGuard>, arr:IrValueId, limit:IrValueId, margin:Int):Void {
		for (g in guards) {
			if (g.array == arr && g.limit == limit) {
				if (margin > g.margin)
					g.margin = margin;
				return;
			}
		}
		guards.push({array: arr, limit: limit, margin: margin});
	}

	function applyPlan(body:IrBody, loops:IrLoopForest, loop:Int, plan:VersionPlan):Void {
		body.prepareForAppend();
		markLoopBlocks(plan.loopBlocks);

		var maxBlockId = 0;
		for (b in 0...body.blockCount()) {
			var id = body.blockId(b);
			if (id > maxBlockId)
				maxBlockId = id;
		}
		var nextBlockId = maxBlockId + 1;

		// Build ordered guard steps:
		// Step 0: trip guard (`start < outerLimit`)
		// For each unique array: optional null-check block, then length-read + bound-check block(s).
		var uniqueArrays:Array<IrValueId> = [];
		for (g in plan.guards) {
			if (!uniqueArrays.contains(g.array))
				uniqueArrays.push(g.array);
		}

		var tripGuardId = nextBlockId++;
		var arrayGroups:Array<ArrayGuardGroup> = [];
		for (arr in uniqueArrays) {
			var needNull = !isKnownNonNullAtPreheader(body, arr);
			var nullBlockId = needNull ? nextBlockId++ : -1;
			var checks:Array<BoundCheckBlock> = [];
			for (g in plan.guards) {
				if (g.array == arr)
					checks.push({blockId: nextBlockId++, limit: g.limit, margin: g.margin});
			}
			arrayGroups.push({
				array: arr,
				nullBlockId: nullBlockId,
				checks: checks
			});
		}

		var fastPreheaderId = nextBlockId++;
		var slowPreheaderId = nextBlockId++;

		// Build blockMap for cloning `loopBlocks`:
		// - `blockMap[b] = clonedId` for `b in loopBlocks`
		// - `blockMap[plan.preheader] = fastPreheaderId` (rewrites header Phi's outside entry to `fastPreheaderId`)
		// - `blockMap[other] = other`
		var blockMap = [for (i in 0...maxBlockId + 1) i];
		for (b in plan.loopBlocks)
			blockMap[b] = nextBlockId++;
		blockMap[plan.preheader] = fastPreheaderId;

		// Allocate cloned SSA values for all rows defined inside `loopBlocks`.
		var valueLimit = body.valueLimit();
		var valueMap = [for (_ in 0...valueLimit) -1];
		for (b in plan.loopBlocks) {
			var row = body.firstRow(body.blockIndex(b));
			while (row >= 0) {
				var out = body.output(row);
				if (out.exists())
					valueMap[out] = (body.newValue("", body.valueTypeId(out)):Int);
				row = body.nextRow(row);
			}
		}

		// Add all newly created blocks to `body`.
		body.addBlock(body.blockCount(), tripGuardId);
		for (group in arrayGroups) {
			if (group.nullBlockId >= 0)
				body.addBlock(body.blockCount(), group.nullBlockId);
			for (chk in group.checks)
				body.addBlock(body.blockCount(), chk.blockId);
		}
		body.addBlock(body.blockCount(), fastPreheaderId);
		body.addBlock(body.blockCount(), slowPreheaderId);
		for (b in plan.loopBlocks)
			body.addBlock(body.blockCount(), blockMap[b]);

		// Clone every row of every block in `loopBlocks` into its cloned block.
		for (b in plan.loopBlocks) {
			var srcIdx = body.blockIndex(b);
			var dstIdx = body.blockIndex(blockMap[b]);
			var row = body.firstRow(srcIdx);
			while (row >= 0) {
				var copied = body.copyRow(body, row, valueMap, blockMap);
				body.linkBefore(dstIdx, -1, copied);
				row = body.nextRow(row);
			}
		}

		// Redirect preheader -> tripGuardId.
		var preIdx = body.blockIndex(plan.preheader);
		var preTerm = body.terminatorRow(preIdx);
		var pos = body.position(preTerm);
		if (body.opcode(preTerm) == IrOpcode.Jump) {
			body.setAux(preTerm, tripGuardId);
		} else {
			if (body.successor(preTerm, 0) == plan.header)
				body.setAuxInt(preTerm, 0, tripGuardId);
			else
				body.setAuxInt(preTerm, 1, tripGuardId);
		}

		// Redirect original slow header Phis from `plan.preheader` to `slowPreheaderId`.
		var slowHeaderIdx = body.blockIndex(plan.header);
		var phiRow = body.firstRow(slowHeaderIdx);
		while (phiRow >= 0 && body.opcode(phiRow) == IrOpcode.Phi) {
			for (i in 0...body.operandCount(phiRow)) {
				if (body.auxInt(phiRow, i) == plan.preheader) {
					body.redirectPhiInput(phiRow, i, slowPreheaderId);
					break;
				}
			}
			phiRow = body.nextRow(phiRow);
		}

		// Update existing Phis in exit blocks to also accept incoming edges from the cloned fast loop.
		for (exitId in plan.exits) {
			var exitIdx = body.blockIndex(exitId);
			var row = body.firstRow(exitIdx);
			while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
				var origCount = body.operandCount(row);
				for (i in 0...origCount) {
					var pred = body.auxInt(row, i);
					if (isMarkedInLoop(pred)) {
						var val = body.operand(row, i);
						var mapped = (val:Int) < valueMap.length && valueMap[val] >= 0
							? IrValueId.of(valueMap[val]) : val;
						body.addPhiInput(row, blockMap[pred], mapped);
					}
				}
				row = body.nextRow(row);
			}
		}

		// Insert merge Phis for live-out values defined inside `loop` and rewrite outside uses.
		for (v in plan.liveOuts) {
			var vId:Int = v;
			var exitId = plan.liveOutExit.get(vId);
			if (exitId == null)
				continue;
			var exitIdx = body.blockIndex(exitId);
			var vMerge = body.newValue("", body.valueTypeId(v));
			var vClone = IrValueId.of(valueMap[vId]);

			body.beginRow();
			var intStart = -1;
			for (p in 0...graph.predecessorCount(exitId)) {
				var pred = graph.predecessor(exitId, p);
				if (!graph.isReachable(pred))
					continue;
				body.pushOperand(v);
				var idx = body.pushInt(pred);
				if (intStart < 0)
					intStart = idx;
				body.pushOperand(vClone);
				body.pushInt(blockMap[pred]);
			}
			var mergePhi = body.endRow(IrOpcode.Phi, vMerge, intStart, IrPosition.ofInt(0));
			body.linkAfter(exitIdx, -1, mergePhi);

			var uses = plan.liveOutUses.get(vId);
			if (uses != null) {
				for (u in uses)
					body.setOperand(u.row, u.operandIndex, vMerge);
			}
		}

		// Build ordered guard chain targets so each guard knows its `nextOnPass` block id.
		var chainBlocks:Array<Int> = [];
		for (group in arrayGroups) {
			if (group.nullBlockId >= 0)
				chainBlocks.push(group.nullBlockId);
			for (chk in group.checks)
				chainBlocks.push(chk.blockId);
		}
		chainBlocks.push(fastPreheaderId);

		var i32Type = body.typeId(IrType.I32);
		var boolType = body.typeId(IrType.Bool);

		// Emit trip guard (`start < outerLimit` -> chainBlocks[0], else slowPreheaderId).
		var tripIdx = body.blockIndex(tripGuardId);
		var outerIv = plan.outerIv;
		var tripStart = outerIv.startValue;
		if (outerIv.startOffset != 0) {
			var cStart = constInt(body, outerIv.startValue);
			if (cStart != null && cStart < INT32_MAX)
				tripStart = emitConstInt(body, tripIdx, cStart + outerIv.startOffset, i32Type, pos);
		}
		var hasTrips = emitBinary(body, tripIdx, IrOpcode.Less, tripStart, outerIv.limit, boolType, pos);
		emitBranch(body, tripIdx, hasTrips, chainBlocks[0], slowPreheaderId, pos);

		// Emit per-array null check and bound check blocks.
		var chainCursor = 0;
		for (group in arrayGroups) {
			if (group.nullBlockId >= 0) {
				var nextOnPass = chainBlocks[++chainCursor];
				var nullIdx = body.blockIndex(group.nullBlockId);
				var nullConst = emitNullary(body, nullIdx, IrOpcode.ConstNull, 0, body.valueTypeId(group.array), pos);
				var isNull = emitBinary(body, nullIdx, IrOpcode.Equal, group.array, nullConst, boolType, pos);
				emitBranch(body, nullIdx, isNull, slowPreheaderId, nextOnPass, pos);
			}
			var lenVal = IrValueId.of(-1);
			for (chk in group.checks) {
				var nextOnPass = chainBlocks[++chainCursor];
				var chkIdx = body.blockIndex(chk.blockId);
				if (!lenVal.exists())
					lenVal = emitUnary(body, chkIdx, IrOpcode.ArraySize, group.array, 0, i32Type, pos);
				var ok:IrValueId;
				var cLimit = constInt(body, chk.limit);
				if (cLimit != null) {
					var req = emitConstInt(body, chkIdx, cLimit + chk.margin, i32Type, pos);
					ok = emitBinary(body, chkIdx, IrOpcode.LessEqual, req, lenVal, boolType, pos);
				} else if (chk.margin == 0) {
					ok = emitBinary(body, chkIdx, IrOpcode.LessEqual, chk.limit, lenVal, boolType, pos);
				} else if (chk.margin == 1) {
					ok = emitBinary(body, chkIdx, IrOpcode.Less, chk.limit, lenVal, boolType, pos);
				} else {
					var mConst = emitConstInt(body, chkIdx, chk.margin, i32Type, pos);
					var adjLen = emitBinary(body, chkIdx, IrOpcode.Sub, lenVal, mConst, i32Type, pos);
					ok = emitBinary(body, chkIdx, IrOpcode.LessEqual, chk.limit, adjLen, boolType, pos);
				}
				emitBranch(body, chkIdx, ok, nextOnPass, slowPreheaderId, pos);
			}
		}

		// Emit fastPreheader -> cloned header and slowPreheader -> original header.
		emitJump(body, body.blockIndex(fastPreheaderId), blockMap[plan.header], pos);
		emitJump(body, body.blockIndex(slowPreheaderId), plan.header, pos);
	}

	// ---- Induction & bound helpers (mirroring IrBoundsCheckElimination) ----

	function leadingPhiOf(body:IrBody, row:Int, blockId:Int):Bool {
		var at = body.firstRow(graph.indexOf(blockId));
		while (at >= 0 && body.opcode(at) == IrOpcode.Phi) {
			if (at == row)
				return true;
			at = body.nextRow(at);
		}
		return false;
	}

	function matchInduction(body:IrBody, loops:IrLoopForest, index:IrValueId, loop:Int):Bool {
		var phi = index, preincrement = false, row = body.definingRow(index);
		if (row >= 0 && body.opcode(row) == IrOpcode.Add) {
			if (isOne(body, body.operand(row, 1))) {
				phi = body.operand(row, 0);
				preincrement = true;
			} else if (isOne(body, body.operand(row, 0))) {
				phi = body.operand(row, 1);
				preincrement = true;
			}
		}
		row = body.definingRow(phi);
		if (row < 0 || body.opcode(row) != IrOpcode.Phi || !isInt(body, phi)
			|| !leadingPhiOf(body, row, loops.header(loop)))
			return false;

		var start = IrValueId.of(-1), offset = 0, maxStep = 0;
		for (input in 0...body.operandCount(row)) {
			var predBlock = body.auxInt(row, input);
			if (!graph.isReachable(predBlock))
				continue;
			var value = body.operand(row, input);
			if (!loops.contains(loop, predBlock)) {
				var initial = value, initialOffset = 0;
				if (preincrement) {
					var def = body.definingRow(initial);
					switch def < 0 ? IrOpcode.Phi : body.opcode(def) {
						case IrOpcode.Sub if (isOne(body, body.operand(def, 1))):
							initial = body.operand(def, 0);
						default:
							initialOffset = 1;
					}
				}
				if (start.exists() && (start != initial || offset != initialOffset))
					return false;
				start = initial;
				offset = initialOffset;
			} else if (preincrement) {
				if (value != index)
					return false;
				if (maxStep < 1)
					maxStep = 1;
			} else {
				var edgeStep = matchPostIncStep(body, loops, loop, index, value, 0);
				if (edgeStep < 0)
					return false;
				if (edgeStep > maxStep)
					maxStep = edgeStep;
			}
		}
		if (maxStep <= 0 || !start.exists())
			return false;
		startValue = start;
		startOffset = offset;
		stepSize = maxStep;
		return true;
	}

	function matchPostIncStep(body:IrBody, loops:IrLoopForest, loop:Int, index:IrValueId, value:IrValueId,
			depth:Int):Int {
		if (value == index)
			return 0;
		var def = body.definingRow(value);
		if (def < 0)
			return -1;
		var op = body.opcode(def);
		if (op == IrOpcode.Add) {
			var op0 = body.operand(def, 0), op1 = body.operand(def, 1);
			if (op0 == index) {
				var k = constInt(body, op1);
				return k != null && k >= 1 && k <= MAX_MARGIN ? k : -1;
			}
			if (op1 == index) {
				var k = constInt(body, op0);
				return k != null && k >= 1 && k <= MAX_MARGIN ? k : -1;
			}
			return -1;
		}
		if (depth == 0 && op == IrOpcode.Phi && body.operandCount(def) >= 2) {
			var phiBlock = homeOf(body, def);
			if (phiBlock < 0 || phiBlock == loops.header(loop) || !loops.contains(loop, phiBlock))
				return -1;
			var best = 0;
			var any = false;
			for (i in 0...body.operandCount(def)) {
				var pred = body.auxInt(def, i);
				if (!graph.isReachable(pred))
					continue;
				if (graph.dominates(phiBlock, pred))
					return -1;
				any = true;
				var s = matchPostIncStep(body, loops, loop, index, body.operand(def, i), 1);
				if (s < 0)
					return -1;
				if (s > best)
					best = s;
			}
			return any ? best : -1;
		}
		return -1;
	}

	function startsNonnegative(body:IrBody, loops:IrLoopForest, value:IrValueId, offset:Int, header:Int):Bool {
		if (offset == 0)
			return isNonnegative(body, loops, value, header);
		var literal = constInt(body, value);
		if (literal != null)
			return literal < INT32_MAX && literal + offset >= 0;
		return isBoundedOuterCounter(body, loops, value, header);
	}

	function isNonnegative(body:IrBody, loops:IrLoopForest, value:IrValueId, atBlock:Int):Bool {
		if (isTriviallyNonnegative(body, value))
			return true;
		var id:Int = value;
		while (seenValues.length <= id)
			seenValues.push(0);
		if (seenValues[id] == stamp)
			return false;
		seenValues[id] = stamp;

		// Dominating guard proving `value >= 0`.
		var target = atBlock;
		while (target >= 0) {
			var guard = graph.immediateDominator(target);
			if (guard < 0 || guard == target)
				break;
			var branch = IrLoopBounds.dominatingBranchEdgeOf(body, graph, guard, target);
			if (branch != null) {
				var condRow = body.definingRow(body.operand(branch.termRow, 0));
				if (condRow >= 0 && body.operandCount(condRow) == 2) {
					var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
					if (isInt(body, a) && isInt(body, b)
						&& branchProvesAtLeast(body, body.opcode(condRow), a, b, value, 0, branch.negated))
						return true;
				}
			}
			target = guard;
		}

		// Nested `outerIv + 1` where `outerIv` is a bounded outer loop counter.
		var row = body.definingRow(value);
		if (row >= 0 && body.opcode(row) == IrOpcode.Add) {
			if (isOne(body, body.operand(row, 1)))
				return isBoundedOuterCounter(body, loops, body.operand(row, 0), atBlock);
			if (isOne(body, body.operand(row, 0)))
				return isBoundedOuterCounter(body, loops, body.operand(row, 1), atBlock);
		}
		return isBoundedOuterCounter(body, loops, value, atBlock);
	}

	function isBoundedOuterCounter(body:IrBody, loops:IrLoopForest, value:IrValueId, atBlock:Int):Bool {
		var loop = loops.loopOf(atBlock);
		while (loop >= 0) {
			if (matchInduction(body, loops, value, loop) && stepSize == 1
				&& startsNonnegative(body, loops, startValue, startOffset, loops.header(loop))
				&& hasSignedUpperBound(body, loops, value, atBlock, loop))
				return true;
			loop = loops.parent(loop);
		}
		return false;
	}

	function hasSignedUpperBound(body:IrBody, loops:IrLoopForest, value:IrValueId, atBlock:Int, loop:Int):Bool {
		var header = loops.header(loop);
		for (id in graph.order) {
			if (!loops.contains(loop, id))
				continue;
			var termRow = body.terminatorRow(graph.indexOf(id));
			if (termRow < 0 || body.opcode(termRow) != IrOpcode.Branch)
				continue;
			var yes = body.successor(termRow, 0), no = body.successor(termRow, 1);
			if (yes == no)
				continue;
			var inLoopArm:Int;
			var negated:Bool;
			if (loops.contains(loop, yes) && !loops.contains(loop, no)) {
				inLoopArm = yes;
				negated = false;
			} else if (loops.contains(loop, no) && !loops.contains(loop, yes)) {
				inLoopArm = no;
				negated = true;
			} else {
				continue;
			}
			if (inLoopArm == header || !graph.dominates(inLoopArm, atBlock)
				|| IrLoopBounds.dominatingBranchEdgeOf(body, graph, id, inLoopArm) == null
				|| !IrLoopBounds.dominatesAllBackEdgesOf(graph, header, inLoopArm))
				continue;
			var condRow = body.definingRow(body.operand(termRow, 0));
			if (condRow < 0 || body.operandCount(condRow) != 2)
				continue;
			var op = body.opcode(condRow);
			var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
			if (!isInt(body, a) || !isInt(body, b))
				continue;
			if ((!negated && op == IrOpcode.Less && a == value)
				|| (negated && op == IrOpcode.LessEqual && b == value))
				return true;
		}
		return false;
	}

	static function startsAtLeast(body:IrBody, value:IrValueId, offset:Int, minVal:Int):Bool {
		var literal = constInt(body, value);
		return literal != null && (offset == 0 || literal < INT32_MAX) && literal + offset >= minVal;
	}

	static function isTriviallyNonnegative(body:IrBody, value:IrValueId):Bool {
		var c = constInt(body, value);
		if (c != null)
			return c >= 0;
		var row = body.definingRow(value);
		if (row < 0)
			return false;
		return switch body.opcode(row) {
			case IrOpcode.ArraySize: true;
			case IrOpcode.BitAnd:
				var a = constInt(body, body.operand(row, 0));
				if (a != null && a >= 0) true;
				else {
					var b = constInt(body, body.operand(row, 1));
					b != null && b >= 0;
				}
			case IrOpcode.UnsignedShiftRight:
				var s = constInt(body, body.operand(row, 1));
				s != null && s >= 1 && s <= 31;
			default: false;
		};
	}

	static function branchProvesAtLeast(body:IrBody, op:IrOpcode, a:IrValueId, b:IrValueId, value:IrValueId,
			minVal:Int, negated:Bool):Bool {
		if (!negated) {
			if (op == IrOpcode.LessEqual && b == value) {
				var c = constInt(body, a);
				if (c != null && c >= minVal)
					return true;
			}
			if (op == IrOpcode.Less && b == value) {
				var c = constInt(body, a);
				if (c != null && c >= minVal - 1)
					return true;
			}
			if (op == IrOpcode.Equal) {
				if (a == value) {
					var c = constInt(body, b);
					if (c != null && c >= minVal)
						return true;
				} else if (b == value) {
					var c = constInt(body, a);
					if (c != null && c >= minVal)
						return true;
				}
			}
		} else {
			if (op == IrOpcode.Less && a == value) {
				var c = constInt(body, b);
				if (c != null && c >= minVal)
					return true;
			}
			if (op == IrOpcode.LessEqual && a == value) {
				var c = constInt(body, b);
				if (c != null && c >= minVal - 1)
					return true;
			}
		}
		return false;
	}

	static function isKnownNonNullAtPreheader(body:IrBody, arr:IrValueId):Bool {
		var def = body.definingRow(arr);
		if (def >= 0) {
			if (body.opcode(def) == IrOpcode.Call
				&& (body.symbol(def).flags & (IrSymbol.FLAG_ALLOCATES_ARRAY | IrSymbol.FLAG_NON_NULL_RETURN)) != 0)
				return true;
		}
		return false;
	}

	static inline function isArraySizeOf(body:IrBody, value:IrValueId, array:IrValueId):Bool {
		var row = body.definingRow(value);
		return row >= 0 && body.opcode(row) == IrOpcode.ArraySize && body.operand(row, 0) == array;
	}

	static inline function isOne(body:IrBody, value:IrValueId):Bool {
		var c = constInt(body, value);
		return c != null && c == 1;
	}

	static function constInt(body:IrBody, value:IrValueId):Null<Int> {
		var row = body.definingRow(value);
		if (row < 0)
			return null;
		return body.opcode(row) == IrOpcode.ConstInt ? body.aux(row) : null;
	}

	static inline function isRawArrayType(type:IrType):Bool
		return switch type {
			case Array(I32), Array(F64): true;
			default: false;
		};

	static inline function isInt(body:IrBody, value:IrValueId):Bool
		return switch body.valueType(value) {
			case I32: true;
			default: false;
		};

	// ---- IR emission helpers ----

	static function emitConstInt(body:IrBody, blockIdx:Int, value:Int, i32Type:Int, pos:IrPosition):IrValueId
		return emitNullary(body, blockIdx, IrOpcode.ConstInt, value, i32Type, pos);

	static function emitNullary(body:IrBody, blockIdx:Int, opcode:IrOpcode, aux:Int, typeId:Int,
			pos:IrPosition):IrValueId {
		var out = body.newValue("", typeId);
		body.beginRow();
		body.linkBefore(blockIdx, -1, body.endRow(opcode, out, aux, pos));
		return out;
	}

	static function emitUnary(body:IrBody, blockIdx:Int, opcode:IrOpcode, a:IrValueId, aux:Int, typeId:Int,
			pos:IrPosition):IrValueId {
		var out = body.newValue("", typeId);
		body.beginRow();
		body.pushOperand(a);
		body.linkBefore(blockIdx, -1, body.endRow(opcode, out, aux, pos));
		return out;
	}

	static function emitBinary(body:IrBody, blockIdx:Int, opcode:IrOpcode, a:IrValueId, b:IrValueId, typeId:Int,
			pos:IrPosition):IrValueId {
		var out = body.newValue("", typeId);
		body.beginRow();
		body.pushOperand(a);
		body.pushOperand(b);
		body.linkBefore(blockIdx, -1, body.endRow(opcode, out, 0, pos));
		return out;
	}

	static function emitBranch(body:IrBody, blockIdx:Int, cond:IrValueId, yes:Int, no:Int, pos:IrPosition):Void {
		body.beginRow();
		body.pushOperand(cond);
		var arms = body.pushInt(yes);
		body.pushInt(no);
		body.linkBefore(blockIdx, -1, body.endRow(IrOpcode.Branch, IrValueId.of(-1), arms, pos));
	}

	static function emitJump(body:IrBody, blockIdx:Int, target:Int, pos:IrPosition):Void {
		body.beginRow();
		body.linkBefore(blockIdx, -1, body.endRow(IrOpcode.Jump, IrValueId.of(-1), target, pos));
	}
}

private typedef CountedIv = {
	final loop:Int;
	final iv:IrValueId;
	final startValue:IrValueId;
	final startOffset:Int;
	final step:Int;
	final limit:IrValueId;
	final guardArm:Int;
}

private typedef ArrayGuard = {
	final array:IrValueId;
	final limit:IrValueId;
	var margin:Int;
}

private typedef BoundCheckBlock = {
	final blockId:Int;
	final limit:IrValueId;
	final margin:Int;
}

private typedef ArrayGuardGroup = {
	final array:IrValueId;
	final nullBlockId:Int;
	final checks:Array<BoundCheckBlock>;
}

private typedef UseSite = {
	final row:Int;
	final operandIndex:Int;
}

private typedef VersionPlan = {
	final header:Int;
	final preheader:Int;
	final loopBlocks:Array<Int>;
	final rowCount:Int;
	final outerIv:CountedIv;
	final guards:Array<ArrayGuard>;
	final exits:Array<Int>;
	final liveOuts:Array<IrValueId>;
	final liveOutExit:Map<Int, Int>;
	final liveOutUses:Map<Int, Array<UseSite>>;
}
