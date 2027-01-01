package compiler.backend.c;

import compiler.backend.c.CEmitState.CCollectOp;
import compiler.backend.c.CEmitState.CEmitTables;
import compiler.backend.c.CEmitState.CFunctionRecord;
import compiler.backend.c.CEmitState.CFunctionSource;
import compiler.backend.c.CEmitState.CGroupRecord;
import compiler.backend.c.CEmitState.CImageRecord;
import compiler.backend.c.CEmitState.CSettledNames;
import compiler.backend.c.CInlineSites.CInlineSite;
import compiler.backend.c.CModule.HlcEmitInputs;
import compiler.backend.c.CModule.HlcModuleGroup;
import compiler.backend.c.CModule.HlcModuleGroupResult;
import compiler.backend.c.CTypes.HlcUsage;
import compiler.core.InternalError;

/**
 * What a session's build of a `CModule` keeps of the last one's (`CEmitState`): the C names, each function's source and
 * fingerprint, each module's files and `image.c`. Each answer is the last build's when all it was made from is the same, and
 * null or false otherwise; `--check-reuse` has the module make it again and compare.
 */
@:allow(compiler.backend.c.CModule)
class CModuleReuse {
	/** The last build's names when the types, globals and natives they are derived from are the same; null otherwise. */
	static function keptNames(module:CModule, previous:Null<CEmitState>, typesSame:Bool,
			globalSymbols:Null<Array<Null<String>>>):Null<CSettledNames> {
		var code = module.code;
		return previous != null && globalSymbols != null && typesSame && CEmitTables.sameNatives(previous.code, code)
			&& CEmitTables.sameBools(previous.slots.native, module.native)
			&& CEmitTables.sameInts(previous.code.globals, code.globals)
			&& CEmitTables.sameOptionalTexts(previous.globalSymbols, globalSymbols)
			? previous.settled : null;
	}

	static function sameNames(left:CSettledNames, right:CSettledNames):Bool
		return CEmitTables.sameTexts(left.structs, right.structs) && CEmitTables.sameTexts(left.types, right.types)
			&& CEmitTables.sameTexts(left.globals, right.globals)
			&& CEmitTables.sameTexts(left.allocations, right.allocations)
			&& CEmitTables.sameOptionalTexts(left.natives, right.natives)
			&& CEmitTables.sameOptionalTexts(left.pointers, right.pointers)
			&& CEmitTables.sameInts(left.globalOffsets, right.globalOffsets);

	static function sameOps(left:Array<CCollectOp>, right:Array<CCollectOp>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (!sameOp(left[index], right[index]))
				return false;
		return true;
	}

	static function sameOp(left:CCollectOp, right:CCollectOp):Bool
		return switch left {
			case CollectType(id): switch right {
					case CollectType(other): id == other;
					default: false;
				};
			case CollectHeader(kind): switch right {
					case CollectHeader(other): kind == other;
					default: false;
				};
			case CollectText(value): switch right {
					case CollectText(other): value == other;
					default: false;
				};
			case CollectEnumConstant(name, constructor): switch right {
					case CollectEnumConstant(otherName, otherConstructor): name == otherName
						&& constructor == otherConstructor;
					default: false;
				};
			case CollectAllocation(id): switch right {
					case CollectAllocation(other): id == other;
					default: false;
				};
		};

	/**
	 * Where the last build's globals are now, when each it had and still has keeps its type and C name, so what was made of
	 * them stands; `moved` is null when none moved. Null when one changed.
	 */
	static function movedGlobals(module:CModule, previous:CEmitState,
			globalSymbols:Array<Null<String>>):Null<{moved:Null<Map<Int, Int>>}> {
		var before = previous.globalSymbols,
			names = previous.settled.globals,
			typesBefore = previous.code.globals,
			code = module.code,
			globalNames = module.globalNames;
		if (CEmitTables.sameOptionalTexts(before, globalSymbols) && CEmitTables.sameInts(typesBefore, code.globals)
			&& CEmitTables.sameTexts(names, globalNames))
			return {moved: null};
		var positions:Map<String, Int> = [];
		for (index in 0...globalSymbols.length) {
			var symbol = globalSymbols[index];
			if (symbol != null)
				positions.set(symbol, index);
		}
		var moved:Map<Int, Int> = [];
		for (index in 0...before.length) {
			var symbol = before[index], at:Null<Int> = null;
			if (symbol != null)
				at = positions.get(symbol);
			else if (index < globalSymbols.length && globalSymbols[index] == null)
				at = index;
			else
				return null;
			if (at == null)
				continue;
			if (code.globals[at] != typesBefore[index] || globalNames[at] != names[index])
				return null;
			moved.set(index, at);
		}
		return {moved: moved};
	}

