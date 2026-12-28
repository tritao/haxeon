package compiler.backend.wasm.lower;

import compiler.backend.wasm.WasmEncoder;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmCatchClause;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmTypeEquality;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.core.InternalError;
import portable.Arena;
import portable.io.ByteSink;

/** Small target-level cleanup passes over a lowered function body, safe before an external Wasm optimizer. */
class WasmOptimizer {
	/** How far past a local's write `forward` looks for its one read. */
	static inline final FORWARD_WINDOW = 256;

	/** The most instructions of one computation `sinkToRead` moves. */
	static inline final SINK_LIMIT = 32;

	/**
	 * Lowering gives every value a local, so most locals carry a value from where it is computed to its one use. This
	 * keeps such a value on the operand stack instead, and drops the slots no instruction uses any more:
	 *
	 * - a local written once and read once, when the instructions between the two leave the stack as they found it
	 *   and never reach below it, loses both: the value stays where it was computed, under what they push and pop. It is
	 *   computed at the same point as before, so their side effects keep their order. Only straight-line instructions
	 *   whose operands are known qualify (`stackEffect`); a call's come from `functionType`.
	 * - otherwise, when the value's computation has no side effect and cannot trap, it moves down to the read, as
	 *   LLVM's WebAssembly register stackifier sinks a definition to its use, unless something on the way writes a
	 *   local it reads (`sinkToRead`);
	 * - a write read only by the next instruction becomes a `local.tee`;
	 * - a write never read becomes a `drop`, so a computation that can trap still runs, and a constant or a read
	 *   followed by a `drop` goes away.
	 *
	 * The locals left then share slots where their values are never live at once (`WasmLocalCoalescing`), whose scratch
	 * goes in `arena`.
	 *
	 * On wasm32 a reference live across a safepoint is also read by its root snapshot, so it is never read once and
	 * stays in its local, where the collector finds it.
	 */
	public static function compactLocals(body:Array<WasmInstruction>, locals:Array<WasmLocal>, parameters:Int,
			arena:Arena,
			functionType:(Int) -> WasmFunctionType, ?structFieldCount:(Int) -> Int,
			?callIndirectType:(Int) -> Null<WasmFunctionType>):{
				body:Array<WasmInstruction>,
				locals:Array<WasmLocal>
			} {
		var current = body;
		while (true) {
			var next = forward(current, functionType, structFieldCount, callIndirectType);
			if (next == null)
				break;
			current = next;
		}
		var used:Map<Int, Bool> = [],
			indices:Map<Int, Int> = [],
			retained:Array<WasmLocal> = [];
		for (instruction in current)
			switch instruction {
				case LocalGet(index), LocalSet(index), LocalTee(index):
					used.set(index, true);
				default:
			}
		for (index in 0...locals.length)
			if (used.exists(parameters + index)) {
				indices.set(parameters + index, parameters + retained.length);
				retained.push(locals[index]);
			}
		function translated(index:Int):Int {
			if (index < parameters)
				return index;
			var result = indices.get(index);
			if (result == null)
				throw new InternalError('Missing Wasm local $index during compaction');
			return result;
		}
		var compacted = [for (instruction in current)
			switch instruction {
				case LocalGet(index): LocalGet(translated(index));
				case LocalSet(index): LocalSet(translated(index));
				case LocalTee(index): LocalTee(translated(index));
				default: instruction;
			}];
		var coalesced = WasmLocalCoalescing.run(compacted, retained, parameters, arena);
		return {body: optimize(coalesced.body), locals: coalesced.locals};
	}

	/** Minimum defined functions before optimizing/compacting in parallel. */
	static inline final PARALLEL_MIN_FUNCTIONS = 32;

	/** The scratch a compaction arena keeps for the next function; one that used more gives the rest back. */
	static inline final KEPT_SCRATCH_BYTES = 262144;

	/** Optimizes every non-pre-encoded function body in `module` (including runtime and adapter helpers). */
	public static function optimizeModule(module:WasmModule):Void
		compactAndOptimizeModule(module, null);

	/**
	 * Runs target-level `optimize` and local compaction (`compactLocals`) on every non-pre-encoded function body in
	 * `module`, parallelized across worker threads. `compactIndices` is accepted for callers that track lowered
	 * functions, while runtime and adapter helpers are also compacted so their locals coalesce and stackify.
	 */
	public static function compactAndOptimizeModule(module:WasmModule, ?compactIndices:Map<Int, Bool>):Void {
		var count = module.functions.length;
		if (count == 0)
			return;
		module.ensureFlattened();
		var threads = count >= PARALLEL_MIN_FUNCTIONS ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
		var importCount = module.imports.length;
		var functionTypes = [for (i in 0...module.functionCount()) module.functionType(i)];
		var structFieldCounts = [for (i in 0...module.knownTypeCount()) module.knownStructFieldCount(i)];
		var callIndirectTypes:Array<Null<WasmFunctionType>> = [for (i in 0...module.knownTypeCount())
			switch module.knownTypeAt(i).composite {
				case Func(type): type;
				default: null;
			}];
		if (threads <= 1) {
			var arena = new Arena();
			for (index in 0...count) {
				var fn = module.functions[index];
				if (fn.encodedBody != null || fn.body.length == 0)
					continue;
				var body = optimize(fn.body);
				recycle(arena);
				var compacted = compactLocals(body, fn.locals, fn.type.parameters.length, arena,
					idx -> functionTypes[idx], idx -> structFieldCounts[idx], idx -> callIndirectTypes[idx]);
				module.setFunction(importCount + index,
					new WasmFunction(fn.name, fn.type, compacted.locals, compacted.body));
			}
			return;
		}
		var functions = module.functions;
		var results:Array<Null<WasmFunction>> = [for (_ in 0...count) null];
		compiler.core.Parallel.forEachWith(count, threads, () -> new Arena(), (index, arena) -> {
			var fn = functions[index];
			if (fn.encodedBody != null || fn.body.length == 0)
				return;
			var body = optimize(fn.body);
			recycle(arena);
			var compacted = compactLocals(body, fn.locals, fn.type.parameters.length, arena,
				idx -> functionTypes[idx], idx -> structFieldCounts[idx], idx -> callIndirectTypes[idx]);
			results[index] = new WasmFunction(fn.name, fn.type, compacted.locals, compacted.body);
		}, 16);
		for (index in 0...count) {
			var updated = results[index];
			if (updated != null)
				module.setFunction(importCount + index, updated);
		}
	}

	/** Gives back what the last function allocated in `arena`, and the chunks past its first when that was much. */
	static function recycle(arena:Arena):Void {
		if (arena.usedBytes() > KEPT_SCRATCH_BYTES)
			arena.trim();
		else
			arena.reset();
	}

