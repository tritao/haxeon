package compiler.compilation;

import compiler.CompilerBase;
import compiler.CompilerBase.BaseCompileResult;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic;
import std.time.Clock;

/**
 * Internal retry signal raised when on-demand IR generation reaches a restored deferred function without a stored body. `missing`
 * holds each such function, and the function it is made with when it is no unit of its own: a dispatch entry's method.
 */
class DemandBodiesNeeded extends Exception {
	public final missing:Array<{module:String, name:String}>;

	public function new(missing:Array<{module:String, name:String}>) {
		super("on-demand IR walk requires retyping restored deferred bodies");
		this.missing = missing;
	}
}

/**
 * Internal retry signal raised when a boot function has to be made again from a static field restored without its initializer: the
 * retry types every declaration again (`CompilationContext.typesStaticInitializers`).
 */
class StaticInitializersNeeded extends Exception {
	public function new(name:String)
		super('the boot function "$name" needs static initializers a store restored without');
}

/** Owns snapshot, rollback, and publication boundaries for one compilation. */
class CompilationTransaction {
	final compiler:CompilerBase;
	final entryModule:String;
	final token:Null<CancellationToken>;
	final startingBackend:Null<BackendSession>;
	final indexSemantics:Bool;

	public function new(compiler:CompilerBase, entryModule:String, token:Null<CancellationToken>,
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
			allowHeaders = true,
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
				allowHeaders = false;
				continue;
			} catch (needed:DemandBodiesNeeded) {
				if (!inPlace)
					compiler.state.undoUntaken();
				if (forceDemandUnits == null)
					forceDemandUnits = [];
				var addedNew = false;
				for (entry in needed.missing) {
					if (!forceDemandUnits.exists(entry.name)) {
						forceDemandUnits.set(entry.name, true);
						addedNew = true;
					}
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