	static function sameMap(left:Map<String, String>, right:Map<String, String>):Bool {
		var count = 0;
		for (key => value in left) {
			count++;
			if (right.get(key) != value)
				return false;
		}
		for (_ in right.keys())
			count--;
		return count == 0;
	}

	/**
	 * `last`'s source of the same body when its anchors are still of the same files, with their lines as they are now; null
	 * when an anchor is of another file.
	 */
	static function keptSource(sources:compiler.core.SourceAnchor.SourceAnchors,
			last:CFunctionRecord):Null<CFunctionSource> {
		var before = last.source, samePaths = true, sameLines = true;
		for (index in 0...before.anchors.length) {
			var anchor = before.anchors[index];
			if (sources.path(anchor) != before.paths[index]) {
				samePaths = false;
				break;
			}
			if (sources.line(anchor) != before.lines[index])
				sameLines = false;
		}
		if (samePaths) {
			if (sameLines)
				return before;
			return {
				anchors: before.anchors,
				paths: before.paths,
				lines: [for (anchor in before.anchors) sources.line(anchor)],
				file: before.file
			};
		}
		return null;
	}

	/**
	 * The last build's `image.c` when every table and name it is written from is the same (`tablesSame` answers for the types
	 * and slots, the sorted lists for what the files name); null otherwise, or when the files are written to a `directory`.
	 */
	static function keptImage(module:CModule, previous:Null<CEmitState>, tablesSame:Bool, settled:CSettledNames,
			directory:Null<HlcDirectory>, usedTypes:Array<Int>, usedGlobals:Array<Int>, usedNatives:Array<Int>,
			allocations:Array<Int>, paths:Array<String>, inlineTable:Null<std.bytes.Bytes>):Null<CImageRecord> {
		var code = module.code, last = previous == null ? null : previous.image;
		return previous != null && last != null && directory == null && tablesSame
			&& CEmitTables.sameNatives(previous.code, code)
			&& CEmitTables.sameImageTables(previous.code, code)
			&& CEmitTables.sameInts(previous.functionSlots, CEmitTables.functionSlots(code))
			&& (previous.settled == settled || sameNames(previous.settled, settled))
			&& CEmitTables.sameInts(last.usedTypes, usedTypes) && CEmitTables.sameInts(last.usedGlobals, usedGlobals)
			&& CEmitTables.sameInts(last.usedNatives, usedNatives)
			&& CEmitTables.sameInts(last.allocationTypes, allocations)
			&& CEmitTables.sameTexts(last.sourcePaths, paths)
			&& sameTable(last.inlineTable, inlineTable)
			? last : null;
	}

	static function sameTable(left:Null<std.bytes.Bytes>, right:Null<std.bytes.Bytes>):Bool {
		if (left == null || right == null)
			return left == right;
		return left.length == right.length && left.compare(right) == 0;
	}

	/** Whether two builds' per-slot inline sites match (pointer-equal on kept groups, structural on rebuilt ones). */
	static function sameInlineSites(left:Map<Int, Array<CInlineSite>>, right:Map<Int, Array<CInlineSite>>):Bool {
		var count = 0;
		for (slot => sites in right) {
			count++;
			var prev = left.get(slot);
			if (prev == null || (prev != sites && !CUnitCache.sameSites(prev, sites)))
				return false;
		}
		for (_ in left.keys())
			count--;
		return count == 0;
	}