	/**
	 * Folds defined functions that share the exact same Wasm signature and encoded body into one canonical
	 * function, iterating to a fixed point so callers whose callees merged can also fold. Preserves all
	 * pre-encoded functions (`encodedBody != null`) at their original indices, and preserves `tableElements`
	 * slot numbering (only updating target function indices) so closure identity and patch tables stay intact.
	 *
	 * The bodies are written one after another in `scratch`, a contiguous sink whose content is dropped, and compared there.
	 */
	public static function foldIdenticalFunctions(module:WasmModule, scratch:ByteSink):Int {
		var importCount = module.imports.length;
		if (module.functions.length < 2)
			return 0;
		var totalRemoved = 0;
		var round = 0;
		while (round < 8) {
			round++;
			var count = module.functions.length;
			var lastOpaque = -1;
			for (i in 0...count)
				if (module.functions[i].encodedBody != null)
					lastOpaque = i;
			// Where each body lies in `scratch`: a canonical one's stays there.
			var starts = [for (_ in 0...count) 0], ends = [for (_ in 0...count) 0];
			scratch.clear();
			var typeIndices:Array<Int> = [for (i in 0...count) module.typeIndex(module.functions[i].type)];
			var buckets:Map<Int, Array<Int>> = [];
			var canonical:Array<Int> = [for (i in 0...count) i];
			var folded = 0;
			for (i in 0...count) {
				var fn = module.functions[i];
				if (fn.encodedBody != null)
					continue;
				var start = scratch.length;
				WasmEncoder.writeFunctionBody(scratch, fn);
				var end = scratch.length;
				starts[i] = start;
				ends[i] = end;
				var hash = bodyHash(typeIndices[i], scratch.storage(), start, end);
				var bucket = buckets.get(hash);
				var match = -1;
				if (bucket != null) {
					for (candidate in bucket) {
						if (typeIndices[candidate] == typeIndices[i]
							&& sameRange(scratch.storage(), starts[candidate], ends[candidate], start, end)) {
							match = candidate;
							break;
						}
					}
				}
				if (match >= 0) {
					scratch.clear(start);
					if (i > lastOpaque) {
						canonical[i] = match;
						folded++;
					} else {
						// Keep index stable for pre-encoded functions at `<= lastOpaque`, replacing the
						// duplicate body with a tiny forwarding stub while redirecting all known callers.
						var stubBody:Array<WasmInstruction> = [
							for (p in 0...fn.type.parameters.length) LocalGet(p)
						];
						stubBody.push(Call(importCount + match));
						var stubFn = new WasmFunction(fn.name, fn.type, [], stubBody);
						if (encodedLength(scratch, stubFn) < end - start) {
							canonical[i] = match;
							module.functions[i] = stubFn;
							folded++;
						}
					}
				} else {
					if (bucket == null)
						buckets.set(hash, [i]);
					else
						bucket.push(i);
				}
			}
			if (folded == 0)
				break;
			var newFunctions:Array<WasmFunction> = [];
			var oldToNew:Array<Int> = [for (i in 0...importCount) i];
			var definedToNew:Array<Int> = [for (_ in 0...count) -1];
			var removedThisRound = 0;
			for (i in 0...count)
				if (canonical[i] == i || i <= lastOpaque) {
					definedToNew[i] = importCount + newFunctions.length;
					newFunctions.push(module.functions[i]);
				} else {
					removedThisRound++;
				}
			totalRemoved += removedThisRound;
			for (i in 0...count)
				oldToNew.push(definedToNew[canonical[i]]);
			for (index in 0...newFunctions.length) {
				var fn = newFunctions[index];
				if (fn.encodedBody != null)
					continue;
				var body = fn.body;
				var bodyChanged = false;
				for (k in 0...body.length)
					switch body[k] {
						case Call(target) if (oldToNew[target] != target):
							bodyChanged = true;
							break;
						default:
					}
				if (bodyChanged) {
					var rewritten = [for (ins in body) switch ins {
						case Call(target): Call(oldToNew[target]);
						default: ins;
					}];
					newFunctions[index] = new WasmFunction(fn.name, fn.type, fn.locals, rewritten);
				}
			}
			module.functions.splice(0, module.functions.length);
			for (fn in newFunctions)
				module.functions.push(fn);
			for (i in 0...module.exports.length) {
				var exp = module.exports[i];
				if (exp.functionIndex >= 0 && oldToNew[exp.functionIndex] != exp.functionIndex)
					module.exports[i] = {name: exp.name, functionIndex: oldToNew[exp.functionIndex]};
			}
			if (module.start != null)
				module.start = oldToNew[module.start];
			for (i in 0...module.tableElements.length) {
				var target = module.tableElements[i];
				if (oldToNew[target] != target)
					module.tableElements[i] = oldToNew[target];
			}
		}
		totalRemoved += foldParameterizedFunctions(module, scratch);
		return totalRemoved;
	}

	static inline final MAX_PARAM_ICF_CONSTS = 4;

	/**
	 * Outlines defined functions that share the exact same Wasm signature, locals, and instruction skeleton
	 * except for up to `MAX_PARAM_ICF_CONSTS` distinct `i32.const` columns into one shared helper with
	 * appended `i32` parameters. Each original function stays at its existing index as a tiny forwarding stub,
	 * preserving function indices, table slots, exports, and patch metadata. `scratch` is as in `foldIdenticalFunctions`.
	 */
	public static function foldParameterizedFunctions(module:WasmModule, scratch:ByteSink):Int {
		var importCount = module.imports.length;
		var count = module.functions.length;
		if (count < 2)
			return 0;
		var typeIndices:Array<Int> = [for (i in 0...count) module.typeIndex(module.functions[i].type)];
		// The skeleton of a function is its body with every constant written as 0; each lies in `scratch` from `starts` to `ends`.
		var starts = [for (_ in 0...count) 0], ends = [for (_ in 0...count) 0];
		scratch.clear();
		var constPositions:Array<Null<Array<Int>>> = [for (_ in 0...count) null];
		var constValues:Array<Null<Array<Int>>> = [for (_ in 0...count) null];
		var buckets:Map<Int, Array<Int>> = [];
		for (i in 0...count) {
			var fn = module.functions[i];
			if (fn.encodedBody != null || fn.body.length < 16)
				continue;
			var body = fn.body, constant = false;
			for (instruction in body)
				if (instruction.match(I32Const(_))) {
					constant = true;
					break;
				}
			if (!constant)
				continue;
			starts[i] = scratch.length;
			WasmEncoder.writeFunctionBody(scratch, fn, true);
			ends[i] = scratch.length;
			var hash = bodyHash(typeIndices[i], scratch.storage(), starts[i], ends[i]);
			var bucket = buckets.get(hash);
			if (bucket == null)
				buckets.set(hash, [i]);
			else
				bucket.push(i);
		}
		var outlined = 0;
		var helperSerial = 0;
		for (bucket in buckets) {
			if (bucket.length < 2)
				continue;
			for (idx in bucket) {
				var body = module.functions[idx].body, positions:Array<Int> = [], values:Array<Int> = [];
				for (p in 0...body.length)
					switch body[p] {
						case I32Const(v):
							positions.push(p);
							values.push(v);
						default:
					}
				constPositions[idx] = positions;
				constValues[idx] = values;
			}
			// Split hash collisions into exact skeleton equivalence classes.
			var classes:Array<Array<Int>> = [];
			for (idx in bucket) {
				var pos = constPositions[idx];
				var fn = module.functions[idx];
				if (pos == null)
					continue;
				var placed = false;
				for (cls in classes) {
					var rep = cls[0];
					var repPos = constPositions[rep];
					if (typeIndices[rep] == typeIndices[idx]
						&& module.functions[rep].body.length == fn.body.length
						&& repPos != null && repPos.length == pos.length
						&& sameRange(scratch.storage(), starts[rep], ends[rep], starts[idx], ends[idx])) {
						var samePos = true;
						for (k in 0...pos.length)
							if (repPos[k] != pos[k]) {
								samePos = false;
								break;
							}
						if (samePos) {
							cls.push(idx);
							placed = true;
							break;
						}
					}
				}
				if (!placed)
					classes.push([idx]);
			}
			for (cls in classes) {
				if (cls.length < 2)
					continue;
				var used:Array<Bool> = [for (_ in 0...cls.length) false];
				for (seedIndex in 0...cls.length) {
					if (used[seedIndex])
						continue;
					var group:Array<Int> = [cls[seedIndex]];
					used[seedIndex] = true;
					var columns = computeVaryingColumns(group, constValues);
					for (candIndex in (seedIndex + 1)...cls.length) {
						if (used[candIndex])
							continue;
						group.push(cls[candIndex]);
						var nextColumns = computeVaryingColumns(group, constValues);
						if (nextColumns.length <= MAX_PARAM_ICF_CONSTS) {
							columns = nextColumns;
							used[candIndex] = true;
						} else {
							group.pop();
						}
					}
					if (group.length < 2 || columns.length == 0 || columns.length > MAX_PARAM_ICF_CONSTS)
						continue;
					var repIdx = group[0];
					var repFn = module.functions[repIdx];
					var repPos = constPositions[repIdx];
					if (repPos == null)
						continue;
					var baseParamCount = repFn.type.parameters.length;
					var paramCount = columns.length;
					var posToCol:Map<Int, Int> = [];
					for (col in 0...paramCount)
						for (constSlot in columns[col])
							posToCol.set(repPos[constSlot], col);
					var sharedParams = repFn.type.parameters.copy();
					for (_ in 0...paramCount)
						sharedParams.push(I32);
					var sharedType:WasmFunctionType = {parameters: sharedParams, results: repFn.type.results};
					var sharedBody:Array<WasmInstruction> = [for (p in 0...repFn.body.length) {
						var col = posToCol.get(p);
						if (col != null)
							LocalGet(baseParamCount + col);
						else
							switch repFn.body[p] {
								case LocalGet(l): LocalGet(l >= baseParamCount ? l + paramCount : l);
								case LocalSet(l): LocalSet(l >= baseParamCount ? l + paramCount : l);
								case LocalTee(l): LocalTee(l >= baseParamCount ? l + paramCount : l);
								default: repFn.body[p];
							}
					}];
					var sharedIndex = importCount + module.functions.length;
					var sharedFn = new WasmFunction("$icf:" + helperSerial, sharedType, repFn.locals.copy(),
						sharedBody);
					var oldBytes = 0;
					var stubs:Array<WasmFunction> = [];
					var stubBytes = 0;
					for (memberIdx in group) {
						var memberFn = module.functions[memberIdx];
						var memberVals = constValues[memberIdx];
						if (memberVals == null)
							continue;
						oldBytes += encodedLength(scratch, memberFn);
						var stubBody:Array<WasmInstruction> = [for (p in 0...baseParamCount) LocalGet(p)];
						for (col in 0...paramCount)
							stubBody.push(I32Const(memberVals[columns[col][0]]));
						stubBody.push(Call(sharedIndex));
						var stubFn = new WasmFunction(memberFn.name, memberFn.type, [], stubBody);
						stubBytes += encodedLength(scratch, stubFn);
						stubs.push(stubFn);
					}
					var newBytes = encodedLength(scratch, sharedFn) + stubBytes + 16;
					if (newBytes >= oldBytes)
						continue;
					helperSerial++;
					module.functions.push(sharedFn);
					for (k in 0...group.length)
						module.functions[group[k]] = stubs[k];
					outlined += group.length - 1;
				}
			}
		}
		return outlined;
	}

