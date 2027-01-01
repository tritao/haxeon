package compiler.ir.reuse;

import compiler.ir.IrFunction;
import compiler.ir.pipeline.IrFunctionStages.IrStageChanges;

/**
 * The input of the last assembly run (`IrStageMemos.startBuild`): what this build's input is compared with, so that only the
 * functions that changed are put into the session's kind of the input functions, and the first stage is told their positions.
 */
class IrStageInputs {
	final memos:IrStageMemos;

	/** Last build's settled input function list for skipping unchanged `inputs.put` calls. */
	var previous:Null<Array<IrFunction>> = null;

	/** The run number the last build named its functions by (`IrStageChanges.producer`). */
	var sent = 0;

	public function new(memos:IrStageMemos)
		this.memos = memos;

	/** Puts `functions`, the input of an assembly run, changing them in place (`IrStageMemos.startBuild`). */
	public function put(functions:Array<IrFunction>, checks:Bool, changes:Null<IrStageChanges>):Void {
		var inputs = memos.inputs, prev = previous, count = functions.length;
		if (!checks && prev != null && prev.length == count) {
			var dirty:Null<Array<Int>> = null;
			var canPatch = true;
			for (index in 0...count) {
				var fn = functions[index];
				if (fn == prev[index])
					continue;
				if (fn.symbol.id != prev[index].symbol.id || inputs.slotOf(fn.symbol.id) < 0) {
					canPatch = false;
					break;
				}
				if (dirty == null)
					dirty = [];
				dirty.push(index);
			}
			if (canPatch) {
				var impact = compiler.ir.pipeline.IrFunctionStages.IrChangeImpact.NONE;
				if (dirty != null)
					for (index in dirty) {
						var oldFn = prev[index];
						var fn = functions[index], kept = inputs.put(memos.database, fn.symbol.id, fn);
						if (kept != fn)
							functions[index] = kept;
						else
							memos.packFunction(kept);
						prev[index] = kept;
						if (impact != compiler.ir.pipeline.IrFunctionStages.IrChangeImpact.ALL_BODY)
							impact |= compiler.ir.pipeline.IrFunctionStages.IrChangeImpact.ofFunctionPair(oldFn,
								kept);
					}
				var start = memos.nextRun();
				if (changes != null) {
					changes.produced(start, sent, dirty ?? [], count);
					changes.impact = impact;
				}
				sent = start;
				return;
			}
		} else if (!checks && prev != null && count > 0) {
			var prevLen = prev.length, maxDiff = count >> 3;
			if (maxDiff < 16)
				maxDiff = 16;
			var lenDiff = count > prevLen ? count - prevLen : prevLen - count;
			if (lenDiff <= maxDiff) {
				var prefixLen = 0, minLen = count < prevLen ? count : prevLen;
				while (prefixLen < minLen && functions[prefixLen].symbol.id == prev[prefixLen].symbol.id)
					prefixLen++;
				var suffixLen = 0, maxSuffix = minLen - prefixLen;
				while (suffixLen < maxSuffix
					&& functions[count - 1 - suffixLen].symbol.id == prev[prevLen - 1 - suffixLen].symbol.id)
					suffixLen++;
				var midCur = count - prefixLen - suffixLen,
					midPrev = prevLen - prefixLen - suffixLen;
				if (midCur <= maxDiff && midPrev <= maxDiff) {
					var prevPos:Array<Int> = [];
					prevPos.resize(count);
					var dirty:Array<Int> = [];
					var canPatch = true;
					for (i in 0...prefixLen) {
						prevPos[i] = i;
						if (functions[i] != prev[i]) {
							if (inputs.slotOf(functions[i].symbol.id) < 0) {
								canPatch = false;
								break;
							}
							dirty.push(i);
						}
					}
					var matchedMid = 0;
					if (canPatch && midCur > 0) {
						var midPrevById = new Map<Int, Int>();
						for (old in prefixLen...prefixLen + midPrev)
							midPrevById.set(prev[old].symbol.id, old);
						for (i in prefixLen...prefixLen + midCur) {
							var fn = functions[i], old = midPrevById.get(fn.symbol.id);
							if (old != null) {
								prevPos[i] = old;
								matchedMid++;
								if (fn != prev[old])
									dirty.push(i);
							} else {
								prevPos[i] = -1;
								dirty.push(i);
							}
						}
					}
					if (canPatch) {
						var shift = prevLen - count;
						for (i in (count - suffixLen)...count) {
							var old = i + shift;
							prevPos[i] = old;
							if (functions[i] != prev[old]) {
								if (inputs.slotOf(functions[i].symbol.id) < 0) {
									canPatch = false;
									break;
								}
								dirty.push(i);
							}
						}
					}
					if (canPatch) {
						for (index in dirty) {
							var fn = functions[index], kept = inputs.put(memos.database, fn.symbol.id, fn);
							if (kept != fn)
								functions[index] = kept;
							else
								memos.packFunction(kept);
						}
						// Hold every live unchanged slot when `inputs` grew or any previous function was removed so sweep drops only dead slots.
						var removedAny = matchedMid < midPrev;
						if (inputs.hasGrown() || removedAny) {
							for (index in 0...count) {
								var slot = inputs.slotOf(functions[index].symbol.id);
								if (slot >= 0)
									inputs.hold(memos.database, slot);
							}
							if (removedAny)
								inputs.markSweepNeeded();
						}
						previous = functions.copy();
						var start = memos.nextRun();
						if (changes != null)
							changes.producedStructural(start, sent, dirty, prevPos, count);
						sent = start;
						return;
					}
				}
			}
		}
		// Not compared, the functions are still named, so the next build tells its changes against them.
		sent = checks ? 0 : memos.nextRun();
		if (changes != null)
			changes.produced(sent, 0, null, count);
		for (index in 0...count) {
			var fn = functions[index], kept = inputs.put(memos.database, fn.symbol.id, fn);
			if (kept != fn)
				functions[index] = kept;
			else
				memos.packFunction(kept);
		}
		previous = checks ? null : functions.copy();
	}

	/** Forgets the last input, so the next build compares with none. */
	public function forget():Void {
		previous = null;
		sent = 0;
	}

	/** Estimated bytes the last input's list holds. */
	public function retainedBytes():Int
		return previous == null ? 0 : previous.length * 8;
}
