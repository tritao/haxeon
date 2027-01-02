package compiler.ir.passes;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrMethodResolution;
import compiler.ir.passes.IrInlinePolicy.IrInlineBudget;
import compiler.ir.passes.IrInliner.IrInlineCallee;
import compiler.ir.passes.IrInliner.IrInlinedForm;
import compiler.ir.passes.cleanup.IrCopyElision;
import compiler.ir.passes.cleanup.IrLoadStoreForwarding;
import compiler.ir.passes.cleanup.IrStrengthReduction;
import compiler.ir.passes.scalars.IrScalarReplacement;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.passes.values.IrValuePhiScalarization;
import compiler.ir.reuse.IrStageMemos;
import compiler.query.QueryKind.QueryRead;

/**
 * SCC-acyclic wave-parallel execution for `IrInliner`: cold builds (`finishColdWaves`) and memoized builds
 * (`finishMemoizedWaves`). Workers never mutate shared session state; memos and finished forms commit on the main thread
 * in deterministic caller order.
 */
@:allow(compiler.ir.passes)
class IrInlineWave {
	/**
	 * The functions by their depth in the acyclic graph of calls to candidates across components, so that a function of one wave
	 * only inlines callees of the waves before it. There are as many waves as the graph is deep: a function left out of them would
	 * be inlined on the main thread alone.
	 */
	static function wavesByDepth(inliner:IrInliner, resolved:IrMethodResolution):Array<Array<Int>> {
		var count = inliner.functions.length,
			levels:Array<Int> = [for (_ in 0...count) -1],
			inProgress:Array<Bool> = [for (_ in 0...count) false];
		function levelOf(id:Int):Int {
			var known = levels[id];
			// No cycle crosses components. Were there one, a wave leaves a caller of an unfinished callee to the serial pass.
			if (known >= 0 || inProgress[id])
				return known;
			inProgress[id] = true;
			var maxChild = -1, record = inliner.edgesOf(id), component = inliner.components[id];
			for (i in 0...record.siteCount()) {
				var site = record.siteAt(i);
				var target = if (site >= 0) inliner.functionId(site) else {
					var method = -site - 1,
						callee = resolveMethodReadOnly(resolved, record.receiverAt(method),
							record.methodNameAt(method));
					callee == null ? -1 : inliner.idOfName(callee);
				};
				if (target >= 0 && inliner.components[target] != component && inliner.isCandidate(target)) {
					var level = levelOf(target);
					if (level > maxChild)
						maxChild = level;
				}
			}
			return levels[id] = maxChild + 1;
		}
		var waves:Array<Array<Int>> = [];
		for (id in 0...count) {
			var level = levelOf(id);
			while (waves.length <= level)
				waves.push([]);
			waves[level].push(id);
		}
		return waves;
	}

	/**
	 * Cold-build wave-parallel inlining, in the waves of `wavesByDepth`. Both single-threaded and multi-threaded
	 * runs execute the exact same wave order, keeping `.hl` output byte-identical across thread counts.
	 */
	static function finishColdWaves(inliner:IrInliner, threads:Int):Void {
		final resolved:IrMethodResolution = inliner.methodResolution();
		resolved.materializeById(inliner.programIndex);
		for (object in inliner.program.objects)
			resolved.subtreeOf(object.name);
		var prePackets = inliner.packetNames();
		var waves = wavesByDepth(inliner, resolved);
		var waveCallees = new IrWaveCopyElisionCallees(inliner.idsByKey, inliner.pristine, resolved,
			IrInliner.MaxSubclassWalk),
			workers = [for (_ in 0...threads) new IrWaveWorker(inliner.table)],
			workerLock = new std.thread.Mutex(),
			waveBodies:Array<Null<IrBody>> = [],
			waveUnchanged:Array<Bool> = [];
		for (wave in waves) {
			var waveCount = wave.length;
			waveBodies.resize(waveCount);
			waveUnchanged.resize(waveCount);
			for (pos in 0...waveCount) {
				waveBodies[pos] = null;
				waveUnchanged[pos] = false;
			}
			if (threads > 1 && waveCount >= 32) {
				var nextWorker = 0;
				compiler.core.Parallel.forEachWith(waveCount, threads, () -> {
					workerLock.acquire();
					var worker = workers[nextWorker++];
					workerLock.release();
					return worker;
				}, (pos, worker) -> {
					if (finishColdOne(inliner, wave[pos], worker, resolved, prePackets, waveCallees)) {
						waveBodies[pos] = worker.lastBody;
						waveUnchanged[pos] = worker.lastUnchanged;
						worker.lastBody = null;
					}
				});
			} else {
				var worker = workers[0];
				for (pos in 0...waveCount)
					if (finishColdOne(inliner, wave[pos], worker, resolved, prePackets, waveCallees)) {
						waveBodies[pos] = worker.lastBody;
						waveUnchanged[pos] = worker.lastUnchanged;
						worker.lastBody = null;
					}
			}
			for (pos in 0...waveCount) {
				var body = waveBodies[pos];
				if (body != null) {
					var id = wave[pos];
					inliner.done[id] = body;
					inliner.finished[id] = true;
					inliner.sourceUnchanged[id] = waveUnchanged[pos];
					inliner.splices[id] = IrInlinePolicy.spliceRuleOf(body);
					waveBodies[pos] = null;
				}
			}
		}
	}

