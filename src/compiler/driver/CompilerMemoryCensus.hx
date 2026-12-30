package compiler.driver;

import compiler.Compiler;
import compiler.backend.hl.incremental.HlModuleAssembler;
import compiler.compilation.AllBackendsRegistry.AllBackendSessionCaches;
import compiler.compilation.HashLinkBackendSession;
import compiler.driver.CompilerSession;
import runtime.NumberText;
import std.memory.Collector;
import std.process.Environment;

private typedef CensusStep = {name:String, release:() -> Void}

/**
 * A diagnostic for what a compiler session keeps. With HAXEON_COMPILER_CENSUS set, the worker, after its first build, releases the
 * things a session holds one at a time and prints the live heap after each (`census kept <step> total ... live`, in the worker's log).
 * What a step removes is what only that owner kept alive at that moment, given the owners released before it, where the census by path
 * charges a shared block to the owner nearest the roots. HL_GC_CENSUS_PAGES_ONLY=1 leaves out each step's census by owner and type.
 * This leaves the worker unusable: it has dropped the caches and the modules a build needs, so a diagnostic run is one build followed
 * by the census, and the worker is then discarded.
 */
class CompilerMemoryCensus {
	@:processWide("a diagnostic run is one build and one census per process")
	static var done = false;
	@:processWide("a diagnostic run is one build and one census per process")
	static var builds = 0;

	public static function run(session:CompilerSession):Bool {
		#if hl
		if (Environment.variable("HAXEON_COMPILER_CENSUS") == null || done)
			return false;
		// HAXEON_COMPILER_CENSUS_BUILD=<n> takes the census after the n-th build of the worker (default the first), to see an edited state.
		builds++;
		var wanted = Environment.variable("HAXEON_COMPILER_CENSUS_BUILD");
		if (builds < (wanted == null ? 1 : NumberText.parseIntPrefix(wanted) ?? 1))
			return false;
		done = true;
		if (session.activeCompiler() == null)
			return false;
		// The database is emptied below: what a store written after that would hold is no build's.
		session.unsavedStore = null;
		releaseOwners(session);
		session.reset();
		compiler.core.Parallel.releaseWorkers();
		Collector.printLiveCensus("kept the process without a session");
		return true;
		#else
		return false;
		#end
	}

	#if hl
	/** Runs the steps in a frame of its own, so that none of its locals keeps the compiler for the last census. */
	@:noInline static function releaseOwners(session:CompilerSession):Void {
		var compiler = session.activeCompiler();
		if (compiler == null)
			return;
		var steps = stepsOf(session, compiler),
			limit = Environment.variable("HAXEON_COMPILER_CENSUS_STEPS"),
			count = steps.length;
		if (limit != null)
			count = Math.trunc(Math.min(count, NumberText.parseIntPrefix(limit) ?? count));
		for (index in 0...count) {
			steps[index].release();
			Collector.printLiveCensus("kept " + steps[index].name);
		}
	}

	/** The session's owners in the order they are released: by subsystem, then each query kind that is left. */
	static function stepsOf(session:CompilerSession, compiler:Compiler):Array<CensusStep> {
		var state = compiler.state, scope = compiler.sessionScope;
		var steps:Array<CensusStep> = [{name: "baseline", release: () -> {}
		},
			{name: "compile result and pipeline snapshot", release: () -> {
				compiler.dropCachedResult();
				scope.pipelineSnapshots.clear();
				scope.storedPipelineSnapshot.dropValues();
			}
		},
			{name: "typed program and typed functions", release: () -> {
				state.releaseTypedProgram();
				for (module in compiler.modules) {
					module.units.releaseTyped();
					module.units.clearTypedBodies();
				}
			}
		},
			{name: "syntax trees, tokens and canonical declarations", release: () -> {
				state.semanticProgram = null;
				state.releaseSyntax();
			}
		},
			{name: "source texts", release: () -> {
				session.cachedSourceReads().clear();
				compiler.retireSources();
				for (module in compiler.modules)
					module.releaseLoadedText();
			}
		},
			{
				name: "modules' session records",
				release: () -> for (module in compiler.modules)
					module.releaseSessionRecord()
			},
			{
				name: "demand snapshot",
				release: () -> scope.demandIrSnapshot = null
			},
			{name: "generated IR and objects", release: () -> {
				state.releaseGeneratedIr();
				for (module in compiler.modules) {
					module.units.releaseMade();
					module.units.clearPending();
				}
			}
		},
			{name: "IR stage memos", release: () -> scope.stageMemos.clear()},
			{name: "HashLink functions and assembler", release: () -> {
				var hashLink:Null<HashLinkBackendSession> = compiler.backend is HashLinkBackendSession
					? cast compiler.backend : null;
				if (hashLink != null) {
					hashLink.loweredTables = null;
					hashLink.assembler = new HlModuleAssembler();
				}
				var hlCaches = AllBackendSessionCaches.of(scope);
				if (hlCaches != null) {
					hlCaches.hlFunctions.lowered.clear();
					hlCaches.hlFunctions.clearWarmCaches();
				}
			}
		},
			{name: "HashLink sections", release: () -> {
				var hashLink:Null<HashLinkBackendSession> = compiler.backend is HashLinkBackendSession
					? cast compiler.backend : null;
				if (hashLink != null)
					hashLink.clearSnapshotCache();
			}
		},
			{name: "function map and descriptors", release: () -> {
				session.functionMap = new compiler.driver.IndexText();
				session.descriptors = new compiler.driver.DescriptorFiles();
			}
		},
			{name: "declaration facts", release: () -> state.declarationFacts.clear()},
			{
				name: "declaration owners",
				release: () -> state.declarationOwners = new compiler.semantic.DeclarationOwners()
			}];
		// HAXEON_COMPILER_CENSUS=kinds: each query kind that is left is a step of its own.
		if (Environment.variable("HAXEON_COMPILER_CENSUS") == "kinds")
			for (kind in state.queries.registeredKinds())
				steps.push({name: "kind " + kind.kindName, release: kind.dropValues});
		else
			steps.push({
				name: "other query kinds",
				release: () -> for (kind in state.queries.registeredKinds())
					kind.dropValues()
			});
		steps.push({name: "session scope", release: scope.release});
		return steps;
	}
	#end
}