	/**
	 * Groups `i32.const` slots whose values vary across `group` into deduplicated parameter columns
	 * (two slots that carry the same constant value in every group member share one parameter).
	 */
	static function computeVaryingColumns(group:Array<Int>,
			constValues:Array<Null<Array<Int>>>):Array<Array<Int>> {
		var firstVals = constValues[group[0]];
		if (firstVals == null)
			return [];
		var columns:Array<Array<Int>> = [];
		for (slot in 0...firstVals.length) {
			var v0 = firstVals[slot];
			var varies = false;
			for (m in 1...group.length) {
				var mv = constValues[group[m]];
				if (mv != null && mv[slot] != v0) {
					varies = true;
					break;
				}
			}
			if (!varies)
				continue;
			var matched = false;
			for (col in columns) {
				var repSlot = col[0];
				var same = true;
				for (m in 0...group.length) {
					var mv = constValues[group[m]];
					if (mv == null || mv[slot] != mv[repSlot]) {
						same = false;
						break;
					}
				}
				if (same) {
					col.push(slot);
					matched = true;
					break;
				}
			}
			if (!matched)
				columns.push([slot]);
		}
		return columns;
	}

	static function bodyHash(typeIndex:Int, bytes:haxe.io.Bytes, start:Int, end:Int):Int {
		var hash = (typeIndex * 16777619) ^ (end - start);
		for (i in start...end)
			hash = (hash ^ bytes.get(i)) * 16777619;
		return hash;
	}

	/** Whether the bytes from `leftStart` to `leftEnd` are those from `start` to `end`. */
	static function sameRange(bytes:haxe.io.Bytes, leftStart:Int, leftEnd:Int, start:Int, end:Int):Bool {
		if (leftEnd - leftStart != end - start)
			return false;
		for (i in 0...end - start)
			if (bytes.get(leftStart + i) != bytes.get(start + i))
				return false;
		return true;
	}

	/** How many bytes the body of `fn` takes, written after what `scratch` holds, which it leaves as it was. */
	static function encodedLength(scratch:ByteSink, fn:WasmFunction):Int {
		var start = scratch.length;
		WasmEncoder.writeFunctionBody(scratch, fn);
		var length = scratch.length - start;
		scratch.clear(start);
		return length;
	}

	/**
	 * Merges adjacent active data segments (including <= 8-byte alignment gaps) even when the module also carries
	 * passive data segments, remapping passive segment indices in `memory.init`, `data.drop`, and `array.new_data`.
	 */
	public static function coalesceDataSegments(module:WasmModule):Int {
		var data = module.data;
		if (data.length <= 1)
			return 0;
		var merged:Array<compiler.backend.wasm.WasmModule.WasmDataSegment> = [],
			oldToNew:Array<Int> = [for (_ in 0...data.length) -1],
			index = 0,
			passiveMoved = false;
		while (index < data.length) {
			var first = data[index];
			if (first.passive == true) {
				var target = merged.length;
				oldToNew[index] = target;
				if (target != index)
					passiveMoved = true;
				merged.push(first);
				index++;
				continue;
			}
			var end = first.offset + first.bytes.length,
				last = index;
			while (last + 1 < data.length) {
				var next = data[last + 1];
				if (next.passive == true)
					break;
				var gap = next.offset - end;
				if (gap < 0 || gap > 8)
					break;
				end = next.offset + next.bytes.length;
				last++;
			}
			var target = merged.length;
			if (last == index) {
				oldToNew[index] = target;
				merged.push(first);
			} else {
				var combined = haxe.io.Bytes.alloc(end - first.offset);
				for (i in index...(last + 1)) {
					oldToNew[i] = target;
					var seg = data[i];
					combined.blit(seg.offset - first.offset, seg.bytes, 0, seg.bytes.length);
				}
				merged.push({offset: first.offset, bytes: combined, censusCategory: first.censusCategory});
			}
			index = last + 1;
		}
		var removed = data.length - merged.length;
		if (removed == 0)
			return 0;
		if (passiveMoved) {
			for (i in 0...module.functions.length) {
				var fn = module.functions[i];
				if (fn.encodedBody != null)
					continue;
				var body = fn.body,
					changed = false;
				for (k in 0...body.length)
					switch body[k] {
						case MemoryInit(d) | DataDrop(d) | ArrayNewData(_, d) if (oldToNew[d] != d):
							changed = true;
							break;
						default:
					}
				if (changed) {
					var rewritten = [for (ins in body) switch ins {
						case MemoryInit(d): MemoryInit(oldToNew[d]);
						case DataDrop(d): DataDrop(oldToNew[d]);
						case ArrayNewData(t, d): ArrayNewData(t, oldToNew[d]);
						default: ins;
					}];
					module.functions[i] = new WasmFunction(fn.name, fn.type, fn.locals, rewritten);
				}
			}
		}
		data.splice(0, data.length);
		for (seg in merged)
			data.push(seg);
		return removed;
	}