	static function resolveMethodReadOnly(resolved:IrMethodResolution, receiver:IrType, method:String):Null<String> {
		var typeName = switch receiver {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: return null;
		};
		return resolved.subtreeSizeReadOnly(typeName) > IrInliner.MaxSubclassWalk
			? null : resolved.uniqueImplementationReadOnly(typeName, method);
	}

	static function resolveMethodReadOnlyById(resolved:IrMethodResolution, receiver:IrType, receiverId:SymbolId,
			methodSym:IrSymbol):Null<String> {
		if (!receiver.match(Obj(_)) || receiverId.isNone())
			return null;
		return resolved.subtreeSizeReadOnlyById(receiverId) > IrInliner.MaxSubclassWalk
			? null : resolved.uniqueImplementationReadOnlyById(receiverId, methodSym);
	}

	static function finishColdOne(inliner:IrInliner, id:Int, worker:IrWaveWorker, resolved:IrMethodResolution,
			prePackets:compiler.core.Symbol.SymbolMap<Bool>, waveCallees:IrWaveCopyElisionCallees):Bool {
		var source = inliner.functions[id].encodedBody(),
			scratch = IrPassScratch.worker(),
			canSkipInline = source.name.startsWith("__")
				|| compiler.ir.passes.objects.IrInterfaceDispatch.isEntryKind(source.kind);
		// Pre-scan original rows before mutating `source`: if any inlinable callee is not yet finished, defer to sequential pass.
		var foundInline = false;
		if (inliner.allowInline && !canSkipInline) {
			for (block in 0...source.blockCount()) {
				var row = source.firstRow(block);
				while (row >= 0) {
					var op = source.opcode(row);
					if (op == IrOpcode.StaticClosure || op == IrOpcode.InstanceClosure) {
						var target = inliner.functionId(source.aux(row));
						if (target >= 0 && inliner.components[id] != inliner.components[target]
							&& inliner.isCandidate(target)
							&& !inliner.finished[target])
							return false;
					} else {
						var status = checkWaveCallee(inliner, id, source, row, resolved);
						if (status < 0)
							return false;
						if (status > 0)
							foundInline = true;
					}
					row = source.nextRow(row);
				}
			}
		}
		var working = IrBodyEdit.acquireBody(source, scratch.bodyBuilder, false, !inliner.ownsSource(id)),
			body = working,
			before = body.edits;
		if (inliner.allowInline) {
			if (!canSkipInline)
				body = inlineCallsWave(inliner, id, body, foundInline, worker, resolved, prePackets, waveCallees);
		} else if (inliner.profile.packedValueFields)
			IrScalarReplacement.runBody(body, inliner.table, scratch, false, true);
		if (inliner.loadStoreForwarding)
			IrLoadStoreForwarding.runBody(body, inliner.table, scratch);
		if (inliner.strengthReduction)
			IrStrengthReduction.runBody(body);
		worker.lastBody = body;
		worker.lastUnchanged = body == working && body.edits == before;
		return true;
	}

	/** Returns -1 if a candidate callee is not finished yet (defer), 0 if not inlinable, 1 if inlinable and ready. */
	static function checkWaveCallee(inliner:IrInliner, callerId:Int, body:IrBody, row:Int,
			resolved:IrMethodResolution):Int {
		var id = waveCalleeId(inliner, callerId, body, row, resolved);
		if (id < 0)
			return 0;
		if (!inliner.finished[id])
			return -1;
		return inliner.done[id] != null && IrInlinePolicy.splicesAt(inliner.splices[id], inliner.done[id], body, row)
			? 1 : 0;
	}

	static function waveCalleeId(inliner:IrInliner, callerId:Int, body:IrBody, row:Int,
			resolved:IrMethodResolution):Int {
		var id = -1;
		switch body.opcode(row) {
			case IrOpcode.Call:
				id = inliner.functionId(body.aux(row));
			case IrOpcode.MethodCall:
				var receiver = body.operand(row, 0);
				var target = resolveMethodReadOnlyById(resolved, body.valueType(receiver), body.valueSymbolId(receiver),
					IrSymbol.at(body.aux(row) >> 1));
				if (target != null)
					id = inliner.idOfName(target);
			default:
		}
		if (id < 0 || inliner.components[callerId] == inliner.components[id])
			return -1;
		var original = inliner.functions[id], count = body.operandCount(row);
		if (!inliner.isCandidate(id) || original.arguments.length != count)
			return -1;
		for (index in 0...count)
			if (!IrInlinePolicy.bindable(body.valueType(body.operand(row, index)), original.arguments[index].type))
				return -1;
		return id;
	}

	static function calleeOfWave(inliner:IrInliner, callerId:Int, body:IrBody, row:Int,
			resolved:IrMethodResolution):Null<IrBody> {
		var id = waveCalleeId(inliner, callerId, body, row, resolved);
		if (id < 0 || !inliner.finished[id]
			|| !IrInlinePolicy.splicesAt(inliner.splices[id], inliner.done[id], body, row))
			return null;
		return inliner.done[id];
	}

