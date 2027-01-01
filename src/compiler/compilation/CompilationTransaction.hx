package compiler.compilation;

import compiler.CodegenCompiler;
import compiler.CodegenCompiler.BaseCompileResult;
import compiler.compilation.BuildRetries.DemandBodiesNeeded;
import compiler.compilation.BuildRetries.StaticInitializersNeeded;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic;
import std.time.Clock;

/** Owns snapshot, rollback, and publication boundaries for one compilation. */
class CompilationTransaction {
	final compiler:CodegenCompiler;
	final entryModule:String;
	final token:Null<CancellationToken>;
	final startingBackend:Null<BackendSession>;
	final indexSemantics:Bool;

	public function new(compiler:CodegenCompiler, entryModule:String, token:Null<CancellationToken>,
			startingBackend:Null<BackendSession>,
			indexSemantics = true) {
		this.compiler = compiler;
		this.entryModule = entryModule;
		this.token = token;
		this.startingBackend = startingBackend;
		this.indexSemantics = indexSemantics ?? true;
	}

	public function run():BaseCompileResult {
		var attempts = 0,
			headerRetries = 0,
			allowHeaders = true,
			fullBodyModules:Null<Map<String, Bool>> = null,
			forceDemandUnits:Null<Map<String, Bool>> = null,
			typesStaticInitializers = false;
		while (true) {
			var transactionStartedAt = Clock.unixTime() * 1000.0;
			compiler.publication.beforeCompile();
			var snapshot = compiler.state;
			var snapshotDoneAt = Clock.unixTime() * 1000.0;
			var inPlace = !compiler.options.keepSession && !compiler.livePatching && startingBackend == null
				&& !compiler.publication.status().tracking && !compiler.storeLoaded;
			var candidate = inPlace ? snapshot : snapshot.copyForCandidate(startingBackend);
			var rollback:Map<String, compiler.modules.ModuleState> = inPlace ? [] : snapshot.modules;
			try {
				var context = new CompilationContext(compiler, candidate, indexSemantics);
				context.forceDemandUnits = forceDemandUnits;
				context.typesStaticInitializers = typesStaticInitializers;
				context.allowRestoredHeaders = allowHeaders && !inPlace && !indexSemantics;
				context.fullBodyModules = fullBodyModules;
				var frontendStartedAt = Clock.unixTime() * 1000.0;
				var result = CompilationPipeline.compile(context, entryModule, token, rollback,
					transactionStartedAt, snapshotDoneAt, frontendStartedAt,
					indexSemantics, compiler.publication.baseline());
				var abi = candidate.publishedAbi;
				compiler.adoptCandidate(candidate);
				if (result.unchanged)
					compiler.publication.unchanged(result.revision);
				else
					compiler.publication.candidate(result.revision, abi, snapshot);
				return result;
			} catch (needed:compiler.syntax.AstBody.BodyRequired) {
				if (!allowHeaders || inPlace)
					throw needed;
				compiler.state.undoUntaken();
				var addedFull = false,
					sourcePath = needed.sourcePath;
				if (sourcePath != null && headerRetries < 8) {
					if (fullBodyModules == null)
						fullBodyModules = [];
					for (name => state in compiler.state.modules)
						if (state.source.path == sourcePath && !fullBodyModules.exists(name)) {
							fullBodyModules.set(name, true);
							addedFull = true;
						}
				}
				if (addedFull)
					headerRetries++;
				else
					allowHeaders = false;
				continue;
			} catch (needed:DemandBodiesNeeded) {
				if (!inPlace)
					compiler.state.undoUntaken();
				if (forceDemandUnits == null)
					forceDemandUnits = [];
				if (fullBodyModules == null)
					fullBodyModules = [];
				var addedNew = false;
				for (entry in needed.missing) {
					if (!forceDemandUnits.exists(entry.name)) {
						forceDemandUnits.set(entry.name, true);
						addedNew = true;
					}
					fullBodyModules.set(entry.module, true);
					var mod = compiler.writableModule(entry.module);
					if (mod != null && mod.units.hasTyped(entry.name)) {
						mod.units.removeFunction(entry.name);
						mod.units.setIrPending(entry.name, true);
					}
				}
				if (!addedNew || ++attempts > 32)
					throw new compiler.core.InternalError('DemandBodiesNeeded failed to converge after $attempts retries: '
						+ [for (m in needed.missing) m.module + ":" + m.name].join(", "));
				continue;
			} catch (needed:StaticInitializersNeeded) {
				if (!inPlace)
					compiler.state.undoUntaken();
				if (typesStaticInitializers)
					throw new compiler.core.InternalError(needed.message);
				typesStaticInitializers = true;
				continue;
			} catch (error:Exception) {
				// What the build wrote to the session's database and no commit took is undone at once, so the compiler's state reads as
				// it was taken. A compile that keeps no session built in place, and has no state to return to.
				if (!inPlace)
					compiler.state.undoUntaken();
				if (error is compiler.core.CancellationError)
					throw error;
				var failedDiagnostics:Map<String, Array<Diagnostic>> = [];
				for (name => state in candidate.modules)
					failedDiagnostics.set(name, state.diagnostics.copy());
				for (name => diagnostics in failedDiagnostics) {
					var module = compiler.writableModule(name);
					if (module != null)
						module.diagnostics = diagnostics;
				}
				throw error;
			}
		}
	}
}