	/** One round of `compactLocals`' rewrites, or null when none applies. */
	static function forward(body:Array<WasmInstruction>, functionType:(Int) -> WasmFunctionType,
			structFieldCount:Null<(Int) -> Int>,
			callIndirectType:Null<(Int) -> Null<WasmFunctionType>>):Null<Array<WasmInstruction>> {
		var readCounts:Map<Int, Int> = [], writes:Map<Int, Int> = [];
		for (instruction in body)
			switch instruction {
				case LocalGet(index):
					readCounts.set(index, (readCounts.get(index) ?? 0) + 1);
				case LocalSet(index), LocalTee(index):
					writes.set(index, (writes.get(index) ?? 0) + 1);
				default:
			}
		var result = body.copy(),
			removed = [for (_ in 0...body.length) false],
			changed = false,
			moved:Map<Int, Array<WasmInstruction>> = [];
		// A rewrite leaves the instructions up to here alone for the rest of this round, so no later one moves a value
		// across a range an earlier one counted on.
		var settled = -1;
		for (index in 0...body.length) {
			if (index <= settled)
				continue;
			switch body[index] {
				case LocalSet(local):
					var readCount = readCounts.get(local) ?? 0;
					if (readCount == 0) {
						result[index] = Drop;
						changed = true;
					} else if (readCount == 1 && writes.get(local) == 1) {
						var read = onlyRead(body, index, local, functionType, structFieldCount, callIndirectType);
						if (read >= 0) {
							removed[index] = removed[read] = true;
							settled = read;
							changed = true;
						} else {
							var sunk = sinkToRead(body, index, local, settled, functionType, structFieldCount,
								callIndirectType);
							if (sunk != null) {
								for (position in sunk.start...index + 1)
									removed[position] = true;
								moved.set(sunk.read, body.slice(sunk.start, index));
								settled = sunk.read;
								changed = true;
							}
						}
					} else if (index + 1 < body.length && reads(body[index + 1], local)) {
						result[index] = LocalTee(local);
						removed[index + 1] = true;
						settled = index + 1;
						changed = true;
					}
				case LocalTee(local) if (!readCounts.exists(local)):
					removed[index] = true;
					changed = true;
				default:
			}
		}
		var next:Array<WasmInstruction> = [];
		for (index in 0...result.length) {
			var tree = moved.get(index);
			if (tree != null) {
				for (instruction in tree)
					next.push(instruction);
				continue;
			}
			if (!removed[index]) {
				var instruction = result[index];
				if (instruction.match(Drop) && next.length > 0 && pureProducer(next[next.length - 1])) {
					next.pop();
					changed = true;
					continue;
				}
				next.push(instruction);
			}
		}
		return changed ? next : null;
	}

	/**
	 * The position of the read of `local` that follows its write at `write`, when everything between leaves the stack
	 * as it found it without reaching below it, or -1.
	 */
	static function onlyRead(body:Array<WasmInstruction>, write:Int, local:Int,
			functionType:(Int) -> WasmFunctionType, structFieldCount:Null<(Int) -> Int>,
			callIndirectType:Null<(Int) -> Null<WasmFunctionType>>):Int {
		var height = 0, end = Std.int(Math.min(body.length, write + 1 + FORWARD_WINDOW));
		for (index in write + 1...end) {
			var instruction = body[index];
			if (reads(instruction, local))
				return height == 0 ? index : -1;
			var effect = stackEffect(instruction, functionType, structFieldCount, callIndirectType);
			if (effect < 0)
				return -1;
			height -= effect >> 8;
			if (height < 0)
				return -1;
			height += effect & 0xff;
		}
		return -1;
	}

	/**
	 * Where the value a write at `write` stores is computed, from `start`, and where its one read is, when that
	 * computation can move down to the read instead: it has no side effect and cannot trap, it starts after `settled`,
	 * and nothing on the way writes a local it reads. Null otherwise.
	 */
	static function sinkToRead(body:Array<WasmInstruction>, write:Int, local:Int, settled:Int,
			functionType:(Int) -> WasmFunctionType, structFieldCount:Null<(Int) -> Int>,
			callIndirectType:Null<(Int) -> Null<WasmFunctionType>>):Null<{
				start:Int,
				read:Int
			}> {
		var needed = 1, start = write, inputs:Map<Int, Bool> = [];
		while (needed > 0) {
			start--;
			if (start <= settled || write - start > SINK_LIMIT)
				return null;
			var instruction = body[start];
			if (!movable(instruction))
				return null;
			switch instruction {
				case LocalGet(index):
					inputs.set(index, true);
				default:
			}
			var effect = stackEffect(instruction, functionType, structFieldCount, callIndirectType),
				pushes = effect & 0xff;
			if (pushes > needed)
				return null;
			needed += (effect >> 8) - pushes;
		}
		var end = Std.int(Math.min(body.length, write + 1 + FORWARD_WINDOW));
		for (index in write + 1...end) {
			var instruction = body[index];
			if (reads(instruction, local))
				return {start: start, read: index};
			if (stackEffect(instruction, functionType, structFieldCount, callIndirectType) < 0)
				return null;
			switch instruction {
				case LocalSet(written) | LocalTee(written) if (inputs.exists(written)):
					return null;
				default:
			}
		}
		return null;
	}

	/** An instruction that reads only locals and its operands, and cannot trap. */
	static function movable(instruction:WasmInstruction):Bool
		return switch instruction {
			case LocalGet(_) | I32Const(_) | I64Const(_) | F32Const(_) | F64Const(_) | RefNull(_) | I32Add | I32Sub
				| I32Mul | I32And | I32Xor | I32Or | I32Shl | I32ShrS | I32ShrU | I32Eqz | I32Eq | I32LtS | I32LeS
				| I32LtU | I32LeU | I64Add | I64Sub | I64Mul | I64And | I64Xor | I64Or | I64Shl | I64ShrS | I64ShrU
				| I64Eqz | I64Eq | I64LtS | I64LtU | I64LeS | I64LeU | F32Add | F32Sub | F32Mul | F32Div | F64Add
				| F64Sub | F64Mul | F64Div | F64Ceil | F64Floor | F64Sqrt | F64Abs | F64Min | F64Max | F32Eq | F32Lt
				| F32Le | F64Eq | F64Lt | F64Le | F64ConvertI32S | F64ConvertI64S | F64ConvertI32U | F64ConvertI64U
				| I64ExtendI32S | I64ExtendI32U | F64PromoteF32 | F32DemoteF64 | I32WrapI64 | I32ReinterpretF32
				| F32ReinterpretI32 | I64ReinterpretF64 | F64ReinterpretI64 | RefIsNull | RefEq | RefTest(_):
				true;
			default: false;
		};