	static function inlineCallsWave(inliner:IrInliner, callerId:Int, body:IrBody, foundInline:Bool, worker:IrWaveWorker,
			resolved:IrMethodResolution, prePackets:compiler.core.Symbol.SymbolMap<Bool>,
			waveCallees:IrWaveCopyElisionCallees):IrBody {
		var found = foundInline;
		if (!found)
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0 && !found) {
					switch body.opcode(row) {
						case IrOpcode.CallClosure if (IrInlinePolicy.closureTarget(body, row) >= 0):
							found = true;
						case IrOpcode.ValueInit:
							var object =
								inliner.table.get(compiler.ir.IrTypeTools
								.valueObjectName(body.valueType(body.output(row))));
							if (object != null && object.isValue)
								found = true;
						default:
					}
					row = body.nextRow(row);
				}
				if (found)
					break;
			}
		var didWork = found || IrCopyElision.hasCopiesBody(body);
		var expanded = false, removedInstanceClosure = false, scratch = IrPassScratch.worker();
		if (didWork) {
			var nextBlock = 0;
			for (block in 0...body.blockCount())
				if (body.blockId(block) >= nextBlock)
					nextBlock = body.blockId(block) + 1;
			var ownRows = body.rowLimit(),
				index = 0,
				from = -1,
				budget = new IrInlineBudget(body, inliner.profile.cInlinesCalls);
			while (index < body.blockCount()) {
				var call = -1, callee:Null<IrBody> = null;
				var row = from >= 0 ? from : body.firstRow(index);
				from = -1;
				while (row >= 0) {
					var made = false, moves = false;
					if (body.opcode(row) == IrOpcode.CallClosure) {
						var def = IrInlinePolicy.closureTarget(body, row);
						if (def >= 0) {
							moves = IrInlinePolicy.usedOnce(body, body.output(def));
							row = IrInlinePolicy.devirtualizeClosureCall(body, index, row, def);
							made = true;
						}
					}
					callee = made || row < ownRows ? calleeOfWave(inliner, callerId, body, row, resolved) : null;
					if (callee != null && budget.admits(body, index, row, callee, made, moves)) {
						call = row;
						break;
					}
					callee = null;
					row = body.nextRow(row);
				}
				if (callee == null) {
					index++;
					continue;
				}
				budget.take();
				if (IrInlinePolicy.isStraightLine(callee)) {
					var before = body.previousRow(call);
					scratch.callExpansion.splice(body, index, call, callee, inliner.needsReceiverCheck(body, call),
						inliner.profile.inlineRecords);
					// Rescan the block while the budget lasts: a call it passed over may have a fresh argument now. Once it is spent only
					// calls after this one can still be admitted, and a rescan per call would be quadratic in a large block.
					if (budget.spent())
						from = before >= 0 ? body.nextRow(before) : body.firstRow(index);
					continue;
				}
				nextBlock = scratch.callExpansion.expand(body, index, call, callee, nextBlock,
					inliner.needsReceiverCheck(body, call), inliner.profile.inlineRecords);
				budget.onExpand();
				expanded = true;
				index++;
			}
			body.sweepAliases();
			IrInlinePolicy.foldClosureNullTests(body);
			removedInstanceClosure = IrInlinePolicy.removeDeadClosures(body, scratch);
		}
		if (inliner.release && IrInlinePolicy.selfInlineOnce(body, inliner.table, scratch,
			inliner.profile, (b, r) -> {
				var receiver = b.operand(r, 0);
				return resolveMethodReadOnlyById(resolved, b.valueType(receiver), b.valueSymbolId(receiver),
					IrSymbol.at(b.aux(r) >> 1)) == b.name;
			})) {
			expanded = true;
			didWork = true;
		}
		if (!didWork)
			return body;
		if (expanded)
			body = IrValuePhiScalarization.runBody(body, inliner.table, worker.layout, prePackets, scratch);
		inliner.takeApart(body, inliner.table, scratch, removedInstanceClosure, expanded);
		IrCopyElision.runBody(body, waveCallees, scratch);
		return body;
	}

	/** How many callers deep `finishMemoizedWaves` follows the readers of a changed function when it counts its work. */
	static inline final DIRTY_READER_DEPTH = 3;

	/**
	 * Memoized wave-parallel inlining for cold compile-server builds and large signature edits (`>= 64` dirty functions):
	 * runs the exact same SCC-acyclic wave layering as `finishColdWaves`, keeps 1-file body edits on the serial path with
	 * zero overhead, freezes bodies and records dependencies on workers, then commits memos on the main thread
	 * in deterministic caller order.
	 */
	static function finishMemoizedWaves(inliner:IrInliner, threads:Int):Void {
		var queries = inliner.queries, memos = inliner.memos;
		if (queries == null || memos == null)
			return;
		// What is inlined again is counted before any memo is verified: a function whose source changed, and one whose memo read
		// the form or the signature of such a function, a few callers deep. A declaration edit changes few sources and the forms
		// of all that splice them; a reader counted here whose callee comes out as it was costs only the waves' preparation.
		var count = inliner.functions.length, dirtyCount = 0, forms = queries.forms, callees = queries.callees;
		var dirty:Array<Bool> = [for (_ in 0...count) false];
		for (id in 0...count)
			if (!queries.madeFrom(inliner.slots[id], inliner.functions[id].version)) {
				dirty[id] = true;
				dirtyCount++;
			}
		var depth = 0, grew = dirtyCount > 0;
		while (grew && dirtyCount < 64 && depth++ < DIRTY_READER_DEPTH) {
			grew = false;
			for (id in 0...count) {
				if (dirty[id])
					continue;
				var slot = inliner.slots[id];
				for (position in 0...forms.readsMade(slot)) {
					var read = forms.readMade(slot, position), of = QueryRead.kind(read);
					if (of != forms.index && of != callees.index)
						continue;
					var readSlot = QueryRead.key(read),
						key = of == forms.index ? forms.keyOf(readSlot) : callees.keyOf(readSlot),
						callee = key < 0 ? -1 : inliner.idOfKey(key);
					if (callee >= 0 && dirty[callee]) {
						dirty[id] = true;
						dirtyCount++;
						grew = true;
						break;
					}
				}
				if (dirtyCount >= 64)
					break;
			}
		}
		if (dirtyCount < 64)
			return;
		final resolved:IrMethodResolution = inliner.methodResolution();
		resolved.materializeById(inliner.programIndex);
		resolved.readySubtrees();
		for (parent in inliner.subclasses.keys())
			resolved.subtreeOf(parent);
		// A source the session holds decoded is frozen here, before the waves read it. One it holds packed stays packed until a
		// wave is about to inline its function or a caller of it (`decodeSource`): a declaration edit inlines few of them again.
		for (id in 0...count)
			if (inliner.functions[id].bodyDecoded())
				inliner.sourceBody(inliner.functions[id]);
		var prePackets = inliner.packetNames();
		var waves = wavesByDepth(inliner, resolved);
		var workers = [
			for (_ in 0...threads)
				new IrMemoWaveWorker(inliner.objects, inliner.subclasses, inliner.idsByKey, inliner.functions, resolved,
				IrInliner.MaxSubclassWalk)
		],
			workerLock = new std.thread.Mutex(),
			waveDirty:Array<Int> = [],
			waveResults:Array<Null<IrMemoWaveResult>> = [];
		for (wave in waves) {
			waveDirty.truncate(0);
			for (id in wave) {
				if (inliner.finished[id])
					continue;
				if (inliner.holds(queries, id)) {
					if (!inliner.checkingMemo)
						inliner.take(queries, id);
					else
						inliner.finish(id);
					continue;
				}
				waveDirty.push(id);
			}
			var dirtyLen = waveDirty.length;
			if (dirtyLen == 0)
				continue;
			if (dirtyLen < 32) {
				for (id in waveDirty)
					inliner.finish(id);
				continue;
			}
			// The sources this wave's workers read are decoded on the main thread: each function's own, and those of what it
			// calls when copy elision can run (`ValueInit`). Any held spliceable callee forms referenced by this wave are
			// decoded too; if an inlined callee introduces a `ValueInit` reaching a packed target, `copyCallees.metPacked`
			// falls back to `finish(id)` on the main thread.
			for (id in waveDirty) {
				decodeSource(inliner, id);
				if (!inliner.allowInline)
					continue;
				var mayCopyElide = inliner.functions[id].body.mayContain(IrOpcode.ValueInit);
				var record = inliner.edgesOf(id);
				for (i in 0...record.siteCount()) {
					var site = record.siteAt(i);
					var target = if (site >= 0) inliner.functionId(site) else {
						var method = -site - 1,
							callee = resolveMethodReadOnly(resolved, record.receiverAt(method),
								record.methodNameAt(method));
						callee == null ? -1 : inliner.idOfName(callee);
					};
					if (target >= 0 && mayCopyElide)
						decodeSource(inliner, target);
					if (target >= 0 && inliner.finished[target] && IrInlinePolicy.mayKeepForm(inliner.splices[target])
						&& inliner.done[target] == null
						&& inliner.heldForms[target] != null)
						inliner.finishedForm(target);
				}
			}
			waveResults.resize(dirtyLen);
			for (pos in 0...dirtyLen)
				waveResults[pos] = null;
			var nextWorker = 0;
			compiler.core.Parallel.forEachWith(dirtyLen, threads, () -> {
				workerLock.acquire();
				var worker = workers[nextWorker++];
				workerLock.release();
				return worker;
			}, (pos, worker) -> {
				waveResults[pos] = finishMemoOne(inliner, waveDirty[pos], worker, resolved, prePackets);
			});
			for (pos in 0...dirtyLen) {
				var id = waveDirty[pos], res = waveResults[pos];
				waveResults[pos] = null;
				if (res == null)
					inliner.finish(id);
				else
					commitMemoWaveResult(inliner, id, res, queries, memos);
			}
		}
	}

	/** Holds function `id`'s source decoded and frozen for the workers of the wave about to run. The build's thread only. */
	static function decodeSource(inliner:IrInliner, id:Int):Void {
		var fn = inliner.functions[id], memos = inliner.memos;
		if (memos != null && !fn.bodyDecoded()) {
			memos.unpack(fn);
			inliner.sourceBody(fn);
		}
	}

	static function finishMemoOne(inliner:IrInliner, id:Int, worker:IrMemoWaveWorker, resolved:IrMethodResolution,
			prePackets:compiler.core.Symbol.SymbolMap<Bool>):Null<IrMemoWaveResult> {
		var source = inliner.functions[id].body,
			scratch = IrPassScratch.worker(),
			canSkipInline = source.name.startsWith("__")
				|| compiler.ir.passes.objects.IrInterfaceDispatch.isEntryKind(source.kind);
		// Pre-scan original rows before mutating: if any candidate callee is not yet finished (or not decoded), defer.
		if (inliner.allowInline && !canSkipInline) {
			for (block in 0...source.blockCount()) {
				var row = source.firstRow(block);
				while (row >= 0) {
					var op = source.opcode(row);
					if (op == IrOpcode.StaticClosure || op == IrOpcode.InstanceClosure) {
						var target = inliner.functionId(source.aux(row));
						if (target >= 0 && inliner.components[id] != inliner.components[target]
							&& inliner.isCandidate(target)) {
							if (!inliner.finished[target] || (IrInlinePolicy.mayKeepForm(inliner.splices[target])
								&& inliner.done[target] == null))
								return null;
						}
					} else {
						var target = waveCalleeId(inliner, id, source, row, resolved);
						if (target >= 0
							&& (!inliner.finished[target]
							|| (IrInlinePolicy.mayKeepForm(inliner.splices[target]) && inliner.done[target] == null)))
							return null;
					}
					row = source.nextRow(row);
				}
			}
		}
		worker.beginFunction();
		var edit = IrBodyEdit.openCopy(source, scratch.bodyBuilder),
			body = edit.acquire(scratch.bodyBuilder);
		if (inliner.allowInline) {
			if (!canSkipInline)
				body = edit.adopt(inlineCallsMemoWave(inliner, id, body, worker, resolved, prePackets));
			if (worker.deferred || worker.copyCallees.metPacked) {
				edit.discard();
				return null;
			}
		} else if (inliner.profile.packedValueFields)
			IrScalarReplacement.runBody(body, worker.table, scratch, false, true);
		if (inliner.loadStoreForwarding)
			IrLoadStoreForwarding.runBody(body, worker.table, scratch);
		if (inliner.strengthReduction)
			IrStrengthReduction.runBody(body);
		var unchanged = !edit.hasEdits();
		var formBody:Null<IrBody> = null;
		var cleanedBody:Null<IrBody> = null;
		var rule = 0;
		if (!unchanged) {
			if (inliner.looksInlinable(id) && (rule = IrInlinePolicy.keptRule(body)) != 0) {
				formBody = body.freeze(true, scratch.bodyBuilder);
				cleanedBody = IrInlinePolicy.cleanUpKept(body, scratch);
				// The body the passes edited is done with once compacted copies of it are what is kept.
				if (body != formBody && body != cleanedBody)
					edit.discard();
				else
					edit.take();
			} else {
				IrInlinePolicy.cleanUpPasses(body, scratch);
				cleanedBody = edit.publish(true, scratch.bodyBuilder);
			}
		} else
			edit.discard();
		return worker.finishFunction(formBody, rule, cleanedBody, unchanged);
	}

	static function inlineCallsMemoWave(inliner:IrInliner, callerId:Int, body:IrBody, worker:IrMemoWaveWorker,
			resolved:IrMethodResolution,
			prePackets:compiler.core.Symbol.SymbolMap<Bool>):IrBody {
		var workerTable = worker.table;
		var found = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0 && !found) {
				if (calleeOfMemoWave(inliner, callerId, body, row, resolved, worker) != null)
					found = true;
				row = body.nextRow(row);
			}
			if (found)
				break;
		}
		if (!found)
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0 && !found) {
					switch body.opcode(row) {
						case IrOpcode.CallClosure if (IrInlinePolicy.closureTarget(body, row) >= 0):
							found = true;
						case IrOpcode.ValueInit:
							var object =
								workerTable.get(compiler.ir.IrTypeTools
								.valueObjectName(body.valueType(body.output(row))));
							if (object != null && object.isValue)
								found = true;
						default:
					}
					row = body.nextRow(row);
				}
				if (found)
					break;
			}
		if (worker.deferred)
			return body;
		var didWork = found || IrCopyElision.hasCopiesBody(body);
		var expanded = false, removedInstanceClosure = false, scratch = IrPassScratch.worker();
		if (didWork) {
			var nextBlock = 0;
			for (block in 0...body.blockCount())
				if (body.blockId(block) >= nextBlock)
					nextBlock = body.blockId(block) + 1;
			var ownRows = body.rowLimit(),
				index = 0,
				from = -1,
				budget = new IrInlineBudget(body, inliner.profile.cInlinesCalls);
			while (index < body.blockCount()) {
				var call = -1, callee:Null<IrBody> = null;
				var row = from >= 0 ? from : body.firstRow(index);
				from = -1;
				while (row >= 0) {
					var made = false, moves = false;
					if (body.opcode(row) == IrOpcode.CallClosure) {
						var def = IrInlinePolicy.closureTarget(body, row);
						if (def >= 0) {
							moves = IrInlinePolicy.usedOnce(body, body.output(def));
							row = IrInlinePolicy.devirtualizeClosureCall(body, index, row, def);
							made = true;
						}
					}
					callee = made || row < ownRows
						? calleeOfMemoWave(inliner, callerId, body, row, resolved, worker) : null;
					if (callee != null && budget.admits(body, index, row, callee, made, moves)) {
						call = row;
						break;
					}
					callee = null;
					row = body.nextRow(row);
				}
				if (worker.deferred)
					return body;
				if (callee == null) {
					index++;
					continue;
				}
				budget.take();
				if (IrInlinePolicy.isStraightLine(callee)) {
					var before = body.previousRow(call);
					scratch.callExpansion.splice(body, index, call, callee,
						IrInlinePolicy.needsReceiverCheckWith(body, call, workerTable), inliner.profile.inlineRecords);
					// Rescan the block while the budget lasts: a call it passed over may have a fresh argument now. Once it is spent only
					// calls after this one can still be admitted, and a rescan per call would be quadratic in a large block.
					if (budget.spent())
						from = before >= 0 ? body.nextRow(before) : body.firstRow(index);
					continue;
				}
				nextBlock = scratch.callExpansion.expand(body, index, call, callee, nextBlock,
					IrInlinePolicy.needsReceiverCheckWith(body, call, workerTable), inliner.profile.inlineRecords);
				budget.onExpand();
				expanded = true;
				index++;
			}
			body.sweepAliases();
			IrInlinePolicy.foldClosureNullTests(body);
			removedInstanceClosure = IrInlinePolicy.removeDeadClosures(body, scratch);
		}
		if (inliner.release && IrInlinePolicy.selfInlineOnce(body, workerTable, scratch,
			inliner.profile, (b, r) -> {
				var receiver = b.operand(r, 0);
				return resolveMethodMemoWaveById(resolved, workerTable, b.valueType(receiver),
					b.valueSymbolId(receiver), IrSymbol.at(b.aux(r) >> 1)) == b.name;
			})) {
			expanded = true;
			didWork = true;
		}
		if (!didWork)
			return body;
		if (expanded)
			body = IrValuePhiScalarization.runBody(body, workerTable, worker.layout, prePackets, scratch);
		inliner.takeApart(body, workerTable, scratch, removedInstanceClosure, expanded);
		IrCopyElision.runBody(body, worker.copyCallees, scratch);
		return body;
	}

	static function calleeOfMemoWave(inliner:IrInliner, callerId:Int, body:IrBody, row:Int, resolved:IrMethodResolution,
			worker:IrMemoWaveWorker):Null<IrBody> {
		var id = -1;
		switch body.opcode(row) {
			case IrOpcode.Call:
				var symbolId = body.aux(row);
				id = inliner.functionId(symbolId);
				if (id < 0)
					worker.recordAbsentSymbol(IrSymbol.at(symbolId));
			case IrOpcode.MethodCall:
				var receiver = body.operand(row, 0);
				var target = resolveMethodMemoWaveById(resolved, worker.table, body.valueType(receiver),
					body.valueSymbolId(receiver), IrSymbol.at(body.aux(row) >> 1));
				if (target != null) {
					id = inliner.idOfName(target);
					if (id < 0)
						worker.recordAbsentName(target);
				}
			default:
		}
		if (id < 0)
			return null;
		var original = inliner.functions[id];
		worker.recordCallee(callerId);
		worker.recordCallee(id);
		if (inliner.components[callerId] == inliner.components[id])
			return null;
		var count = body.operandCount(row);
		if (!inliner.isCandidate(id) || original.arguments.length != count)
			return null;
		for (index in 0...count)
			if (!IrInlinePolicy.bindable(body.valueType(body.operand(row, index)), original.arguments[index].type))
				return null;
		// A callee met only in a form spliced here (a closure an inlined `keys()` makes) may be one this build holds, whose form is
		// decoded on the main thread when first read (`finishedForm`): the serial path splices it, so this function is left to it.
		if (!inliner.finished[id] || (inliner.done[id] == null && IrInlinePolicy.mayKeepForm(inliner.splices[id]))) {
			worker.deferred = true;
			return null;
		}
		worker.recordForm(id);
		return IrInlinePolicy.splicesAt(inliner.splices[id], inliner.done[id], body, row) ? inliner.done[id] : null;
	}

	static function resolveMethodMemoWaveById(resolved:IrMethodResolution, workerTable:IrObjectTable, receiver:IrType,
			receiverId:SymbolId, methodSym:IrSymbol):Null<String> {
		var typeName = switch receiver {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: return null;
		};
		var consulted = workerTable.consulted;
		if (consulted != null) {
			var name:Null<String> = typeName;
			while (name != null) {
				var descriptor = workerTable.get(name);
				name = descriptor == null || descriptor.base == null ? null : '${descriptor.base}';
			}
			var sub = resolved.subtreeReadOnly(typeName);
			if (sub != null) {
				for (n in sub)
					consulted.set(n, true);
				return sub.length > IrInliner.MaxSubclassWalk
					? null : resolved.uniqueImplementationReadOnlyById(receiverId, methodSym);
			}
			consulted.set(typeName, true);
			return resolved.uniqueImplementationReadOnlyById(receiverId, methodSym);
		}
		return resolved.subtreeSizeReadOnlyById(receiverId) > IrInliner.MaxSubclassWalk
			? null : resolved.uniqueImplementationReadOnlyById(receiverId, methodSym);
	}

	static function recordAbsentCallee(symbol:IrSymbol, queries:IrInlineQueries, memos:IrStageMemos):Void {
		var key = symbol.functionKey(),
			callees = queries.callees,
			slot = callees.slotFor(key);
		if (callees.verifiedIn(slot) != 0 && callees.value(slot).component < 0)
			callees.hold(memos.database, slot);
		else
			callees.put(memos.database, key, IrInlineCallee.ABSENT);
		memos.database.record(callees, slot);
	}

	static function commitMemoWaveResult(inliner:IrInliner, id:Int, res:IrMemoWaveResult, queries:IrInlineQueries,
			memos:IrStageMemos):Void {
		var slot = inliner.slots[id],
			original = inliner.functions[id],
			source = inliner.sourceBody(original),
			lastCleaned = queries.cleanedSource(slot, original.version);
		queries.begin(memos.database, slot);
		inliner.read(IrInliner.SETTINGS, "");
		var rCallees = res.readCallees;
		if (rCallees != null)
			for (calleeId in rCallees)
				memos.database.record(queries.callees, inliner.calleeSlots[calleeId]);
		var rForms = res.readForms;
		if (rForms != null)
			for (calleeId in rForms)
				memos.database.record(queries.forms, inliner.slots[calleeId]);
		var aSyms = res.absentSymbols;
		if (aSyms != null)
			for (sym in aSyms)
				recordAbsentCallee(sym, queries, memos);
		var aNames = res.absentNames;
		if (aNames != null)
			for (name in aNames)
				recordAbsentCallee(IrSymbol.of(name), queries, memos);
		var cSources = res.consultedSources;
		if (cSources != null)
			for (sourceName in cSources)
				inliner.read(IrInliner.SOURCE, sourceName);
		var cObjects = res.consultedObjects;
		if (cObjects != null)
			for (objectName in cObjects)
				inliner.read(IrInliner.OBJECT, objectName);
		var formBody = res.formBody;
		var result:Null<IrBody> = if (res.unchanged)
			source;
		else
			formBody;
		var form = IrInlinedForm.NONE;
		if (result != null)
			form = res.unchanged ? IrInlinedForm.ofSource(original, result) : IrInlinedForm.ofRule(result,
				res.formRule);
		queries.end(memos.database, slot, original.version, res.unchanged, form, false);
		inliner.done[id] = result;
		inliner.finished[id] = true;
		inliner.splices[id] = IrInlinePolicy.ruleOfForm(form);
		inliner.sourceUnchanged[id] = result != null && result == source;
		if (!res.unchanged) {
			var cleaned = res.cleanedBody;
			if (cleaned != null)
				inliner.cleanedForms[id] = IrFunction.ofBody(cleaned, original);
			else if (result != null)
				inliner.cleanedForms[id] = IrFunction.ofBody(result, original);
			else
				throw new InternalError('Memoized wave result for ${original.name} had neither form nor cleaned body');
		} else if (lastCleaned != null)
			inliner.cleanedForms[id] = inliner.keptCleanup(original, lastCleaned);
	}

}