	/**
	 * The fingerprint of the function at `index`: the last build's when its body, the places its `#line`s count from and all
	 * else the fingerprint reads are the same.
	 */
	static function fingerprintOf(module:CModule, inputs:HlcEmitInputs, cache:CUnitCache, index:Int,
			encoded:CEmitMemo.CBodyDigest,
			digest:compiler.core.WideDigest):compiler.query.StoredBackendUnits.BackendUnitFingerprint {
		var fn = inputs.functions[index],
			body = inputs.bodies[index],
			records = inputs.records,
			memo = inputs.memo,
			state = memo == null ? null : memo.state;
		if (records == null)
			return cache.fingerprint(fn, body, encoded, inputs.slots[index], digest);
		var record = records[index],
			key = module.view.typedInterfaceKeyById(fn.symbol.symbolId()) ?? "",
			last = state == null || !inputs.fingerprintsKept ? null : state.functions.get(fn.name);
		var kept = last != null && last.body == body && body.frozen && last.source == record.source
			&& last.interfaceKey == key ? last.fingerprint : null;
		var fingerprint = kept != null && !inputs.checkReuse
			? kept : cache.fingerprint(fn, body, encoded, inputs.slots[index], digest);
		if (kept != null && !CUnitCache.sameFingerprint(kept, fingerprint))
			throw new InternalError('--check-reuse: kept HLC fingerprint of ${fn.name} differs from a fresh one');
		record.interfaceKey = key;
		record.fingerprint = fingerprint;
		return fingerprint;
	}

	/**
	 * The last build's record of `group` with its files' usage by where the globals are now, when every function replays the
	 * unit it replayed or made then; null otherwise.
	 */
	static function lastGroup(group:HlcModuleGroup, inputs:HlcEmitInputs,
			fingerprints:Array<compiler.query.StoredBackendUnits.BackendUnitFingerprint>):Null<CGroupRecord> {
		var memo = inputs.memo, state = memo == null ? null : memo.state;
		if (!inputs.filesKept || state == null || inputs.records == null)
			return null;
		var last = state.groups.get(group.module);
		if (last == null || last.names.length != group.indices.length || fingerprints.length != group.indices.length)
			return null;
		for (position in 0...group.indices.length) {
			var name = inputs.functions[group.indices[position]].name, stored = inputs.cachedUnits.get(name);
			if (name != last.names[position] || stored == null || stored != last.units[position]
				|| !CUnitCache.sameFingerprint(stored.fingerprint, fingerprints[position]))
				return null;
		}
		var moves = inputs.globalMoves;
		if (moves == null)
			return last;
		var files:Array<{file:HlcFile, usage:HlcUsage}> = [];
		for (entry in last.files) {
			var usage = new HlcUsage();
			CUnitCache.mergeUsage(entry.usage, usage);
			usage.globals.clear();
			for (global in entry.usage.globals.keys()) {
				var at = moves.get(global);
				if (at == null)
					return null;
				usage.globals.set(at, true);
			}
			files.push({file: entry.file, usage: usage});
		}
		return {
			names: last.names,
			units: last.units,
			files: files,
			sourcePaths: last.sourcePaths,
			inlineSites: last.inlineSites,
			readsValueArrays: last.readsValueArrays
		};
	}

	/** The result of a module whose files are the last build's (`lastGroup`). */
	static function keptGroup(group:HlcModuleGroup, last:CGroupRecord,
			digests:Array<CEmitMemo.CBodyDigest>):HlcModuleGroupResult
		return {
			files: last.files,
			sourcePaths: last.sourcePaths,
			inlineSites: last.inlineSites,
			readsValueArrays: last.readsValueArrays,
			units: [for (position in 0...last.names.length) {
				name: last.names[position], unit: last.units[position]
			}],
			bodies: [for (position in 0...last.names.length) {
				name: last.names[position], digest: digests[position]
			}],
			reusedCount: group.indices.length,
			loweredCount: 0,
			record: last
		};

	static function sameFiles(left:Array<{file:HlcFile, usage:HlcUsage}>,
			right:Array<{file:HlcFile, usage:HlcUsage}>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (!left[index].file.same(right[index].file)
				|| !CUnitCache.sameUsage(left[index].usage, right[index].usage))
				return false;
		return true;
	}
}