	/** A straight-line instruction's operands popped (high byte) and results pushed (low byte), or -1 when unknown. */
	static function stackEffect(instruction:WasmInstruction, functionType:(Int) -> WasmFunctionType,
			structFieldCount:Null<(Int) -> Int>, callIndirectType:Null<(Int) -> Null<WasmFunctionType>>):Int {
		inline function effect(pops:Int, pushes:Int):Int
			return (pops << 8) | pushes;
		return switch instruction {
			case Nop: effect(0, 0);
			case LocalGet(_) | GlobalGet(_) | I32Const(_) | I64Const(_) | F32Const(_) | F64Const(_) | RefNull(_)
				| MemorySize | StructNewDefault(_):
				effect(0, 1);
			case LocalSet(_) | GlobalSet(_) | Drop: effect(1, 0);
			case LocalTee(_) | MemoryGrow | I32Load(_) | I32Load8S(_) | I32Load8U(_) | I32Load16S(_) | I32Load16U(_)
				| I64Load(_) | F32Load(_) | F64Load(_) | I32Eqz | I64Eqz | F64Ceil | F64Floor | F64Sqrt | F64Abs
				| F64ConvertI32S | F64ConvertI64S | F64ConvertI32U | F64ConvertI64U | I64ExtendI32S | I64ExtendI32U
				| F64PromoteF32 | F32DemoteF64 | I32WrapI64 | I32FromF64 | I64FromF64 | I32ReinterpretF32
				| F32ReinterpretI32 | I64ReinterpretF64 | F64ReinterpretI64 | RefIsNull | RefTest(_) | RefCast(_)
				| StructGet(_, _) | StructGetSigned(_, _) | StructGetUnsigned(_, _) | ArrayNewDefault(_) | ArrayLen:
				effect(1, 1);
			case I32Store(_) | I32Store8(_) | I32Store16(_) | I64Store(_) | F32Store(_) | F64Store(_)
				| StructSet(_, _):
				effect(2, 0);
			case I32Add | I32Sub | I32Mul | I32DivS | I32RemS | I32DivU | I32RemU | I32And | I32Xor | I32Or | I32Shl
				| I32ShrS | I32ShrU | I32Eq | I32LtS | I32LeS | I32LtU | I32LeU | I64Add | I64Sub | I64Mul | I64DivS
				| I64RemS | I64DivU | I64RemU | I64And | I64Xor | I64Or | I64Shl | I64ShrS | I64ShrU | I64Eq | I64LtS
				| I64LtU | I64LeS | I64LeU | F32Add | F32Sub | F32Mul | F32Div | F64Add | F64Sub | F64Mul | F64Div
				| F64Min | F64Max | F32Eq | F32Lt | F32Le | F64Eq | F64Lt | F64Le | RefEq | ArrayNew(_)
				| ArrayNewData(_, _) | ArrayGet(_) | ArrayGetSigned(_) | ArrayGetUnsigned(_):
				effect(2, 1);
			case MemoryCopy | MemoryFill | MemoryInit(_) | ArraySet(_): effect(3, 0);
			case DataDrop(_): effect(0, 0);
			case ArrayFill(_): effect(4, 0);
			case ArrayCopy(_, _): effect(5, 0);
			case StructNew(typeIndex) if (structFieldCount != null):
				var fields = structFieldCount(typeIndex);
				fields >= 0 && fields < 256 ? effect(fields, 1) : -1;
			case Call(index):
				var type = functionType(index);
				type.parameters.length < 256 && type.results.length < 256 ? effect(type.parameters.length,
					type.results.length) : -1;
			case CallIndirect(typeIndex) if (callIndirectType != null):
				var type = callIndirectType(typeIndex);
				type != null && type.parameters.length + 1 < 256 && type.results.length < 256
					? effect(type.parameters.length + 1, type.results.length) : -1;
			default: -1;
		};
	}

	static function reads(instruction:WasmInstruction, local:Int):Bool
		return switch instruction {
			case LocalGet(index): index == local;
			default: false;
		};

	static function pureProducer(instruction:WasmInstruction):Bool
		return switch instruction {
			case I32Const(_) | I64Const(_) | F32Const(_) | F64Const(_) | RefNull(_) | LocalGet(_) | GlobalGet(_): true;
			default: false;
		};

	public static function optimize(input:Array<WasmInstruction>):Array<WasmInstruction> {
		var current = input, everChanged = false;
		while (true) {
			var peep = peepholePass(current);
			if (peep != null) {
				current = peep;
				everChanged = true;
			}
			var cf = controlFlowPass(current);
			if (cf != null) {
				current = cf;
				everChanged = true;
				continue;
			}
			if (peep == null)
				break;
		}
		return everChanged ? current : input;
	}

	static function peepholePass(current:Array<WasmInstruction>):Null<Array<WasmInstruction>> {
		var next:Array<WasmInstruction> = [], index = 0, changed = false;
		while (index < current.length) {
			if (current[index] == Nop) {
				index++;
				changed = true;
				continue;
			}
			if (index + 1 < current.length) {
				var pair = rewritePair(current[index], current[index + 1]);
				if (pair != null)
					switch pair {
						case RemovePair:
							index += 2;
							changed = true;
							continue;
						case ReplacePair(instruction):
							next.push(instruction);
							index += 2;
							changed = true;
							continue;
					}
			}
			if (index + 2 < current.length) {
				switch [current[index], current[index + 1], current[index + 2]] {
					case [I32Eqz, I32Eqz, If(result)]:
						next.push(If(result));
						index += 3;
						changed = true;
						continue;
					case [I32Eqz, I32Eqz, BrIf(depth)]:
						next.push(BrIf(depth));
						index += 3;
						changed = true;
						continue;
					case [I32Eqz, I32Eqz, I32Eqz]:
						next.push(I32Eqz);
						index += 3;
						changed = true;
						continue;
					case [producer, I32Eqz, I32Eqz] if (isBoolProducer(producer)):
						next.push(producer);
						index += 3;
						changed = true;
						continue;
					case [RefNull(_), LocalGet(local), RefEq]:
						next.push(LocalGet(local));
						next.push(RefIsNull);
						index += 3;
						changed = true;
						continue;
					case [I32Const(0), LocalGet(local), I32Eq]:
						next.push(LocalGet(local));
						next.push(I32Eqz);
						index += 3;
						changed = true;
						continue;
					case [I32Const(0), GlobalGet(global), I32Eq]:
						next.push(GlobalGet(global));
						next.push(I32Eqz);
						index += 3;
						changed = true;
						continue;
					case [I32Const(0), LocalGet(local), I32Add | I32Or | I32Xor]:
						next.push(LocalGet(local));
						index += 3;
						changed = true;
						continue;
					case [I32Const(1), LocalGet(local), I32Mul]:
						next.push(LocalGet(local));
						index += 3;
						changed = true;
						continue;
					case [I32Const(-1), LocalGet(local), I32And]:
						next.push(LocalGet(local));
						index += 3;
						changed = true;
						continue;
					default:
				}
				var folded:Null<WasmInstruction> = fold(current[index], current[index + 1], current[index + 2]);
				if (folded != null) {
					next.push(folded);
					index += 3;
					changed = true;
					continue;
				}
			}
			next.push(current[index++]);
		}
		return changed ? next : null;
	}