private class IrMemoWaveResult {
	public final formBody:Null<IrBody>;

	/** The splice rule of `formBody` (`IrInliner.spliceRuleOf`), worked out on the worker. */
	public final formRule:Int;

	public final cleanedBody:Null<IrBody>;
	public final unchanged:Bool;
	public final readCallees:Null<Array<Int>>;
	public final readForms:Null<Array<Int>>;
	public final absentSymbols:Null<Array<IrSymbol>>;
	public final absentNames:Null<Array<String>>;
	public final consultedObjects:Null<Array<String>>;
	public final consultedSources:Null<Array<String>>;

	public function new(formBody:Null<IrBody>, formRule:Int, cleanedBody:Null<IrBody>, unchanged:Bool,
			readCallees:Null<Array<Int>>, readForms:Null<Array<Int>>, absentSymbols:Null<Array<IrSymbol>>,
			absentNames:Null<Array<String>>, consultedObjects:Null<Array<String>>,
			consultedSources:Null<Array<String>>) {
		this.formBody = formBody;
		this.formRule = formRule;
		this.cleanedBody = cleanedBody;
		this.unchanged = unchanged;
		this.readCallees = readCallees;
		this.readForms = readForms;
		this.absentSymbols = absentSymbols;
		this.absentNames = absentNames;
		this.consultedObjects = consultedObjects;
		this.consultedSources = consultedSources;
	}
}

