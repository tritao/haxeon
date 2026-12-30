package compiler.driver;

import compiler.Compiler;
import compiler.core.ErrorStream;
import compiler.query.QueryMemoryClass;
import compiler.query.QueryMemoryClass.QueryKindMemory;
import std.process.Environment;

/** One non-database session store classified alongside the query database's kinds (`docs/design/COMPILER_FOUNDATIONS.md`, gap 3). */
typedef SessionStoreMemory = {
	final name:String;
	final memoryClass:QueryMemoryClass;
	final entries:Int;
	final estimatedBytes:Int;
}

/** Aggregated totals for one `QueryMemoryClass`. */
typedef MemoryClassTotals = {
	final memoryClass:QueryMemoryClass;
	final kindCount:Int;
	final storeCount:Int;
	final estimatedBytes:Int;
}

/** Complete per-kind and per-store retained memory breakdown of a warm `CompilerSession`. */
typedef SessionMemorySnapshot = {
	final functions:Int;
	final kinds:Array<QueryKindMemory>;
	final stores:Array<SessionStoreMemory>;
	final byClass:Array<MemoryClassTotals>;
	final totalBytes:Int;
	final scratchBytes:Int;
	final bytesPerFunction:Int;
	final undeclaredKinds:Array<String>;
}

/**
 * Classifies and reports retained memory by query kind and session store (`docs/design/COMPILER_FOUNDATIONS.md`, gap 3).
 *
 * Every registered `QueryKindBase` declares its `QueryMemoryClass` (`Decides`, `Output`, `Recomputable`, `History`, `Scratch`),
 * and every retained store kept outside `QueryDatabase` is listed explicitly beside them so memory growth names its owner and
 * `Scratch` can be verified to retain 0 bytes between requests.
 */
class SessionMemoryReport {
	@:processWide("opt-in diagnostic switch read once from HAXEON_MEMORY_REPORT")
	static var enabled = -1;

	public static function isEnabled():Bool {
		if (enabled < 0)
			enabled = Environment.variable("HAXEON_MEMORY_REPORT") != null ? 1 : 0;
		return enabled == 1;
	}

	/** Captures the current per-kind and per-store memory snapshot of `session`. */
	public static function snapshot(session:CompilerSession):SessionMemorySnapshot
		return buildSnapshot(session.activeCompiler(), session);

	/** Captures the per-kind and per-store memory snapshot of a standalone `Compiler` (without a server session). */
	public static function snapshotCompiler(compiler:Compiler):SessionMemorySnapshot
		return buildSnapshot(compiler, null);

