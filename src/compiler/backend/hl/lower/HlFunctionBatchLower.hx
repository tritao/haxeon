package compiler.backend.hl.lower;

import compiler.backend.hl.HlFunction;
import compiler.backend.hl.lower.HlLower;
import compiler.backend.hl.lower.HlLowerOverlay.HlLowerMerger;
import compiler.backend.hl.lower.HlLowerOverlay.HlWorkerFactLog;
import compiler.backend.hl.lower.HlLowerOverlay.HlWorkerLog;
import compiler.backend.hl.lower.HlLowerOverlay.HlWorkerRequestLog;
import compiler.core.InternalError;
import compiler.core.Parallel;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrFunction;

/** Lowers a program's functions on several threads, or keeps them from the last build. */
@:allow(compiler.backend.hl.lower)
class HlFunctionBatchLower {
	/**
	 * Two-phase parallel lowering for non-relocatable builds:
	 * - Phase 1 (parallel): each worker lowers functions into its own `HlLowerOverlay` over the read-only base `symbols`,
	 *   recording any newly-interned symbols in chronological order and releasing `consumed` sole IR bodies immediately.
	 * - Phase 2 (sequential in program order): replays each function's pending symbol log against `symbols` and remaps its
	 *   temporary local indices in-place, preserving 100% byte-for-byte identical output with single-threaded lowering.
	 */
	static function lowerFunctionsParallel(lower:HlLower, program:IrProgram, threads:Int):Void {
		var functions = program.functions, count = functions.length;
		lower.view.warmForParallel();
		lower.symbols.warmTypeIndex(program.objects, program.enums);
		var baseInts = lower.symbols.ints.length,
			baseFloats = lower.symbols.floats.length,
			baseStrings = lower.symbols.stringCount,
			baseTypes = lower.symbols.types.length,
			baseGlobals = lower.symbols.globalCount;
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
		var sole = lower.consumed;
		Parallel.forEachWith(count, threads, () -> HlLower.createWorker(lower), (position, worker) -> {
			var fn = functions[position];
			var workerOverlay = worker.overlay;
			if (workerOverlay == null)
				throw new InternalError("Parallel lowering worker missing symbol overlay");
			workerOverlay.beginFunction();
			try {
				var own = fn.encodedBody(),
					source = worker.loweringBody(fn),
					lowered = HlFunctionLower.lowerFunction(worker, source, fn.symbol.symbolId());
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
		var merger = new HlLowerMerger(lower.symbols, baseInts, baseFloats, baseStrings, baseTypes, baseGlobals);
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
			lower.code.functions.push(lowered);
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
	static function lowerFunctionsRelocatableParallel(lower:HlLower, program:IrProgram, threads:Int,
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
		if (missCount < HlLower.PARALLEL_RELOCATABLE_MIN_FUNCTIONS) {
			for (position in 0...count) {
				var slot = cachedSlots[position];
				if (slot == -2) {
					lower.code.functions.push(HlLower.SKIPPED_FUNCTION);
					relocated.push(HlLower.SKIPPED_LOWERED);
					relocatedTypes.push(-1);
					relocatedMoves.push(false);
					lower.reusedFunctions++;
					continue;
				}
				var fn = functions[position];
				var entry = cachedEntries[position];
				if (entry != null && memos != null) {
					resolveCachedRelocatableHit(lower, position, fn, slot, entry, memos, current, serial,
						extendedSerial,
						changed, relocated, relocatedTypes, relocatedMoves, pendingPositions, pendingSlots,
						pendingSame);
					if (lower.code.functions.length == position)
						lowerRelocatableMissSerial(lower, position, fn, slot, memos, serial, extendedSerial, changed,
							relocated, relocatedTypes, relocatedMoves);
					continue;
				}
				lowerRelocatableMissSerial(lower, position, fn, slot, memos, serial, extendedSerial, changed, relocated,
					relocatedTypes, relocatedMoves);
			}
			if (memos != null && pendingPositions.length > 0)
				finishPendingRelocates(lower, functions, threads, memos, current, serial, extendedSerial, changed,
					relocated, relocatedTypes, relocatedMoves, pendingPositions, pendingSlots, pendingSame);
			return;
		}

		// Phase 2: parallel lowering of cache misses against read-only `symbols` and `view`.
		lower.view.warmForParallel();
		lower.symbols.warmTypeIndex(program.objects, program.enums);
		var baseInts = lower.symbols.ints.length,
			baseFloats = lower.symbols.floats.length,
			baseStrings = lower.symbols.stringCount,
			baseTypes = lower.symbols.types.length,
			baseGlobals = lower.symbols.globalCount;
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
		var sole = lower.consumed;
		Parallel.forEachWith(missCount, threads, () -> HlLower.createRelocatableWorker(lower, recordFacts),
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
						lowered = HlFunctionLower.lowerFunction(worker, source, fn.symbol.symbolId());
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
		var merger = new HlLowerMerger(lower.symbols, baseInts, baseFloats, baseStrings, baseTypes, baseGlobals);
		var nextMiss = 0;
		for (position in 0...count) {
			var slot = cachedSlots[position];
			if (slot == -2) {
				lower.code.functions.push(HlLower.SKIPPED_FUNCTION);
				relocated.push(HlLower.SKIPPED_LOWERED);
				relocatedTypes.push(-1);
				relocatedMoves.push(false);
				lower.reusedFunctions++;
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
				lower.requestKeys.startFunction();
				var reqLog = reqLogs[missIdx];
				if (reqLog != null) {
					reqLogs[missIdx] = null;
					merger.replayRequests(reqLog, reqOpStart[missIdx], reqOpEnd[missIdx], reqIntStart[missIdx],
						reqFloatStart[missIdx], reqStrStart[missIdx], reqTypeStart[missIdx], reqLayoutStart[missIdx],
						hasSymLog, lower.requestKeys, keys, ans);
				}
				var entry = compiler.backend.hl.incremental.HlLoweredFunction.recorded(fn.name, fn, lowered, keys, ans);
				if (lower.checkingLinks)
					lower.verifyAnswers(entry);
				if (memos != null) {
					var missSlot = missSlots[missIdx];
					memos.lowered.begin(memos.database, missSlot);
					lower.view.beginFunction();
					var fLog = factLogs[missIdx];
					if (fLog != null) {
						factLogs[missIdx] = null;
						var fKinds = fLog.kinds, fSymbols = fLog.symbols;
						for (i in factStart[missIdx]...factEnd[missIdx])
							lower.view.recordRead(fKinds[i], fSymbols[i]);
					}
					lower.view.endFunction();
					memos.keepLowered(missSlot, entry);
					if (changed != null)
						changed.push(position);
					memos.relocated(missSlot, serial, lowered.type, false);
				}
				relocated.push(entry);
				relocatedTypes.push(lowered.type);
				relocatedMoves.push(false);
				lower.code.functions.push(lowered);
			} else {
				var entry = cachedEntries[position];
				if (entry != null && memos != null) {
					resolveCachedRelocatableHit(lower, position, fn, slot, entry, memos, current, serial,
						extendedSerial,
						changed, relocated, relocatedTypes, relocatedMoves, pendingPositions, pendingSlots,
						pendingSame);
					if (lower.code.functions.length == position)
						lowerRelocatableMissSerial(lower, position, fn, slot, memos, serial, extendedSerial, changed,
							relocated, relocatedTypes, relocatedMoves);
				} else
					lowerRelocatableMissSerial(lower, position, fn, slot, memos, serial, extendedSerial, changed,
						relocated,
						relocatedTypes, relocatedMoves);
			}
		}

		// Phase 3b: parallel read-only relocation verification (`HlLink.fillAnswered`) for moved cache hits.
		if (memos != null && pendingPositions.length > 0)
			finishPendingRelocates(lower, functions, threads, memos, current, serial, extendedSerial, changed,
				relocated,
				relocatedTypes, relocatedMoves, pendingPositions, pendingSlots, pendingSame);
	}

	/**
	 * Phase 3a helper for a cached relocatable hit at `position`: resolves `entry.requests` against `current` in
	 * deterministic program order. Commits `same && !checkingLinks` and `STAYS` hits immediately, defers `MOVES`
	 * hits to Phase 3b (`pendingPositions`), and leaves `code.functions.length == position` on `STALE` so the caller
	 * lowers `fn` at `position`.
	 */
	static function resolveCachedRelocatableHit(lower:HlLower, position:Int, fn:IrFunction, slot:Int,
			entry:compiler.backend.hl.incremental.HlLoweredFunction,
			memos:compiler.backend.hl.incremental.HlFunctionQueries,
			current:compiler.backend.hl.incremental.HlRequestAnswers, serial:Int, extendedSerial:Int,
			changed:Null<Array<Int>>, relocated:Array<compiler.backend.hl.incremental.HlLoweredFunction>,
			relocatedTypes:Array<Int>, relocatedMoves:Array<Bool>, pendingPositions:Array<Int>,
			pendingSlots:Array<Int>, pendingSame:Array<Bool>):Void {
		var same = keepsRelocation(lower, memos, slot, entry, extendedSerial);
		if (same && !lower.checkingLinks) {
			var moves = memos.relocatedMoves(slot), type = memos.relocatedType(slot);
			memos.relocated(slot, serial, type, moves);
			lower.code.functions.push(entry.fn);
			relocated.push(entry);
			relocatedTypes.push(type);
			relocatedMoves.push(moves);
			lower.reusedFunctions++;
			if (moves)
				lower.movedFunctions++;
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
			lower.code.functions.push(entry.fn);
			relocated.push(entry);
			relocatedTypes.push(type);
			relocatedMoves.push(false);
			lower.reusedFunctions++;
			return;
		}
		// `MOVES`: defer pure `HlLink.fillAnswered` + remapped type lookup to Phase 3b.
		lower.code.functions.push(entry.fn);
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
	static function finishPendingRelocates(lower:HlLower, functions:Array<IrFunction>, threads:Int,
			memos:compiler.backend.hl.incremental.HlFunctionQueries,
			current:compiler.backend.hl.incremental.HlRequestAnswers,
			serial:Int, extendedSerial:Int, changed:Null<Array<Int>>,
			relocated:Array<compiler.backend.hl.incremental.HlLoweredFunction>, relocatedTypes:Array<Int>,
			relocatedMoves:Array<Bool>, pendingPositions:Array<Int>, pendingSlots:Array<Int>,
			pendingSame:Array<Bool>):Void {
		var pendingCount = pendingPositions.length;
		if (pendingCount >= HlLower.PARALLEL_RELOCATE_MIN_FUNCTIONS && threads > 1) {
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
				if (compiler.backend.hl.incremental.HlLink.fillAnswered(entry, current, lower.remap))
					relocatedTypes[pos] = lower.remap.get(compiler.backend.hl.incremental.HlRequestKeys.TYPES,
						entry.fn.type);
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
				relowerConflictedHit(lower, pos, functions[pos], slot, memos, serial, relocated, relocatedTypes,
					relocatedMoves);
				continue;
			}
			if (same && (!memos.relocatedMoves(slot) || type != memos.relocatedType(slot)))
				throw new InternalError('--check-reuse: ${functions[pos].name} relocates otherwise than in the tables this build extends');
			memos.relocated(slot, serial, type, true);
			lower.reusedFunctions++;
			lower.movedFunctions++;
		}
	}

	/** Re-lowers a rare cache hit whose `HlLink.fillAnswered` detected a shared-index conflict, replacing slot `position`. */
	static function relowerConflictedHit(lower:HlLower, position:Int, fn:IrFunction, slot:Int,
			memos:compiler.backend.hl.incremental.HlFunctionQueries, serial:Int,
			relocated:Array<compiler.backend.hl.incremental.HlLoweredFunction>,
			relocatedTypes:Array<Int>, relocatedMoves:Array<Bool>):Void {
		try {
			lower.recordedKeys = [];
			lower.recordedAnswers = [];
			lower.requestKeys.startFunction();
			memos.lowered.begin(memos.database, slot);
			lower.view.beginFunction();
			var own = fn.encodedBody(),
				source = lower.loweringBody(fn),
				lowered = HlFunctionLower.lowerFunction(lower, source, fn.symbol.symbolId());
			var sole = lower.consumed;
			if (sole != null && sole.get(own) == true) {
				lower.body = null;
				if (source != own)
					source.release();
				own.release();
			}
			var keys = lower.recordedKeys;
			if (keys == null)
				throw new InternalError("HashLink lowering: a function's requests were not recorded");
			var entry = compiler.backend.hl.incremental.HlLoweredFunction.recorded(fn.name, fn, lowered, keys,
				lower.recordedAnswers);
			lower.view.endFunction();
			lower.recordedKeys = null;
			if (lower.checkingLinks)
				lower.verifyAnswers(entry);
			memos.keepLowered(slot, entry);
			memos.relocated(slot, serial, lowered.type, false);
			relocated[position] = entry;
			relocatedTypes[position] = lowered.type;
			relocatedMoves[position] = false;
			lower.code.functions[position] = lowered;
		} catch (error:InternalError) {
			throw new InternalError('HashLink lowering failed for ${fn.name}${lower.failingRow()}: ${error.message}',
				error.span, error);
		} catch (missing:HlMissingEntity) {
			throw new InternalError('HashLink lowering failed for ${fn.name}${lower.failingRow()}: ${missing.message}');
		}
	}

	/** Lowers a single relocatable cache-miss function serially. */
	static function lowerRelocatableMissSerial(lower:HlLower, position:Int, fn:IrFunction, slot:Int,
			memos:Null<compiler.backend.hl.incremental.HlFunctionQueries>, serial:Int, extendedSerial:Int,
			changed:Null<Array<Int>>, relocated:Array<compiler.backend.hl.incremental.HlLoweredFunction>,
			relocatedTypes:Array<Int>, relocatedMoves:Array<Bool>):Void {
		try {
			lower.recordedKeys = [];
			lower.recordedAnswers = [];
			lower.requestKeys.startFunction();
			if (memos != null)
				memos.lowered.begin(memos.database, slot);
			lower.view.beginFunction();
			var own = fn.encodedBody(),
				source = lower.loweringBody(fn),
				lowered = HlFunctionLower.lowerFunction(lower, source, fn.symbol.symbolId());
			var sole = lower.consumed;
			if (sole != null && sole.get(own) == true) {
				lower.body = null;
				if (source != own)
					source.release();
				own.release();
			}
			var keys = lower.recordedKeys;
			if (keys == null)
				throw new InternalError("HashLink lowering: a function's requests were not recorded");
			var entry = compiler.backend.hl.incremental.HlLoweredFunction.recorded(fn.name, fn, lowered, keys,
				lower.recordedAnswers);
			lower.view.endFunction();
			lower.recordedKeys = null;
			if (lower.checkingLinks)
				lower.verifyAnswers(entry);
			if (memos != null) {
				memos.keepLowered(slot, entry);
				if (changed != null)
					changed.push(position);
				memos.relocated(slot, serial, lowered.type, false);
			}
			relocated.push(entry);
			relocatedTypes.push(lowered.type);
			relocatedMoves.push(false);
			lower.code.functions.push(lowered);
		} catch (error:InternalError) {
			throw new InternalError('HashLink lowering failed for ${fn.name}${lower.failingRow()}: ${error.message}',
				error.span, error);
		} catch (missing:HlMissingEntity) {
			throw new InternalError('HashLink lowering failed for ${fn.name}${lower.failingRow()}: ${missing.message}');
		}
	}

	/**
	 * Whether the memo in `slot` relocates into this build's tables as into the ones they extend, numbered `serial`: it was
	 * relocated there, and asked nothing this build answers otherwise (`refreshed`).
	 */
	static function keepsRelocation(lower:HlLower, memos:compiler.backend.hl.incremental.HlFunctionQueries, slot:Int,
			entry:compiler.backend.hl.incremental.HlLoweredFunction, serial:Int):Bool {
		if (serial == 0 || !memos.relocatedInto(slot, serial))
			return false;
		var asked = lower.refreshed;
		if (asked != null)
			for (index in 0...entry.requests.length) {
				var key = entry.requests.key(index);
				if (key < asked.length && asked[key])
					return false;
			}
		return true;
	}

	/**
	 * Lowers or relocates a single function at `position` that was initially skipped by `manifestPlan` (e.g. when
	 * `$shared` becomes dirty after dirty sections introduce a brand-new lazy `$shared` global).
	 */
	static function lowerSkippedManifestFunctionInPlace(lower:HlLower, position:Int, fn:IrFunction,
			memos:Null<compiler.backend.hl.incremental.HlFunctionQueries>,
			current:Null<compiler.backend.hl.incremental.HlRequestAnswers>, serial:Int, extendedSerial:Int,
			changed:Null<Array<Int>>, relocated:Array<compiler.backend.hl.incremental.HlLoweredFunction>,
			relocatedTypes:Array<Int>, relocatedMoves:Array<Bool>):Void {
		var slot = memos == null ? -1 : memos.lowered.slotFor(fn.symbol.functionKey()),
			entry = memos == null ? null : memos.loweredFor(slot, fn);
		if (entry != null && memos != null && current != null) {
			var relocation = compiler.backend.hl.incremental.HlLink.relocate(entry, current, lower.remap);
			if (relocation != compiler.backend.hl.incremental.HlLink.STALE) {
				var moves = relocation == compiler.backend.hl.incremental.HlLink.MOVES,
					type = moves ? lower.remap.get(compiler.backend.hl.incremental.HlRequestKeys.TYPES,
						entry.fn.type) : entry.fn.type;
				if (changed != null)
					changed.push(position);
				memos.relocated(slot, serial, type, moves);
				lower.code.functions[position] = entry.fn;
				relocated[position] = entry;
				relocatedTypes[position] = type;
				relocatedMoves[position] = moves;
				if (moves)
					lower.movedFunctions++;
				return;
			}
		}
		if (lower.reusedFunctions > 0)
			lower.reusedFunctions--;
		try {
			if (lower.relocatable) {
				lower.recordedKeys = [];
				lower.recordedAnswers = [];
				lower.requestKeys.startFunction();
				if (memos != null)
					memos.lowered.begin(memos.database, slot);
				lower.view.beginFunction();
			}
			var own = fn.encodedBody(),
				source = lower.loweringBody(fn),
				lowered = HlFunctionLower.lowerFunction(lower, source, fn.symbol.symbolId());
			var sole = lower.consumed;
			if (sole != null && sole.get(own) == true) {
				lower.body = null;
				if (source != own)
					source.release();
				own.release();
			}
			if (lower.relocatable) {
				var keys = lower.recordedKeys;
				if (keys == null)
					throw new InternalError("HashLink lowering: a function's requests were not recorded");
				var fresh = compiler.backend.hl.incremental.HlLoweredFunction.recorded(fn.name, fn, lowered, keys,
					lower.recordedAnswers);
				lower.view.endFunction();
				lower.recordedKeys = null;
				if (lower.checkingLinks)
					lower.verifyAnswers(fresh);
				if (memos != null) {
					memos.keepLowered(slot, fresh);
					if (changed != null)
						changed.push(position);
					memos.relocated(slot, serial, lowered.type, false);
				}
				lower.code.functions[position] = lowered;
				relocated[position] = fresh;
				relocatedTypes[position] = lowered.type;
				relocatedMoves[position] = false;
			} else {
				lower.code.functions[position] = lowered;
			}
		} catch (error:InternalError) {
			throw new InternalError('HashLink lowering failed for ${fn.name}${lower.failingRow()}: ${error.message}',
				error.span, error);
		} catch (missing:HlMissingEntity) {
			throw new InternalError('HashLink lowering failed for ${fn.name}${lower.failingRow()}: ${missing.message}');
		}
	}
}