private class IrMemoWaveWorker {
	public final table:IrObjectTable;
	public final layout:IrInlineValueLayout;
	public final copyCallees:IrMemoWaveCopyElisionCallees;
	final consultedMap:Map<String, Bool> = [];
	var readCallees:Null<Array<Int>> = null;
	var readForms:Null<Array<Int>> = null;

	/** Whether the function being inlined met a callee whose form a worker cannot read, which leaves it to the serial path. */
	public var deferred = false;

	var absentSymbols:Null<Array<IrSymbol>> = null;
	var absentNames:Null<Array<String>> = null;

	public function new(objects:Map<String, IrObject>, subclasses:Map<String, Array<String>>, idsByKey:Array<Int>,
			functions:Array<IrFunction>, resolved:IrMethodResolution,
			maxWalk:Int) {
		table = new IrObjectTable(objects, subclasses);
		table.consulted = consultedMap;
		layout = new IrInlineValueLayout(table);
		copyCallees = new IrMemoWaveCopyElisionCallees(idsByKey, functions, resolved, table, maxWalk);
	}

	public function beginFunction():Void {
		deferred = false;
		consultedMap.clear();
		readCallees = null;
		readForms = null;
		absentSymbols = null;
		absentNames = null;
		copyCallees.consultedSources = null;
		copyCallees.metPacked = false;
	}