	/**
	 * Simplifies structured control flow emitted by lowering:
	 * - drops unreachable instructions after `br`, `br_table`, `return`, `throw`, or `unreachable` within a block;
	 * - removes fallthrough `br` instructions that jump straight to enclosing void `block`/`if` ends;
	 * - removes empty `else` branches (`else; end`);
	 * - turns `if; br d; end` and `if; br d; else <body>; end` into `br_if (d - 1)` (and the mirrored `else; br d` into
	 *   `i32.eqz; br_if (d - 1)`), eliminating the `if` scope;
	 * - folds `i32.eqz; if <then> else <else> end` by swapping the branches;
	 * - unwraps unreferenced void `block ... end` scopes;
	 * - drops a redundant `return` at the very end of a function body.
	 */
	static function controlFlowPass(body:Array<WasmInstruction>):Null<Array<WasmInstruction>> {
		var next:Array<WasmInstruction> = [],
			frames:Array<ControlFrame> = [],
			index = 0,
			length = body.length,
			bounds = controlBounds(body),
			changed = false;
		while (index < length) {
			var instruction = body[index];
			switch instruction {
				case I32Const(value) if (index + 1 < length && body[index + 1].match(If(_))):
					var ifPos = index + 1,
						elsePos = bounds.elses[ifPos],
						endPos = bounds.ends[ifPos];
					if (endPos >= 0) {
						var result = switch body[ifPos] {
							case If(r): r;
							default: null;
						};
						if (value != 0) {
							var thenEnd = elsePos >= 0 ? elsePos : endPos;
							next.push(Block(result));
							for (pos in ifPos + 1...thenEnd)
								next.push(body[pos]);
							next.push(End);
						} else if (elsePos >= 0) {
							next.push(Block(result));
							for (pos in elsePos + 1...endPos)
								next.push(body[pos]);
							next.push(End);
						}
						index = endPos + 1;
						changed = true;
						continue;
					}
					next.push(instruction);
					index++;
				case I32Eqz if (index + 1 < length && body[index + 1].match(If(_))):
					var ifPos = index + 1,
						elsePos = bounds.elses[ifPos],
						endPos = bounds.ends[ifPos];
					if (elsePos >= 0 && endPos >= 0) {
						next.push(body[ifPos]);
						for (pos in elsePos + 1...endPos)
							next.push(body[pos]);
						next.push(Else);
						for (pos in ifPos + 1...elsePos)
							next.push(body[pos]);
						next.push(End);
						index = endPos + 1;
						changed = true;
						continue;
					}
					next.push(instruction);
					index++;
				case Block(result):
					var endPos = bounds.ends[index];
					if (endPos >= 0 && !hasBranchTo(body, index + 1, endPos, 0)) {
						emitShifted(next, body, index + 1, endPos, -1);
						index = endPos + 1;
						changed = true;
						continue;
					}
					frames.push({kind: KBlock, result: result});
					next.push(instruction);
					index++;
				case Loop(result):
					var endPos = bounds.ends[index];
					if (endPos >= 0 && !hasBranchTo(body, index + 1, endPos, 0)) {
						emitShifted(next, body, index + 1, endPos, -1);
						index = endPos + 1;
						changed = true;
						continue;
					}
					frames.push({kind: KLoop, result: result});
					next.push(instruction);
					index++;
				case Try(result):
					frames.push({kind: KTry, result: result});
					next.push(instruction);
					index++;
				case TryTable(result, _):
					frames.push({kind: KTryTable, result: result});
					next.push(instruction);
					index++;
				case If(null):
					var elsePos = bounds.elses[index],
						endPos = bounds.ends[index];
					// Empty `if; end` -> `drop` (condition).
					if (elsePos < 0 && endPos == index + 1) {
						next.push(Drop);
						index = endPos + 1;
						changed = true;
						continue;
					}
					// `if; else; <body>; end` -> `i32.eqz; if; <body>; end`
					if (elsePos == index + 1 && endPos > elsePos + 1) {
						next.push(I32Eqz);
						next.push(If(null));
						for (pos in elsePos + 1...endPos)
							next.push(body[pos]);
						next.push(End);
						index = endPos + 1;
						changed = true;
						continue;
					}
					// `if; i32.const 1/0; local.set $x; else; i32.const 0/1; local.set $x; end`
					// and `if; i32.const 1/0; return; else; i32.const 0/1; return; end`
					if (elsePos == index + 3 && endPos == elsePos + 3) {
						switch [body[index + 1], body[index + 2], body[elsePos + 1], body[elsePos + 2]] {
							case [I32Const(1), LocalSet(a), I32Const(0), LocalSet(b)] if (a == b):
								next.push(I32Eqz);
								next.push(I32Eqz);
								next.push(LocalSet(a));
								index = endPos + 1;
								changed = true;
								continue;
							case [I32Const(0), LocalSet(a), I32Const(1), LocalSet(b)] if (a == b):
								next.push(I32Eqz);
								next.push(LocalSet(a));
								index = endPos + 1;
								changed = true;
								continue;
							case [I32Const(1), Return, I32Const(0), Return]:
								next.push(I32Eqz);
								next.push(I32Eqz);
								next.push(Return);
								index = endPos + 1;
								changed = true;
								continue;
							case [I32Const(0), Return, I32Const(1), Return]:
								next.push(I32Eqz);
								next.push(Return);
								index = endPos + 1;
								changed = true;
								continue;
							default:
						}
					}
					// `if; br d; end` -> `br_if (d - 1)` when `d` targets a 0-arity enclosing label.
					if (elsePos < 0 && endPos == index + 2) {
						switch body[index + 1] {
							case Br(depth) if (canBranchZero(frames, depth)):
								next.push(BrIf(depth - 1));
								index = endPos + 1;
								changed = true;
								continue;
							default:
						}
					}
					// `if; br d; else <body>; end` -> `br_if (d - 1); <body>`
					if (elsePos == index + 2 && endPos >= 0) {
						switch body[index + 1] {
							case Br(depth) if (canBranchZero(frames, depth)
								&& !hasBranchTo(body, elsePos + 1, endPos, 0)):
								next.push(BrIf(depth - 1));
								emitShifted(next, body, elsePos + 1, endPos, -1);
								index = endPos + 1;
								changed = true;
								continue;
							default:
						}
					}
					// `if; <body>; else; br d; end` -> `i32.eqz; br_if (d - 1); <body>` (only if `br d` is not a fallthrough).
					if (elsePos > index && endPos == elsePos + 2) {
						switch body[elsePos + 1] {
							case Br(depth) if (canBranchZero(frames, depth)
								&& !isFallthroughBr(body, elsePos + 1, depth,
								frames.concat([{kind: KIf, result: null}]), bounds)
								&& !hasBranchTo(body, index + 1, elsePos, 0)):
								next.push(I32Eqz);
								next.push(BrIf(depth - 1));
								emitShifted(next, body, index + 1, elsePos, -1);
								index = endPos + 1;
								changed = true;
								continue;
							default:
						}
					}
					frames.push({kind: KIf, result: null});
					next.push(instruction);
					index++;
				case If(I32):
					var elsePos = bounds.elses[index],
						endPos = bounds.ends[index];
					if (elsePos == index + 2 && endPos == elsePos + 2) {
						switch [body[index + 1], body[elsePos + 1]] {
							case [I32Const(1), I32Const(0)]:
								next.push(I32Eqz);
								next.push(I32Eqz);
								index = endPos + 1;
								changed = true;
								continue;
							case [I32Const(0), I32Const(1)]:
								next.push(I32Eqz);
								index = endPos + 1;
								changed = true;
								continue;
							default:
						}
					}
					frames.push({kind: KIf, result: I32});
					next.push(instruction);
					index++;
				case If(result):
					frames.push({kind: KIf, result: result});
					next.push(instruction);
					index++;
				case Else:
					if (index + 1 < length && body[index + 1] == End) {
						index++;
						changed = true;
						continue;
					}
					next.push(instruction);
					index++;
				case End:
					if (frames.length > 0)
						frames.pop();
					next.push(instruction);
					index++;
				case Br(depth):
					var afterDead = skipDeadTail(body, index + 1);
					if (afterDead > index + 1)
						changed = true;
					if (isFallthroughBr(body, afterDead - 1, depth, frames, bounds)) {
						index = afterDead;
						changed = true;
						continue;
					}
					next.push(instruction);
					index = afterDead;
				case BrIf(depth) if (isFallthroughBr(body, index, depth, frames, bounds)):
					next.push(Drop);
					index++;
					changed = true;
				case BrTable(_, _) | Return | Throw(_) | Unreachable:
					next.push(instruction);
					var afterDead = skipDeadTail(body, index + 1);
					if (afterDead > index + 1)
						changed = true;
					index = afterDead;
				default:
					next.push(instruction);
					index++;
			}
		}
		if (next.length > 0 && next[next.length - 1] == Return) {
			next.pop();
			changed = true;
		}
		return changed ? next : null;
	}

