package compiler.backend.hl.lower;

import compiler.backend.hl.HlCode.HlDebugSection;
import compiler.backend.hl.HlWriter;
import compiler.backend.hl.incremental.HlSymbolTable;
import compiler.backend.hl.lower.HlLower;
import compiler.core.AllocationMeter;
import compiler.core.ErrorStream;
import compiler.core.InternalError;
import compiler.core.PeakProbe;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.IrSymbol;
import std.compression.Lz4Block;
import std.time.Clock;

/** Lowers a whole program's metadata, functions and debug sections, in that order. */
@:allow(compiler.backend.hl.lower)
class HlProgramLower {
	static function lowerProgramWithNatives(lower:HlLower, program:IrProgram, runtimeNatives:Array<IrNative>):Void {
		for (native in runtimeNatives) {
			if (HlNativeLower.isReceiverQuery(native))
				lower.receiverQueries.set(IrSymbol.of(native.name).id, true);
			if (native.library == "haxeon_runtime"
				&& ((native.symbol == "__bytes_held" && native.arguments.length == 2)
				|| (native.symbol == "__array_get_any" && native.arguments.length == 2)
				|| (!lower.trustCache && native.symbol == "__reflect_field" && native.arguments.length == 2)))
				lower.inlineRuntimeNatives.set(IrSymbol.of(native.name).id, native.symbol);
		}
		for (object in program.objects)
			for (field in object.fields) {
				var declared = compiler.ir.passes.values.IrInlineValueLayout.fieldOfSlot(field.name);
				if (declared != "")
					lower.slotFieldNames.set(declared, true);
			}
		var startedAt = Clock.unixTime() * 1000.0;
		var allocationAtStart = AllocationMeter.sample();
		var layoutExtended = false;
		if (!lower.functionIndices.iterator().hasNext()) {
			var nextFunction = 0;
			for (native in runtimeNatives)
				HlCallLower.addFunctionName(lower, native.name, nextFunction++);
			for (native in lower.cCallNatives)
				HlCallLower.addFunctionName(lower, native.name, nextFunction++);
			for (fn in program.functions)
				HlCallLower.addFunctionName(lower, fn.name, nextFunction++);
			layoutExtended = true;
		} else {
			var nextFunction = -1;
			function ensureNext():Int {
				if (nextFunction < 0) {
					nextFunction = 0;
					for (index in lower.functionIndices)
						if (index >= nextFunction)
							nextFunction = index + 1;
				}
				return nextFunction++;
			}
			for (native in runtimeNatives)
				if (!lower.functionIndices.exists(native.name)) {
					HlCallLower.addFunctionName(lower, native.name, ensureNext());
					layoutExtended = true;
				}
			for (native in lower.cCallNatives)
				if (!lower.functionIndices.exists(native.name)) {
					HlCallLower.addFunctionName(lower, native.name, ensureNext());
					layoutExtended = true;
				}
		}
		var runtimeEnums = lower.developmentMetadata
			? program.enums : compiler.ir.passes.enums.IrEnumRuntimeTypes.declarations(program,
			lower.queries == null ? null : lower.queries.enumUses,
			lower.queries == null ? null : lower.queries.database,
			lower.checkingLinks || lower.checkingTrust);
		// A build extends the last one's tables when its settings, declarations and function layout are theirs (`HlLoweredTables`):
		// declarations that read the same are not lowered again, but taken with the tables they filled. A live build's tables are
		// the published ones, which hold its declarations as the last build lowered them while nothing was renamed or redefined
		// since (`HlPublishedFunctions.serial`).
		var live = lower.trustCache ? lower.published : null,
			previousTables = lower.relocatable ? lower.previousTables : null,
			slots = lower.relocatable && !layoutExtended ? lower.slots : null,
			reusedSlotLayout = slots != null && previousTables != null && previousTables.slots == slots,
			memos = lower.relocatable ? lower.queries : null;
		var mInputs = lower.manifestInputs;
		if (lower.relocatable && memos != null && mInputs != null) {
			var digests:compiler.backend.hl.persistence.HlSectionManifest.HlManifestDigests = {
				declarationsDigest: compiler.backend.hl.persistence.HlSectionManifest.computeDeclarationsDigest(program,
					runtimeEnums, runtimeNatives, lower.cCallNatives, lower.typedInterfaces.entries, lower.settings,
					mInputs.lifetimeGroupOf, lower.view.nonNullFieldsTable()),
				homesDigest: compiler.backend.hl.persistence.HlSectionManifest.computeHomesDigest(mInputs.declarations,
					mInputs.modules),
				functionLayoutDigest: compiler.backend.hl.persistence.HlSectionManifest
					.computeFunctionLayoutDigest(program),
				sources: program.functions.copy()
			};
			lower.manifestDigests = digests;
			var stored = mInputs.manifest, prevSections = mInputs.previousSections;
			if (previousTables == null && stored != null && prevSections != null
				&& stored.spans == lower.developmentMetadata
				&& stored.sources.length == program.functions.length
				&& compiler.backend.hl.persistence.HlSectionManifest.sameFingerprint(stored.declarationsDigest,
				digests.declarationsDigest)
				&& compiler.backend.hl.persistence.HlSectionManifest.sameFingerprint(stored.homesDigest,
				digests.homesDigest)
				&& compiler.backend.hl.persistence.HlSectionManifest.sameFingerprint(stored.functionLayoutDigest,
				digests.functionLayoutDigest)) {
				var expectedFormat = (stored.hasDebug ? "debug" : "plain") + (lower.developmentMetadata
					? "+spans" : "") + ":"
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
					lower.manifestPlan = {
						manifest: stored,
						dirtySections: dirtySections,
						dirtyCount: dirtyCount,
						dirtyPositions: dirtyPositions,
						digests: digests
					};
				}
			}
		}
		var activePlan = lower.manifestPlan;
		if (activePlan != null && activePlan.dirtyCount == 0) {
			// Stored sections already hold the signatures. Linking still needs each library and
			// exported symbol, including aliases whose IR name differs from the native symbol.
			HlNativeLower.lowerNatives(lower, runtimeNatives, false);
			var metadataDoneAt = Clock.unixTime() * 1000.0;
			var allocationAfterMetadata = AllocationMeter.sample();
			var fnCount = program.functions.length;
			var relocated:Array<compiler.backend.hl.incremental.HlLoweredFunction> =
				[for (_ in 0...fnCount) HlLower.SKIPPED_LOWERED],
				relocatedTypes:Array<Int> = [for (_ in 0...fnCount) -1],
				relocatedMoves:Array<Bool> = [for (_ in 0...fnCount) false];
			lower.code.functions = [for (_ in 0...fnCount) HlLower.SKIPPED_FUNCTION];
			lower.reusedFunctions = fnCount;
			lower.movedFunctions = 0;
			var functionsDoneAt = Clock.unixTime() * 1000.0;
			var allocationAfterFunctions = AllocationMeter.sample();
			lower.code.entryPoint = HlCallLower.requireFunction(lower, program.entryPoint);
			lower.code.ints = lower.symbols.ints;
			lower.code.floats = lower.symbols.floats;
			lower.code.strings = lower.symbols.stringTable();
			lower.code.types = lower.symbols.types;
			lower.code.globals = lower.symbols.globalTable();
			lower.code.functionNames = [for (fn in program.functions) fn.name];
			lower.code.globalNames = lower.symbols.globalNames();
			lower.code.relocations = new compiler.backend.hl.incremental.HlRelocations(lower.code.functions, relocated,
				[for (fn in program.functions) HlCallLower.requireFunction(lower, fn.name)], relocatedTypes,
				relocatedMoves, null, 0, 0, 0,
				[]);
			var finalizedAt = Clock.unixTime() * 1000.0;
			var allocationAfterFinalize = AllocationMeter.sample();
			lower.allocationPhases = [
				AllocationMeter.delta("backend-metadata", allocationAtStart, allocationAfterMetadata),
				AllocationMeter.delta("backend-functions", allocationAfterMetadata, allocationAfterFunctions),
				AllocationMeter.delta("backend-debug", allocationAfterFunctions, allocationAfterFunctions),
				AllocationMeter.delta("backend-debug-span-groups", allocationAfterFunctions, allocationAfterFunctions),
				AllocationMeter.delta("backend-debug-encode", allocationAfterFunctions, allocationAfterFunctions),
				AllocationMeter.delta("backend-finalize", allocationAfterFunctions, allocationAfterFinalize)
			];
			lower.metadataMs = metadataDoneAt - startedAt;
			lower.functionsMs = functionsDoneAt - metadataDoneAt;
			lower.debugMs = 0.0;
			lower.finalizationMs = finalizedAt - functionsDoneAt;
			return;
		}
		var changes = previousTables == null || slots == null ? null : previousTables.changes(program, runtimeEnums,
			runtimeNatives, lower.cCallNatives, lower.typedInterfaces.entries, slots, lower.settings),
			extended = changes == null ? null : previousTables,
			extendedDeclarations = extended == null ? null : extended.declarations,
			liveDeclarations = live == null || live.serial == 0 ? null : live.declarations,
			declarations:Null<compiler.backend.hl.incremental.HlRelocations.HlLoweredDeclarations> = null,
			redefined:Array<Int> = [];
		if (liveDeclarations != null
			&& !liveDeclarations.holds(program, runtimeEnums, runtimeNatives, lower.cCallNatives,
			lower.typedInterfaces.entries))
			liveDeclarations = null;
		if (liveDeclarations != null && !lower.checkingTrust) {
			HlDeclarationLower.takeDeclarations(lower, liveDeclarations);
			lower.code.natives = liveDeclarations.natives.copy();
			declarations = liveDeclarations;
		} else if (extended != null && extendedDeclarations != null && changes != null) {
			lower.symbols.shareFrom(extended.tables);
			lower.symbols.classIds = program.classIds.ids;
			HlDeclarationLower.takeDeclarations(lower, extendedDeclarations);
			if (changes.none && !lower.checkingLinks) {
				lower.code.natives = extendedDeclarations.natives.copy();
				declarations = extendedDeclarations;
			} else {
				redefined = HlDeclarationLower.extendDeclarations(lower, program, changes, extended.tables,
					runtimeNatives);
				if (changes.natives)
					HlNativeLower.lowerNatives(lower, runtimeNatives, true);
				else
					lower.code.natives = extendedDeclarations.natives.copy();
			}
		} else {
			var before = lower.symbols.lengths();
			HlDeclarationLower.lowerDeclarations(lower, program, runtimeEnums, runtimeNatives);
			if (liveDeclarations != null
				&& !compiler.backend.hl.incremental.HlSymbolTable.sameLengths(before, lower.symbols.lengths()))
				throw new InternalError('--check-reuse: the declarations read the same as the published ones, but lowering them again added to the tables');
		}
		// Only a session extends these tables in a later build.
		if (declarations == null && lower.queries != null && !lower.layoutOnly)
			declarations = new compiler.backend.hl.incremental.HlRelocations.HlLoweredDeclarations(program,
				runtimeEnums,
				runtimeNatives, lower.cCallNatives, lower.typedInterfaces.entries, lower.objectTypeIndices,
				lower.enumTypeIndices,
				lower.interfaceBases, lower.view.defined(), lower.nativeVisible, lower.code.natives);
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
							lower.symbols.internGlobal(name, type);
					}
				}
		}
		var globalsBeforeLowering = lower.symbols.globalCount;
		var metadataDoneAt = Clock.unixTime() * 1000.0;
		PeakProbe.mark("lower-metadata-done");
		var allocationAfterMetadata = AllocationMeter.sample();
		if (lower.layoutOnly) {
			var fns = program.functions;
			lower.code.functions = [];
			lower.code.functions.reserve(fns.length);
			for (fn in fns) {
				var argTypes = fn.arguments.length == 0
					? HlLower.EMPTY_IR_TYPES : [for (a in fn.arguments) a.type];
				var fnType = lower.symbols.internType(IrType.Function(argTypes, fn.result));
				var fnIndex = HlCallLower.requireFunction(lower, fn.name);
				lower.code.functions.push(compiler.backend.hl.HlFunction.ofBody(fnType, fnIndex, [],
					compiler.backend.hl.HlBody.EMPTY, null, []));
			}
			lower.code.entryPoint = HlCallLower.requireFunction(lower, program.entryPoint);
			lower.code.ints = lower.symbols.ints;
			lower.code.floats = lower.symbols.floats;
			lower.code.strings = lower.symbols.stringTable();
			lower.code.types = lower.symbols.types;
			lower.code.globals = lower.symbols.globalTable();
			lower.code.functionNames = [for (fn in fns) fn.name];
			lower.code.globalNames = lower.symbols.globalNames();
			var finalizedAt = Clock.unixTime() * 1000.0;
			var allocationAfterFinalize = AllocationMeter.sample();
			lower.allocationPhases = [
				AllocationMeter.delta("backend-metadata", allocationAtStart, allocationAfterMetadata),
				AllocationMeter.delta("backend-functions", allocationAfterMetadata, allocationAfterMetadata),
				AllocationMeter.delta("backend-debug", allocationAfterMetadata, allocationAfterMetadata),
				AllocationMeter.delta("backend-debug-span-groups", allocationAfterMetadata, allocationAfterMetadata),
				AllocationMeter.delta("backend-debug-encode", allocationAfterMetadata, allocationAfterMetadata),
				AllocationMeter.delta("backend-finalize", allocationAfterMetadata, allocationAfterFinalize)
			];
			lower.metadataMs = metadataDoneAt - startedAt;
			lower.functionsMs = 0.0;
			lower.debugMs = 0.0;
			lower.finalizationMs = finalizedAt - metadataDoneAt;
			return;
		}
		var chain = extended != null ? extended.chain : previousTables == null ? 0 : previousTables.chain + 1;
		var current = new compiler.backend.hl.incremental.HlRequestAnswers(lower.requestKeys, lower.symbols,
			lower.functionIndices,
			extended == null ? null : extended.answers);
		lower.answers = current;
		// Which requests this build answers otherwise than the one it extends: a function that asked one is relocated again.
		var refreshed:Null<Array<Bool>> = null;
		if (extended != null && changes != null && slots != null && !(changes.none && extended.slots == slots))
			refreshed = current.refresh([for (object in changes.objects) object.name].concat(changes.retired),
				[for (field in changes.staticFields) field.name].concat(changes.retiredFields),
				slots.difference(extended.slots));
		lower.refreshed = refreshed;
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
			anyLoweredMarked = memos.startLowering(lower.view);
		}
		// The number of the tables this build makes, and of those it extends, whose functions it relocates as they were relocated
		// there (`HlFunctionQueries.relocated`). A live build's tables extend the published ones (`HlPublishedFunctions.serial`).
		var numbering = memos != null ? memos : live != null ? lower.queries : null,
			serial = numbering == null ? 0 : numbering.numberTables(),
			extendedSerial = live != null ? live.serial : extended == null ? 0 : extended.serial,
			sameEpoch = extended != null && changes != null && changes.none && refreshed == null
				&& slots != null && slots.continues(extended.slots) && !lower.checkingLinks,
			relocationEpoch = sameEpoch && extended != null ? extended.relocationEpoch : serial,
			extendedEpoch = live != null ? live.serial : extended == null ? 0 : extended.relocationEpoch;
		// What changed since the build that made the tables this one extends (`HlRelocations.changed`).
		var changed:Null<Array<Int>> = extendedSerial == 0 || (memos == null && live == null) ? null : [];
		// O(changed) fast path driven by `ProgramChange`: when tables, slots, and lowering facts are unchanged and only a few
		// functions changed (including small structural insertions/removals), reuse the previous build's lowered arrays and
		// process only the dirty positions.
		var usedFastLower = false;
		if (sameEpoch && extended != null && !lower.trustCache && activePlan == null && memos != null
			&& !anyLoweredMarked && !memos.hasAlwaysVisited() && lower.relocatable) {
			var pChange = lower.programChange,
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
							var midByKey = new Map<Int, Int>();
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
					lower.code.functions = extended.codeFunctions.copy();
					relocated = extended.lowered.copy();
					relocatedTypes = extended.relocatedTypes.copy();
					relocatedMoves = extended.relocatedMoves.copy();
					lower.reusedFunctions = curLen - dirtyPositions.length;
					lower.movedFunctions = extended.movedCount;
				} else {
					var extCode = extended.codeFunctions,
						extLowered = extended.lowered,
						extTypes = extended.relocatedTypes,
						extMoves = extended.relocatedMoves;
					lower.code.functions = [];
					relocated = [];
					relocatedTypes = [];
					relocatedMoves = [];
					lower.code.functions.reserve(curLen);
					relocated.reserve(curLen);
					relocatedTypes.resize(curLen);
					relocatedMoves.resize(curLen);
					lower.reusedFunctions = 0;
					lower.movedFunctions = 0;
					for (pos in 0...curLen) {
						var old = prevPosMap[pos];
						if (old >= 0) {
							lower.code.functions.push(extCode[old]);
							relocated.push(extLowered[old]);
							relocatedTypes[pos] = extTypes[old];
							var moved = extMoves[old];
							relocatedMoves[pos] = moved;
							lower.reusedFunctions++;
							if (moved)
								lower.movedFunctions++;
						} else {
							lower.code.functions.push(HlLower.SKIPPED_FUNCTION);
							relocated.push(HlLower.SKIPPED_LOWERED);
							relocatedTypes[pos] = -1;
							relocatedMoves[pos] = false;
						}
					}
					for (pos in dirtyPositions)
						if (prevPosMap[pos] >= 0)
							lower.reusedFunctions--;
				}
				for (position in dirtyPositions) {
					if (relocatedMoves[position])
						lower.movedFunctions--;
					var fn = fns[position],
						slot = memos.lowered.slotFor(fn.symbol.functionKey()),
						entry = memos.loweredFor(slot, fn);
					if (entry != null) {
						var relocation = compiler.backend.hl.incremental.HlLink.relocate(entry, current, lower.remap),
							type = relocation == compiler.backend.hl.incremental.HlLink.MOVES
								? lower.remap.get(compiler.backend.hl.incremental.HlRequestKeys.TYPES,
								entry.fn.type) : entry.fn.type;
						if (relocation != compiler.backend.hl.incremental.HlLink.STALE) {
							var moves = relocation == compiler.backend.hl.incremental.HlLink.MOVES;
							if (changed != null)
								changed.push(position);
							memos.relocated(slot, relocationEpoch, type, moves);
							lower.code.functions[position] = entry.fn;
							relocated[position] = entry;
							relocatedTypes[position] = type;
							relocatedMoves[position] = moves;
							lower.reusedFunctions++;
							if (moves)
								lower.movedFunctions++;
							continue;
						}
					}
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
						var made = compiler.backend.hl.incremental.HlLoweredFunction.recorded(fn.name, fn, lowered,
							keys, lower.recordedAnswers);
						lower.view.endFunction();
						lower.recordedKeys = null;
						memos.keepLowered(slot, made);
						if (changed != null)
							changed.push(position);
						memos.relocated(slot, relocationEpoch, lowered.type, false);
						lower.code.functions[position] = lowered;
						relocated[position] = made;
						relocatedTypes[position] = lowered.type;
						relocatedMoves[position] = false;
					} catch (error:InternalError) {
						throw new InternalError('HashLink lowering failed for ${fn.name}${lower.failingRow()}: ${error.message}',
							error.span, error);
					} catch (missing:HlMissingEntity) {
						throw new InternalError('HashLink lowering failed for ${fn.name}${lower.failingRow()}: ${missing.message}');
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
		var parallelMin = lower.relocatable
			? HlLower.PARALLEL_RELOCATABLE_MIN_FUNCTIONS : HlLower.PARALLEL_MIN_FUNCTIONS;
		var canParallel = !usedFastLower && !lower.trustCache && program.functions.length >= parallelMin
			&& (activePlan == null || activePlan.dirtyPositions.length >= parallelMin);
		var computedFnIndices:Null<Array<Int>> = null;
		// A build that extends another's tables lowers few functions, which look up the names they call.
		if (!usedFastLower && extended == null
			&& (activePlan == null || activePlan.dirtyPositions.length >= HlLower.PARALLEL_MIN_FUNCTIONS)) {
			var bySymbol:Map<Int, Int> = [];
			var list:Array<Int> = [];
			for (fn in program.functions) {
				var idx = HlCallLower.requireFunction(lower, fn.name);
				list.push(idx);
				bySymbol.set(fn.symbol.id, idx);
			}
			computedFnIndices = list;
			for (native in runtimeNatives) {
				var idx = lower.functionIndices.get(native.name);
				if (idx != null)
					bySymbol.set(IrSymbol.of(native.name).id, idx);
			}
			for (native in lower.cCallNatives) {
				var idx = lower.functionIndices.get(native.name);
				if (idx != null)
					bySymbol.set(IrSymbol.of(native.name).id, idx);
			}
			lower.functionIndicesBySymbolId = bySymbol;
		}
		var parallelThreads = canParallel ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
		if (usedFastLower) {} else if (parallelThreads > 1 && !lower.relocatable)
			HlFunctionBatchLower.lowerFunctionsParallel(lower, program, parallelThreads);
		else if (parallelThreads > 1 && lower.relocatable)
			HlFunctionBatchLower.lowerFunctionsRelocatableParallel(lower, program, parallelThreads, memos, activePlan,
				current, relocationEpoch,
				extendedEpoch, changed, relocated, relocatedTypes, relocatedMoves);
		else
			for (position in 0...program.functions.length) {
				if (activePlan != null && !activePlan.dirtySections[activePlan.manifest.functionHomes[position]]) {
					lower.code.functions.push(HlLower.SKIPPED_FUNCTION);
					relocated.push(HlLower.SKIPPED_LOWERED);
					relocatedTypes.push(-1);
					relocatedMoves.push(false);
					lower.reusedFunctions++;
					continue;
				}
				var fn = program.functions[position];
				var kept = (lower.trustCache && !lower.regenerated.exists(fn.symbol.symbolId())
					&& lower.published != null) ? lower.published.entries.get(fn.name) : null;
				if (kept != null) {
					// A frozen function is the code of an earlier signature, or of a lambda the program dropped, kept for closures that still call it; its stale IR lowered against this build is not what it holds.
					if (lower.checkingTrust && (lower.frozen == null || !lower.frozen(fn.name)))
						lower.verifyKept(fn, kept.fn);
					lower.code.functions.push(kept.fn);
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
							same = HlFunctionBatchLower.keepsRelocation(lower, memos, slot, entry, extendedEpoch),
							sameRelocation = same ? (memos.relocatedMoves(slot)
								? compiler.backend.hl.incremental.HlLink.MOVES
								: compiler.backend.hl.incremental.HlLink.STAYS) : 0;
						if (same && !lower.checkingLinks) {
							relocation = sameRelocation;
							type = memos.relocatedType(slot);
						} else {
							relocation = compiler.backend.hl.incremental.HlLink.relocate(entry, current, lower.remap);
							type = relocation == compiler.backend.hl.incremental.HlLink.MOVES
								? lower.remap.get(compiler.backend.hl.incremental.HlRequestKeys.TYPES,
								entry.fn.type) : entry.fn.type;
							if (same && (relocation != sameRelocation || type != memos.relocatedType(slot)))
								throw new InternalError('--check-reuse: ${fn.name} relocates otherwise than in the tables this build extends');
						}
						if (relocation != compiler.backend.hl.incremental.HlLink.STALE) {
							var moves = relocation == compiler.backend.hl.incremental.HlLink.MOVES;
							if (!same && changed != null)
								changed.push(position);
							memos.relocated(slot, relocationEpoch, type, moves);
							lower.code.functions.push(entry.fn);
							relocated.push(entry);
							relocatedTypes.push(type);
							relocatedMoves.push(moves);
							lower.reusedFunctions++;
							if (moves)
								lower.movedFunctions++;
							continue;
						}
					}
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
						if (lower.trustCache) {
							var entry = new compiler.backend.hl.incremental.HlLoweredFunction(fn.name, null, lowered,
								compiler.backend.hl.incremental.HlRequestList.EMPTY);
							lower.code.functions.push(lowered);
							entries.set(fn.name, entry);
							relocated.push(entry);
							if (changed != null)
								changed.push(position);
						} else if (lower.relocatable) {
							// The function's requests were recorded from its start.
							var keys = lower.recordedKeys;
							if (keys == null)
								throw new InternalError("HashLink lowering: a function's requests were not recorded");
							var entry = compiler.backend.hl.incremental.HlLoweredFunction.recorded(fn.name, fn, lowered,
								keys,
								lower.recordedAnswers);
							lower.view.endFunction();
							lower.recordedKeys = null;
							if (lower.checkingLinks)
								lower.verifyAnswers(entry);
							if (memos != null) {
								memos.keepLowered(slot, entry);
								if (changed != null)
									changed.push(position);
								memos.relocated(slot, relocationEpoch, lowered.type, false);
							}
							relocated.push(entry);
							relocatedTypes.push(lowered.type);
							relocatedMoves.push(false);
							lower.code.functions.push(lowered);
						} else {
							lower.code.functions.push(lowered);
						}
					} catch (error:InternalError) {
						throw new InternalError('HashLink lowering failed for ${fn.name}${lower.failingRow()}: ${error.message}',
							error.span,
							error);
					} catch (missing:HlMissingEntity) {
						throw new InternalError('HashLink lowering failed for ${fn.name}${lower.failingRow()}: ${missing.message}');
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
				if (!lower.symbols.hasGlobal(name))
					markOwner(name);
			lower.symbols.eachNewGlobal(globalsBeforeLowering, name -> {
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
					lower.manifestPlan = null;
					activePlan = null;
				}
				for (position in 0...program.functions.length)
					if (lower.code.functions[position] == HlLower.SKIPPED_FUNCTION
						&& (activePlan == null
						|| activePlan.dirtySections[activePlan.manifest.functionHomes[position]]))
						HlFunctionBatchLower.lowerSkippedManifestFunctionInPlace(lower, position,
							program.functions[position], memos,
							current, serial, extendedSerial, changed, relocated, relocatedTypes, relocatedMoves);
			}
		}
		if (lower.skippedKept.length > 0) {
			// Once per process, a few names: a test driver reads a child's stderr after it exits, and a line per build fills the pipe.
			HlLower.skippedKeptTotal += lower.skippedKept.length;
			if (!HlLower.reportedSkips) {
				HlLower.reportedSkips = true;
				ErrorStream.write('--check-reuse: kept functions could not be lowered again because their objects or fields are gone, e.g. ${lower.skippedKept.slice(0, 3).join(", ")}\n');
			}
		}
		// The String constants' globals each hold the literal's String: its data, its byte length and its hash, which a string map
		// computes and keeps on first use. Extended tables keep the last build's while it holds the same literals.
		if (extended != null && lower.symbols.sameStringConstants(extended.tables))
			lower.code.constants = extended.constants;
		else
			for (literal in lower.symbols.stringConstantGlobals()) {
				lower.code.constants.push({
					global: literal.global,
					fields: [
						HlSymbolLower.internString(lower, literal.value),
						HlSymbolLower.internInt(lower, HlSymbolTable.utf8ByteLength(literal.value)),
						HlSymbolLower.internInt(lower, 0)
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
				var idx = HlCallLower.requireFunction(lower, fn.name);
				if (idx > maxIdx)
					maxIdx = idx;
			}
			var posByIndex:Array<Int> = [];
			posByIndex.resize(maxIdx + 1);
			for (i in 0...posByIndex.length)
				posByIndex[i] = -1;
			for (pos in 0...program.functions.length)
				posByIndex[HlCallLower.requireFunction(lower, program.functions[pos].name)] = pos;
			inline function ensureImportedType(fnIndex:Int):Void {
				if (fnIndex >= 0 && fnIndex < posByIndex.length) {
					var pos = posByIndex[fnIndex];
					if (pos >= 0 && relocatedTypes[pos] < 0) {
						var f = program.functions[pos];
						var argTypes = f.arguments.length == 0
							? HlLower.EMPTY_IR_TYPES : [for (a in f.arguments) a.type];
						relocatedTypes[pos] = lower.symbols.internType(IrType.Function(argTypes, f.result));
					}
				}
			}
			for (pos in activePlan.dirtyPositions) {
				var entry = relocated[pos];
				for (index in 0...entry.requests.length) {
					var key = entry.requests.key(index);
					if (lower.requestKeys.table(key) == compiler.backend.hl.incremental.HlRequestKeys.FUNCTIONS)
						ensureImportedType(current.answer(key));
				}
			}
			var dirtyPaths = new SymbolMap<Bool>();
			for (id in 0...activePlan.dirtySections.length)
				if (activePlan.dirtySections[id])
					dirtyPaths.set(SymbolTable.intern(activePlan.manifest.sections[id].path), true);
			var typeCount = lower.symbols.types.length;
			for (tIndex in 0...typeCount)
				switch lower.symbols.types[tIndex] {
					case Object(name, _, _, _, methods, bindings, _, _) | Structure(name, _, _, methods, bindings, _):
						var typeName = lower.symbols.string(name);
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
		var fnIndices:Null<Array<Int>> = !lower.relocatable ? null : ((reusedSlotLayout && previousTables != null
			&& previousTables.functionIndices != null) ? previousTables.functionIndices
			: (computedFnIndices != null
			? computedFnIndices : [for (fn in program.functions) HlCallLower.requireFunction(lower, fn.name)]));
		if (extended != null && fnIndices != null)
			HlDeclarationLower.dropUnnamedGlobals(lower, extended, relocated, fnIndices, changed, current);
		if (slots != null && activePlan == null)
			lower.loweredTables = new compiler.backend.hl.incremental.HlRelocations.HlLoweredTables(extended != null
				? extended.begun : lower.symbols.lengths(), declarations, slots, lower.settings, lower.symbols, current,
				lower.code.constants,
				chain, serial, fnNames, fnIndices, program.functions, relocated, lower.code.functions, relocatedTypes,
				relocatedMoves, lower.movedFunctions, relocationEpoch,
				lower.programChange == null ? 0 : lower.programChange.producer);
		var functionsDoneAt = Clock.unixTime() * 1000.0;
		PeakProbe.mark("lower-functions-done");
		var allocationAfterFunctions = AllocationMeter.sample();
		var allocationAfterSpanGroups = allocationAfterFunctions;
		if (lower.developmentMetadata) {
			// Build the span-group wrappers only if the monolithic debug section is actually encoded (section builds read
			// each function's `debugLocations` directly). Captures `functions` and `sources`, not `this` (`HlLower`).
			var functions = lower.code.functions, sources = lower.code.sources;
			lower.code.debugSections.push(HlDebugSection.lazy(HlWriter.OPCODE_SOURCE_SPANS, 2, 0, () -> {
				var spanGroups:Array<compiler.backend.hl.HlWriter.HlOpcodeSourceSpanGroup> = [for (fn in functions) {
					index: fn.functionIndex,
					locations: fn.debugLocations,
					body: fn.body
				}];
				HlWriter.encodeOpcodeSourceSpanGroups(spanGroups, sources);
			}, Lz4Block.FAST));
			lower.code.debugSections.push(HlDebugSection.lazy(HlWriter.INLINE_FRAMES, 1, 0, () -> {
				var spanGroups:Array<compiler.backend.hl.HlWriter.HlOpcodeSourceSpanGroup> = [for (fn in functions) {
					index: fn.functionIndex,
					locations: fn.debugLocations,
					body: fn.body,
					inlineVariables: fn.inlineVariables
				}];
				HlWriter.encodeInlineFrames(spanGroups, sources);
			}, Lz4Block.FAST));
			allocationAfterSpanGroups = AllocationMeter.sample();
		}
		var debugDoneAt = Clock.unixTime() * 1000.0;
		var allocationAfterDebug = AllocationMeter.sample();

		lower.code.entryPoint = HlCallLower.requireFunction(lower, program.entryPoint);
		lower.code.ints = lower.symbols.ints;
		lower.code.floats = lower.symbols.floats;
		lower.code.strings = lower.symbols.stringTable();
		lower.code.types = lower.symbols.types;
		lower.code.globals = lower.symbols.globalTable();
		lower.code.functionNames = fnNames;
		lower.code.globalNames = lower.symbols.globalNames();
		if (lower.trustCache)
			lower.code.typeKeys = lower.symbols.renamedTypeKeys();
		if (lower.relocatable && fnIndices != null)
			lower.code.relocations = new compiler.backend.hl.incremental.HlRelocations(lower.code.functions, relocated,
				fnIndices, relocatedTypes, relocatedMoves, current,
				chain, serial, extendedSerial, changed, redefined, lower.symbols.dropped);
		else if (lower.trustCache || lower.sectioned)
			lower.code.relocations = compiler.backend.hl.incremental.HlRelocations.identity(lower.code.functions,
				lower.trustCache ? relocated : null, lower.liveChain, serial, extendedSerial, changed);
		var finalizedAt = Clock.unixTime() * 1000.0;
		var allocationAfterFinalize = AllocationMeter.sample();
		lower.allocationPhases = [
			AllocationMeter.delta("backend-metadata", allocationAtStart, allocationAfterMetadata),
			AllocationMeter.delta("backend-functions", allocationAfterMetadata, allocationAfterFunctions),
			AllocationMeter.delta("backend-debug", allocationAfterFunctions, allocationAfterDebug),
			AllocationMeter.delta("backend-debug-span-groups", allocationAfterFunctions, allocationAfterSpanGroups),
			AllocationMeter.delta("backend-debug-encode", allocationAfterSpanGroups, allocationAfterDebug),
			AllocationMeter.delta("backend-finalize", allocationAfterDebug, allocationAfterFinalize)
		];
		lower.metadataMs = metadataDoneAt - startedAt;
		lower.functionsMs = functionsDoneAt - metadataDoneAt;
		lower.debugMs = debugDoneAt - functionsDoneAt;
		lower.finalizationMs = finalizedAt - debugDoneAt;
	}
}