	public inline function recordCallee(id:Int):Void {
		var list = readCallees;
		if (list == null) {
			list = [];
			readCallees = list;
		}
		list.push(id);
	}

	public inline function recordForm(id:Int):Void {
		var list = readForms;
		if (list == null) {
			list = [];
			readForms = list;
		}
		list.push(id);
	}

	public inline function recordAbsentSymbol(sym:IrSymbol):Void {
		var list = absentSymbols;
		if (list == null) {
			list = [];
			absentSymbols = list;
		}
		list.push(sym);
	}

	public inline function recordAbsentName(name:String):Void {
		var list = absentNames;
		if (list == null) {
			list = [];
			absentNames = list;
		}
		list.push(name);
	}

	public function finishFunction(formBody:Null<IrBody>, formRule:Int, cleanedBody:Null<IrBody>,
			unchanged:Bool):IrMemoWaveResult {
		var objs:Null<Array<String>> = null;
		for (key in consultedMap.keys()) {
			if (objs == null)
				objs = [];
			objs.push(key);
		}
		var result = new IrMemoWaveResult(formBody, formRule, cleanedBody, unchanged, readCallees, readForms,
			absentSymbols,
			absentNames, objs, copyCallees.consultedSources);
		readCallees = null;
		readForms = null;
		absentSymbols = null;
		absentNames = null;
		copyCallees.consultedSources = null;
		return result;
	}
}