	static function buildSnapshot(active:Null<Compiler>, session:Null<CompilerSession>):SessionMemorySnapshot {
		var kinds:Array<QueryKindMemory> = [];
		var stores:Array<SessionStoreMemory> = [];
		var undeclared:Array<String> = [];
		var functions = 0;
		var scratchBytes = 0;

		if (active != null) {
			var state = active.state;
			var queries = state.queries;
			kinds = queries.memoryByKind();
			undeclared = queries.undeclaredMemoryKinds();
			scratchBytes += queries.databaseScratchBytes();
			for (k in kinds)
				scratchBytes += k.scratchBytes;

			// Non-database retained stores, each assigned its declared `QueryMemoryClass`.
			var moduleCount = 0, moduleTextBytes = 0, tokenBytes = 0;
			for (mod in state.modules) {
				moduleCount++;
				moduleTextBytes += mod.loadedText.byteLength() * 2 + mod.source.byteLength;
				tokenBytes += mod.tokens.length * 16;
			}
			stores.push({
				name: "state.modules",
				memoryClass: Recomputable,
				entries: moduleCount,
				estimatedBytes: moduleTextBytes + tokenBytes + moduleCount * 512
			});

			var semantic = state.semanticProgram;
			var sigCount = 0;
			if (semantic != null)
				for (_ in semantic.signatures)
					sigCount++;
			stores.push({
				name: "state.semanticProgram",
				memoryClass: Recomputable,
				entries: sigCount,
				estimatedBytes: semantic == null ? 0 : sigCount * 256
			});

			var typed = state.lastTypedProgram;
			var typedCount = typed == null ? 0 : typed.functions.length + typed.classes.length;
			stores.push({
				name: "state.lastTypedProgram",
				memoryClass: Recomputable,
				entries: typedCount,
				estimatedBytes: typed == null ? 0 : typedCount * 128
			});

			var hashLink:Null<compiler.compilation.HashLinkBackendSession> =
				active.backend is compiler.compilation.HashLinkBackendSession ? cast active.backend : null;
			var backendFuncs = 0, backendBytes = 0;
			if (hashLink != null) {
				var lowered = hashLink.loweredTables;
				if (lowered != null) {
					backendFuncs = lowered.codeFunctions.length;
					backendBytes += backendFuncs * 256;
				}
				if (hashLink.assembler.isPublished()) {
					var liveSlots = hashLink.assembler.cache.slots.length;
					if (liveSlots > backendFuncs)
						backendFuncs = liveSlots;
					backendBytes += liveSlots * 512;
				}
				var sections = hashLink.sections;
				if (sections != null) {
					var exported = sections.exportStored();
					for (entry in exported.sections)
						backendBytes += entry.bytes.length + 128;
				}
			}
			functions = backendFuncs > 0 ? backendFuncs : sigCount;
			stores.push({
				name: "state.backend.hashLink",
				memoryClass: Output,
				entries: backendFuncs,
				estimatedBytes: backendBytes
			});

			var wasm = active.backend.wasm();
			if (wasm != null) {
				var wasmBytes = wasm.retainedBytes();
				stores.push({
					name: "state.backend.wasm",
					memoryClass: Output,
					entries: wasmBytes > 0 ? 1 : 0,
					estimatedBytes: wasmBytes
				});
			}

			var editorCounts = state.editorModels.counts();
			stores.push({
				name: "state.editorModels",
				memoryClass: Recomputable,
				entries: editorCounts.models,
				estimatedBytes: editorCounts.models * 2048 + editorCounts.full * 8192
			});

			var auxEntries = state.assemblyOrder.names.length + state.programObjectOrder.count;
			var auxBytes = active.sessionScope.stageMemos.auxiliaryTablesBytes()
				+ state.assemblyOrder.names.length * 16 + state.programObjectOrder.count * 16;
			stores.push({
				name: "state.irAuxiliaryTables",
				memoryClass: Recomputable,
				entries: auxEntries,
				estimatedBytes: auxBytes
			});

			var snapshots = active.publicationSnapshots();
			stores.push({
				name: "compiler.publications",
				memoryClass: History,
				entries: snapshots.length,
				estimatedBytes: snapshots.length * 1024
			});

			var cachedBytes = active.cachedResultBytes();
			stores.push({
				name: "compiler.cachedCompileResult",
				memoryClass: Output,
				entries: cachedBytes > 0 ? 1 : 0,
				estimatedBytes: cachedBytes
			});

			var stageScratch = active.sessionScope.stageMemos.scratchBytes();
			scratchBytes += stageScratch;
			stores.push({
				name: "session.scratch",
				memoryClass: Scratch,
				entries: scratchBytes > 0 ? 1 : 0,
				estimatedBytes: scratchBytes
			});
		}

		if (session != null) {
			var sourceReadCount = 0, sourceReadBytes = 0;
			for (entry in session.cachedSourceReads()) {
				sourceReadCount++;
				sourceReadBytes += entry.text.byteLength() * 2 + 64;
			}
			stores.push({
				name: "session.sourceReads",
				memoryClass: Decides,
				entries: sourceReadCount,
				estimatedBytes: sourceReadBytes
			});
			stores.push({
				name: "session.functionMap",
				memoryClass: Output,
				entries: session.functionMap.entryCount(),
				estimatedBytes: session.functionMap.retainedBytes()
			});
		}

		var classBytes = [for (_ in 0...QueryMemoryClass.COUNT) 0];
		var classKinds = [for (_ in 0...QueryMemoryClass.COUNT) 0];
		var classStores = [for (_ in 0...QueryMemoryClass.COUNT) 0];
		for (k in kinds) {
			var idx:Int = k.memoryClass;
			classKinds[idx]++;
			classBytes[idx] += k.estimatedBytes;
			if (k.historyBytes > 0)
				classBytes[(History:Int)] += k.historyBytes;
		}
		for (s in stores) {
			var idx:Int = s.memoryClass;
			classStores[idx]++;
			classBytes[idx] += s.estimatedBytes;
		}
		var byClass:Array<MemoryClassTotals> = [
			for (i in 0...QueryMemoryClass.COUNT) {
				memoryClass: cast i,
				kindCount: classKinds[i],
				storeCount: classStores[i],
				estimatedBytes: classBytes[i]
			}
		];
		var totalBytes = 0;
		for (entry in byClass)
			totalBytes += entry.estimatedBytes;
		var bytesPerFunction = functions > 0 ? Math.trunc(totalBytes / functions) : 0;
		return {
			functions: functions,
			kinds: kinds,
			stores: stores,
			byClass: byClass,
			totalBytes: totalBytes,
			scratchBytes: scratchBytes,
			bytesPerFunction: bytesPerFunction,
			undeclaredKinds: undeclared
		};
	}

	/** Prints a concise per-class and top-kind memory report to stderr. */
	public static function print(label:String, session:CompilerSession, topKinds:Int = 25):Void {
		var report = snapshot(session);
		ErrorStream.write('memory $label summary total=${mb(report.totalBytes)} MB functions=${report.functions} '
			+ 'bytes/fn=${report.bytesPerFunction} scratch=${report.scratchBytes} B '
			+ 'kinds=${report.kinds.length} undeclared=${report.undeclaredKinds.length}\n');
		for (c in report.byClass)
			ErrorStream.write('memory $label class ${QueryMemoryClass.label(c.memoryClass)} '
				+ 'bytes=${mb(c.estimatedBytes)} MB kinds=${c.kindCount} stores=${c.storeCount}\n');
		var sortedKinds = report.kinds.copy();
		sortedKinds.sort((a, b) -> b.estimatedBytes - a.estimatedBytes);
		var limit = topKinds < sortedKinds.length ? topKinds : sortedKinds.length;
		for (i in 0...limit) {
			var k = sortedKinds[i];
			if (k.estimatedBytes == 0 && k.scratchBytes == 0)
				break;
			ErrorStream.write('memory $label kind ${QueryMemoryClass.label(k.memoryClass)} '
				+ '${mb(k.estimatedBytes)} MB entries=${k.liveEntries}/${k.entries} '
				+ 'scratch=${k.scratchBytes} B ${k.name}\n');
		}
		for (s in report.stores)
			ErrorStream.write('memory $label store ${QueryMemoryClass.label(s.memoryClass)} '
				+ '${mb(s.estimatedBytes)} MB entries=${s.entries} ${s.name}\n');
	}

	static function mb(bytes:Int):String {
		var tenths = Math.round(bytes / 104857.6);
		return '${Math.floor(tenths / 10)}' + "." + '${tenths % 10}';
	}
}