	/** Whether `Br(depth)` inside an `If(null)` targets an outer frame in `frames` whose branch arity is 0. */
	static function canBranchZero(frames:Array<ControlFrame>, depth:Int):Bool {
		if (depth < 1 || depth > frames.length)
			return false;
		var target = frames[frames.length - depth];
		return target.kind == KLoop || target.result == null;
	}

	/** Skips unreachable instructions following an unconditional transfer up to `Else`, `Catch`, or `End` at depth 0. */
	static function skipDeadTail(body:Array<WasmInstruction>, start:Int):Int {
		var pos = start, depth = 0;
		while (pos < body.length) {
			switch body[pos] {
				case Block(_) | Loop(_) | If(_) | Try(_) | TryTable(_, _):
					depth++;
				case Else | Catch(_) if (depth == 0):
					return pos;
				case End:
					if (depth == 0)
						return pos;
					depth--;
				default:
			}
			pos++;
		}
		return pos;
	}

	/**
	 * The `Else` and `End` of each control opener of `body`, and the `End` of each `Else`, by position: -1 where there is none.
	 * One walk finds them all, as looking ahead from each opener costs a nested body its length times its depth.
	 */
	static function controlBounds(body:Array<WasmInstruction>):ControlBounds {
		var elses = [for (_ in 0...body.length) -1],
			ends = [for (_ in 0...body.length) -1],
			openers:Array<Int> = [];
		for (pos in 0...body.length)
			switch body[pos] {
				case Block(_) | Loop(_) | If(_) | Try(_) | TryTable(_, _):
					openers.push(pos);
				case Else if (openers.length > 0 && elses[openers[openers.length - 1]] < 0):
					elses[openers[openers.length - 1]] = pos;
				case End if (openers.length > 0):
					var opener = openers[openers.length - 1], elsePos = elses[opener];
					openers.pop();
					ends[opener] = pos;
					if (elsePos >= 0)
						ends[elsePos] = pos;
				default:
			}
		return {elses: elses, ends: ends};
	}

	/**
	 * Whether `Br(depth)` ending at `brPos` (so the next reachable token is at `brPos + 1`) falls straight through
	 * to the `End` of its target frame without executing any intervening instruction.
	 */
	static function isFallthroughBr(body:Array<WasmInstruction>, brPos:Int, depth:Int,
			frames:Array<ControlFrame>, bounds:ControlBounds):Bool {
		if (depth < 0 || depth >= frames.length)
			return false;
		for (k in 0...depth + 1) {
			var frame = frames[frames.length - 1 - k];
			if (frame.result != null || (frame.kind != KBlock && frame.kind != KIf))
				return false;
		}
		var pos = brPos + 1;
		for (k in 0...depth + 1) {
			if (pos >= body.length)
				return false;
			var frame = frames[frames.length - 1 - k];
			if (frame.kind == KIf && body[pos] == Else) {
				var endPos = bounds.ends[pos];
				if (endPos < 0)
					return false;
				pos = endPos + 1;
			} else if (body[pos] == End)
				pos++;
			else
				return false;
		}
		return true;
	}

	/** Whether any branch in `body[start...end]` targets `targetDepth` relative to `start`. */
	static function hasBranchTo(body:Array<WasmInstruction>, start:Int, end:Int, targetDepth:Int):Bool {
		var depth = 0;
		for (pos in start...end)
			switch body[pos] {
				case Block(_) | Loop(_) | If(_) | Try(_):
					depth++;
				case TryTable(_, catches):
					for (clause in catches)
						switch clause {
							case Tag(_, label) | CatchAll(label) if (label == depth + targetDepth):
								return true;
							default:
						}
					depth++;
				case End:
					depth--;
				case Br(d) | BrIf(d) if (d == depth + targetDepth):
					return true;
				case BrTable(targets, defaultDepth):
					if (defaultDepth == depth + targetDepth)
						return true;
					for (d in targets)
						if (d == depth + targetDepth)
							return true;
				default:
			}
		return false;
	}

	/** Copies `body[start...end]` into `output`, shifting every branch targeting strictly outside by `delta`. */
	static function emitShifted(output:Array<WasmInstruction>, body:Array<WasmInstruction>, start:Int, end:Int,
			delta:Int):Void {
		var depth = 0;
		for (pos in start...end) {
			var instruction = body[pos];
			switch instruction {
				case Block(_) | Loop(_) | If(_) | Try(_):
					output.push(instruction);
					depth++;
				case TryTable(result, catches):
					var shifted = [for (clause in catches) switch clause {
						case Tag(tag, label): Tag(tag, label > depth ? label + delta : label);
						case CatchAll(label): CatchAll(label > depth ? label + delta : label);
					}];
					output.push(TryTable(result, shifted));
					depth++;
				case End:
					output.push(instruction);
					depth--;
				case Br(d):
					output.push(d > depth ? Br(d + delta) : instruction);
				case BrIf(d):
					output.push(d > depth ? BrIf(d + delta) : instruction);
				case BrTable(targets, defaultDepth):
					output.push(BrTable([for (d in targets) d > depth ? d + delta : d],
						defaultDepth > depth ? defaultDepth + delta : defaultDepth));
				default:
					output.push(instruction);
			}
		}
	}

	static function isBoolProducer(instruction:WasmInstruction):Bool
		return switch instruction {
			case I32Eqz | I32Eq | I32LtS | I32LeS | I32LtU | I32LeU | I64Eqz | I64Eq | I64LtS | I64LeS | I64LtU
				| I64LeU | F32Eq | F32Lt | F32Le | F64Eq | F64Lt | F64Le | RefIsNull | RefEq | RefTest(_):
				true;
			default: false;
		};

	static inline function isI64Zero(value:haxe.Int64):Bool
		return value.high == 0 && value.low == 0;

	static inline function isI64One(value:haxe.Int64):Bool
		return value.high == 0 && value.low == 1;

	static inline function isI64AllOnes(value:haxe.Int64):Bool
		return value.high == -1 && value.low == -1;