private class IrMemoWaveCopyElisionCallees implements IrCopyElisionCallees {
	final idsByKey:Array<Int>;
	final functions:Array<IrFunction>;
	final resolved:IrMethodResolution;
	final workerTable:IrObjectTable;
	final maxWalk:Int;
	public var consultedSources:Null<Array<String>> = null;

	/**
	 * Whether copy elision asked for the source of a function the session holds packed, which only the build's thread decodes:
	 * the function being inlined is then left to the serial path, and what was worked out of it is dropped.
	 */
	public var metPacked = false;

	public function new(idsByKey:Array<Int>, functions:Array<IrFunction>, resolved:IrMethodResolution,
			workerTable:IrObjectTable, maxWalk:Int) {
		this.idsByKey = idsByKey;
		this.functions = functions;
		this.resolved = resolved;
		this.workerTable = workerTable;
		this.maxWalk = maxWalk;
	}

	public function bodyOf(name:String):Null<IrBody> {
		var symbol = IrSymbol.known(name);
		if (symbol == null)
			return null;
		var key = symbol.givenFunctionKey();
		if (key < 0 || key >= idsByKey.length)
			return null;
		var id = idsByKey[key];
		if (id < 0)
			return null;
		var fn = functions[id];
		if (!fn.bodyDecoded()) {
			metPacked = true;
			return null;
		}
		return fn.body;
	}

