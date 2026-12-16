package compiler.compilation;

import compiler.Compiler;
import compiler.Compiler.CompileResult;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic;

/** Owns snapshot, rollback, and publication boundaries for one compilation. */
@:nullSafety(Strict)
class CompilationTransaction {
	final compiler:Compiler;
	final entryModule:String;
	final token:Null<CancellationToken>;
	final startingBackend:Null<BackendSession>;
	final indexSemantics:Bool;

	public function new(compiler:Compiler, entryModule:String, token:Null<CancellationToken>,
			startingBackend:Null<BackendSession>,
			?indexSemantics = true) {
		this.compiler = compiler;
		this.entryModule = entryModule;
		this.token = token;
		this.startingBackend = startingBackend;
		this.indexSemantics = indexSemantics ?? true;
	}

	public function run():CompileResult {
		var transactionStartedAt = Sys.time() * 1000.0;
		compiler.publication.beforeCompile();
		var snapshot = compiler.state;
		var snapshotDoneAt = Sys.time() * 1000.0;
		var inPlace = !compiler.options.keepSession && !compiler.livePatching && startingBackend == null
			&& !compiler.publication.status().tracking;
		var candidate = inPlace ? snapshot : snapshot.copyForCandidate(startingBackend);
		var rollback:Map<String, compiler.modules.ModuleState> = inPlace ? [] : snapshot.modules;
		try {
			var context = new CompilationContext(compiler, candidate, indexSemantics);
			var frontendStartedAt = Sys.time() * 1000.0;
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
		} catch (error:haxe.Exception) {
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
