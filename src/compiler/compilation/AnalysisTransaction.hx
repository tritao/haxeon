package compiler.compilation;

import compiler.Compiler;
import compiler.Compiler.AnalysisResult;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic;
import compiler.core.InternalError;
import compiler.modules.ModuleState;
import compiler.types.TypedDeclarations;
import compiler.types.typing.TypingFailure;

/** Runs compiler analysis transactionally without assembling or publishing a runtime artifact. */
class AnalysisTransaction {
	final compiler:Compiler;
	final entryModule:String;
	final token:Null<CancellationToken>;

	/** Fail, as a build does, when the program has no executable entry point. */
	final requireEntry:Bool;

	/** Modules this analysis types beside the compiler's roots, whatever its entry reaches. */
	final roots:Array<String>;

	/** Build the semantic models an editor reads (`Compiler.analyze`). */
	final indexSemantics:Bool;

	/** The caller lowers the typed program (`Compiler.analyze`). */
	final lowers:Bool;

	/** Tolerate missing modules and unknown types or variables (`AnalysisRequest.tolerateUnresolved`). */
	final tolerateUnresolved:Bool;

	/** Modules whose typed bodies are indexed (`AnalysisRequest.indexedBodyModules`), or null for all. */
	final indexedBodyModules:Null<Map<String, Bool>>;

	public function new(compiler:Compiler, entryModule:String, token:Null<CancellationToken>,
			request:Compiler.AnalysisRequest) {
		this.requireEntry = request.requireEntry ?? false;
		this.lowers = request.lowers ?? false;
		this.indexSemantics = request.indexSemantics ?? true;
		this.roots = request.roots ?? [];
		this.tolerateUnresolved = request.tolerateUnresolved ?? false;
		this.indexedBodyModules = request.indexedBodyModules;
		this.compiler = compiler;
		this.entryModule = entryModule;
		this.token = token;
	}

	public function run():AnalysisResult {
		var snapshot = compiler.state,
			candidate = snapshot.copyForCandidate(),
			startedAt = Sys.time() * 1000.0;
		// Diagnostics are cleared where the analysis will look: from the entry and the modules every entry includes.
		var diagnosticWork = [entryModule].concat(compiler.rootModules).concat(roots),
			diagnosticSeen:Map<String, Bool> = [],
			diagnosticCursor = 0;
		while (diagnosticCursor < diagnosticWork.length) {
			var name = diagnosticWork[diagnosticCursor++];
			if (diagnosticSeen.exists(name) || !candidate.modules.exists(name))
				continue;
			diagnosticSeen.set(name, true);
			var state:ModuleState = candidate.modules.get(name);
			if (state.diagnostics.length > 0)
				candidate.writableState(name, snapshot.modules).diagnostics = [];
			for (dependency in state.dependencies)
				diagnosticWork.push(dependency);
		}
		try {
			var context = new CompilationContext(compiler, candidate, indexSemantics, requireEntry, lowers,
				tolerateUnresolved, indexedBodyModules);
			for (root in roots)
				if (context.rootModules.indexOf(root) < 0)
					context.rootModules.push(root);
			var frontend = FrontendCompilation.run(context, entryModule, token, snapshot.modules, startedAt, false,
				indexSemantics);
			var typed = frontend.typedProgram;
			if (typed == null)
				throw new InternalError("An analysis keeps its typed program");
			candidate.lastTypedProgram = typed;
			candidate.lastProgramFacts = frontend.programFacts;
			candidate.typedDeclarations = TypedDeclarations.of(typed);
			for (name in frontend.moduleNames) {
				var state:ModuleState = candidate.modules.get(name);
				if (state.lastGoodRevision != state.revision) {
					state = candidate.writableState(name, snapshot.modules);
					state.lastGoodTokens = state.tokens;
					state.lastGoodAst = state.ast;
					state.lastGoodSemanticModel = state.semanticModel;
					state.lastGoodSource = state.source;
					state.lastGoodRevision = state.revision;
				}
			}
			compiler.adoptCandidate(candidate);
			var diagnosticModules:Array<String> = [];
			for (name => state in candidate.modules) {
				var previous = snapshot.modules.get(name);
				if (previous == null
					|| diagnosticFingerprint(previous.diagnostics) != diagnosticFingerprint(state.diagnostics))
					diagnosticModules.push(name);
			}
			diagnosticModules.sort(Reflect.compare);
			var namespaceUses:Array<compiler.semantic.AliasTable.ModuleNamespaceUse> = [];
			for (name in frontend.moduleNames) {
				var state:ModuleState = candidate.modules.get(name);
				for (use in state.canonicalNamespaceUses)
					namespaceUses.push(use);
			}
			return {
				moduleNames: frontend.moduleNames,
				retyped: frontend.retyped,
				diagnosticModules: diagnosticModules,
				elapsedMs: Sys.time() * 1000.0 - startedAt,
				unboundLocals: typed.unboundLocals,
				nonExceptionThrows: typed.nonExceptionThrows,
				lambdaTrailingValues: typed.lambdaTrailingValues,
				moduleNamespaceUses: namespaceUses,
				checkedBodies: [for (body in frontend.checkedBodies) body.typed]
			};
		} catch (error:haxe.Exception) {
			if (error is compiler.core.CancellationError)
				throw error;
			var failedDiagnostics:Map<String, Array<Diagnostic>> = [];
			for (name => state in candidate.modules)
				failedDiagnostics.set(name, state.diagnostics.copy());
			for (name => diagnostics in failedDiagnostics)
				if (compiler.modules.exists(name)) {
					var state:ModuleState = compiler.modules.get(name);
					state.diagnostics = diagnostics;
				}
			// A typing that recovered from failed bodies indexed the ones that typed (`FrontendCompilation.indexRecoveredTyping`):
			// a module the failed candidate parsed keeps that index as its recovered state, which the editor reads until the
			// next analysis, so it need not guess from syntax.
			if (error is TypingFailure) {
				var failure:TypingFailure = cast error;
				for (name => candidateState in candidate.modules) {
					var state = compiler.modules.get(name),
						ast = candidateState.ast;
					if (failure.indexedModules.exists(name) && state != null && state.ast == null && ast != null
						&& candidateState.semanticModel != null
						&& candidateState.revision == state.revision) {
						state.recoveredAst = ast;
						state.recoveredTokens = candidateState.tokens;
						state.recoveredSemanticModel = candidateState.semanticModel;
					}
				}
			}
			throw error;
		}
	}

	static function diagnosticFingerprint(diagnostics:Array<Diagnostic>):String
		return [
			for (diagnostic in diagnostics)
				diagnostic.code
				+ ":"
				+ diagnostic.span.file.path
				+ ":"
				+ diagnostic.span.start
				+ ":"
				+ diagnostic.span.end
				+ ":"
				+ diagnostic.message
		].join("\n");
}