	public function resolveMethod(receiver:IrType, method:String):Null<String> {
		var typeName = switch receiver {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: return null;
		};
		var consulted = workerTable.consulted;
		if (consulted != null) {
			var name:Null<String> = typeName;
			while (name != null) {
				var descriptor = workerTable.get(name);
				name = descriptor == null || descriptor.base == null ? null : '${descriptor.base}';
			}
			var sub = resolved.subtreeReadOnly(typeName);
			if (sub != null) {
				for (n in sub)
					consulted.set(n, true);
				return sub.length > maxWalk ? null : resolved.uniqueImplementationReadOnly(typeName, method);
			}
			consulted.set(typeName, true);
			return resolved.uniqueImplementationReadOnly(typeName, method);
		}
		return resolved.subtreeSizeReadOnly(typeName) > maxWalk
			? null : resolved.uniqueImplementationReadOnly(typeName, method);
	}

	public function consult(name:String):Void {
		var symbol = IrSymbol.known(name);
		if (symbol == null)
			return;
		var key = symbol.givenFunctionKey();
		if (key < 0 || key >= idsByKey.length || idsByKey[key] < 0)
			return;
		var list = consultedSources;
		if (list == null) {
			list = [];
			consultedSources = list;
		}
		list.push(name);
	}
}

private class IrWaveWorker {
	public final layout:IrInlineValueLayout;
	public var lastBody:Null<IrBody> = null;
	public var lastUnchanged = false;

	public function new(table:IrObjectTable) {
		layout = new IrInlineValueLayout(table);
	}
}

private class IrWaveCopyElisionCallees implements IrCopyElisionCallees {
	final idsByKey:Array<Int>;
	final pristine:Array<Null<IrBody>>;
	final resolved:IrMethodResolution;
	final maxWalk:Int;

	public function new(idsByKey:Array<Int>, pristine:Array<Null<IrBody>>, resolved:IrMethodResolution, maxWalk:Int) {
		this.idsByKey = idsByKey;
		this.pristine = pristine;
		this.resolved = resolved;
		this.maxWalk = maxWalk;
	}

	public function bodyOf(name:String):Null<IrBody> {
		var symbol = IrSymbol.known(name);
		if (symbol == null)
			return null;
		var key = symbol.givenFunctionKey();
		if (key < 0 || key >= idsByKey.length)
			return null;
		var id = idsByKey[key];
		if (id < 0)
			return null;
		var known = pristine[id];
		if (known == null)
			throw new InternalError('Copy elision read the source body of $name, which the inliner edits in place');
		return known;
	}

	public function resolveMethod(receiver:IrType, method:String):Null<String> {
		var typeName = switch receiver {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: return null;
		};
		return resolved.subtreeSizeReadOnly(typeName) > maxWalk
			? null : resolved.uniqueImplementationReadOnly(typeName, method);
	}

	public function consult(name:String):Void {}
}