	static function rewritePair(left:WasmInstruction, right:WasmInstruction):Null<PairRewrite> {
		return switch [left, right] {
			case [_, Drop] if (pureProducer(left)): RemovePair;
			case [LocalGet(a), LocalSet(b)] if (a == b): RemovePair;
			case [LocalGet(a), LocalTee(b)] if (a == b): ReplacePair(LocalGet(a));
			case [LocalSet(a), LocalGet(b)] if (a == b): ReplacePair(LocalTee(a));
			case [LocalTee(a), Drop]: ReplacePair(LocalSet(a));
			case [LocalTee(a), LocalSet(b)] if (a == b): ReplacePair(LocalSet(a));
			case [LocalTee(a), LocalTee(b)] if (a == b): ReplacePair(LocalTee(a));
			case [GlobalGet(a), GlobalSet(b)] if (a == b): RemovePair;
			case [I32Const(0), BrIf(_)]: RemovePair;
			case [I32Const(value), BrIf(depth)] if (value != 0): ReplacePair(Br(depth));
			case [I32Const(0), I32Eq | I32LeU]: ReplacePair(I32Eqz);
			case [I32Const(value), I32Eqz]: ReplacePair(I32Const(value == 0 ? 1 : 0));
			case [I32Const(0), I32Add | I32Sub | I32Or | I32Xor | I32Shl | I32ShrS | I32ShrU]: RemovePair;
			case [I32Const(1), I32Mul | I32DivS | I32DivU]: RemovePair;
			case [I32Const(-1), I32And]: RemovePair;
			case [I64Const(value), I64Eq | I64LeU] if (isI64Zero(value)): ReplacePair(I64Eqz);
			case [I64Const(value), I64Eqz]: ReplacePair(I32Const(isI64Zero(value) ? 1 : 0));
			case [I64Const(value), I64Add | I64Sub | I64Or | I64Xor | I64Shl | I64ShrS | I64ShrU] if (isI64Zero(value)):
				RemovePair;
			case [I64Const(value), I64Mul | I64DivS | I64DivU] if (isI64One(value)): RemovePair;
			case [I64Const(value), I64And] if (isI64AllOnes(value)): RemovePair;
			case [I32Const(value), I64ExtendI32S]: ReplacePair(I64Const(haxe.Int64.ofInt(value)));
			case [I32Const(value), I64ExtendI32U]: ReplacePair(I64Const(haxe.Int64.make(0, value)));
			case [I64Const(value), I32WrapI64]: ReplacePair(I32Const(value.low));
			case [I32Const(value), F64ConvertI32S]: ReplacePair(F64Const(value * 1.0));
			case [RefNull(_), RefIsNull]: ReplacePair(I32Const(1));
			case [RefNull(_), RefEq]: ReplacePair(RefIsNull);
			case [RefNull(heap), RefCast(target)] if (target.nullable && WasmTypeEquality.heapTypes(heap, target.heap)):
				ReplacePair(left);
			case [RefCast(a),
				RefCast(b)] if ((!a.nullable || b.nullable) && WasmTypeEquality.heapTypes(a.heap, b.heap)):
				ReplacePair(left);
			case [
				StructNew(t) | StructNewDefault(t) | ArrayNew(t) | ArrayNewDefault(t) | ArrayNewData(t, _),
				RefCast(target)
			]:
				switch target.heap {
					case Type(targetType) if (targetType == t): ReplacePair(left);
					default: null;
				}
			default: null;
		};
	}

	static function fold(left:WasmInstruction, right:WasmInstruction, operation:WasmInstruction):Null<WasmInstruction> {
		return switch operation {
			case I32Add | I32Sub | I32Mul | I32DivS | I32RemS | I32And | I32Xor | I32Or | I32Shl | I32ShrS | I32ShrU
				| I32Eq | I32LtS | I32LeS | I32LtU | I32LeU:
				foldI32(left, right, operation);
			case I64Add | I64Sub | I64Mul | I64And | I64Xor | I64Or | I64Shl | I64ShrS | I64ShrU | I64Eq | I64LtS
				| I64LeS | I64LtU | I64LeU:
				foldI64(left, right, operation);
			case F64Add | F64Sub | F64Mul | F64Div | F64Eq | F64Lt | F64Le:
				foldF64(left, right, operation);
			default: null;
		};
	}

	static function foldI32(left:WasmInstruction, right:WasmInstruction,
			operation:WasmInstruction):Null<WasmInstruction> {
		return switch left {
			case I32Const(a):
				switch right {
					case I32Const(b):
						switch operation {
							case I32Add: I32Const(a + b);
							case I32Sub: I32Const(a - b);
							case I32Mul: I32Const(a * b);
							case I32DivS if (b != 0 && !(a == (1 << 31) && b == -1)): I32Const(Std.int(a / b));
							case I32RemS if (b != 0 && !(a == (1 << 31) && b == -1)): I32Const(a % b);
							case I32And: I32Const(a & b);
							case I32Xor: I32Const(a ^ b);
							case I32Or: I32Const(a | b);
							case I32Shl: I32Const(a << (b & 31));
							case I32ShrS: I32Const(a >> (b & 31));
							case I32ShrU: I32Const(a >>> (b & 31));
							case I32Eq: I32Const(a == b ? 1 : 0);
							case I32LtS: I32Const(a < b ? 1 : 0);
							case I32LeS: I32Const(a <= b ? 1 : 0);
							case I32LtU: I32Const(((a < 0) != (b < 0) ? b < 0 : a < b) ? 1 : 0);
							case I32LeU: I32Const((a == b || ((a < 0) != (b < 0) ? b < 0 : a < b)) ? 1 : 0);
							default: null;
						};
					default: null;
				}
			default: null;
		};
	}

	static function foldI64(left:WasmInstruction, right:WasmInstruction,
			operation:WasmInstruction):Null<WasmInstruction> {
		return switch left {
			case I64Const(a):
				switch right {
					case I64Const(b):
						switch operation {
							case I64Add: I64Const(haxe.Int64.add(a, b));
							case I64Sub: I64Const(haxe.Int64.sub(a, b));
							case I64Mul: I64Const(haxe.Int64.mul(a, b));
							case I64And: I64Const(haxe.Int64.and(a, b));
							case I64Xor: I64Const(haxe.Int64.xor(a, b));
							case I64Or: I64Const(haxe.Int64.or(a, b));
							case I64Shl: I64Const(haxe.Int64.shl(a, b.low & 63));
							case I64ShrS: I64Const(haxe.Int64.shr(a, b.low & 63));
							case I64ShrU: I64Const(haxe.Int64.ushr(a, b.low & 63));
							case I64Eq: I32Const(a.high == b.high && a.low == b.low ? 1 : 0);
							case I64LtS: I32Const(haxe.Int64.compare(a, b) < 0 ? 1 : 0);
							case I64LeS: I32Const(haxe.Int64.compare(a, b) <= 0 ? 1 : 0);
							case I64LtU: I32Const(haxe.Int64.ucompare(a, b) < 0 ? 1 : 0);
							case I64LeU: I32Const(haxe.Int64.ucompare(a, b) <= 0 ? 1 : 0);
							default: null;
						};
					default: null;
				}
			default: null;
		};
	}

	static function foldF64(left:WasmInstruction, right:WasmInstruction,
			operation:WasmInstruction):Null<WasmInstruction> {
		return switch left {
			case F64Const(a):
				switch right {
					case F64Const(b):
						switch operation {
							case F64Add: F64Const(a + b);
							case F64Sub: F64Const(a - b);
							case F64Mul: F64Const(a * b);
							case F64Div if (b != 0): F64Const(a / b);
							case F64Eq: I32Const(a == b ? 1 : 0);
							case F64Lt: I32Const(a < b ? 1 : 0);
							case F64Le: I32Const(a <= b ? 1 : 0);
							default: null;
						};
					default: null;
				}
			default: null;
		};
	}
}

private enum PairRewrite {
	RemovePair;
	ReplacePair(instruction:WasmInstruction);
}

private enum FrameKind {
	KBlock;
	KLoop;
	KIf;
	KTry;
	KTryTable;
}

private typedef ControlBounds = {
	final elses:Array<Int>;
	final ends:Array<Int>;
}

private typedef ControlFrame = {
	final kind:FrameKind;
	final result:Null<WasmValueType>;
}
