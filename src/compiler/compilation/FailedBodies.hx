package compiler.compilation;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.modules.ModuleState;
import compiler.semantic.ModuleCanonicalizer;
import compiler.syntax.Ast.AstFunction;
import compiler.types.TypedAst.FunctionOriginKind;
import compiler.types.typing.TypingFailure;

/**
 * An editor's analysis (`AnalysisRequest.tolerateUnresolved`) that failed only in bodies keeps what it typed: the program is whole
 * with what stands for the bodies that failed (`TypingSession.standIn`), and each module keeps the names of those bodies
 * (`ModuleState.failedBodies`) beside its diagnostics. Every later analysis of the module types them again, so an error
 * is reported for as long as it is there, where it is now; an edit elsewhere leaves it standing.
 */
class FailedBodies {
	/**
	 * The bodies the errors of `failure` are in, by module, among the modules `names` of `state`: null when an error is in none (a
	 * field's initializer, a declaration), or a body that failed has none of the errors, as then nothing says what to type again.
	 */
	public static function of(state:SessionState, names:Array<String>, failure:TypingFailure,
			tolerated:Null<Array<Diagnostic>>):Null<Map<String, Map<String, Bool>>> {
		var result:Map<String, Map<String, Bool>> = [],
			byPath:Map<String, ModuleState> = [],
			found:Map<String, Bool> = [];
		for (name in names) {
			var module = state.modules.get(name);
			if (module != null)
				byPath.set(module.source.path, module);
		}
		// What is tolerated is recorded again as it is met (`SemanticProgram.tolerated`), so it need not be in a body.
		for (diagnostic in tolerated ?? []) {
			var module = byPath.get(diagnostic.span.file.path),
				body = module == null ? null : bodyAt(module, diagnostic);
			if (module != null && body != null)
				add(result, module.name, body);
		}
		for (diagnostic in failure.diagnostics) {
			var module = byPath.get(diagnostic.span.file.path);
			if (module == null)
				return null;
			// The parser's errors are the module's while its text is the same (`ModuleState.syntaxRepairs`).
			if (module.syntaxRepairs.indexOf(diagnostic) >= 0)
				continue;
			var body = bodyAt(module, diagnostic);
			if (body == null)
				return null;
			add(result, module.name, body);
			found.set(body, true);
		}
		for (name in failure.standIns.keys())
			if (!found.exists(name))
				return null;
		return result;
	}

	static function add(bodies:Map<String, Map<String, Bool>>, module:String, body:String):Void {
		var held = bodies.get(module);
		if (held == null)
			bodies.set(module, held = []);
		held.set(body, true);
	}

	/** The bodies of `module` its errors `diagnostics` are in; null when one is in none, but for the parser's. */
	public static function inModule(module:ModuleState, diagnostics:Array<Diagnostic>):Null<Map<String, Bool>> {
		var result:Map<String, Bool> = [];
		for (diagnostic in diagnostics) {
			if (!isError(diagnostic) || module.syntaxRepairs.indexOf(diagnostic) >= 0)
				continue;
			var body = diagnostic.span.file.path == module.source.path ? bodyAt(module, diagnostic) : null;
			if (body == null)
				return null;
			result.set(body, true);
		}
		return result;
	}

	public static function isError(diagnostic:Diagnostic):Bool
		return diagnostic.severity.match(Error);

	/** The canonical name of the function of `module`, as it is parsed, whose body or signature `diagnostic` is in, or null. */
	static function bodyAt(module:ModuleState, diagnostic:Diagnostic):Null<String> {
		var ast = module.ast;
		if (ast == null)
			return null;
		var start = diagnostic.span.start, end = diagnostic.span.end;
		function holds(fn:AstFunction):Bool
			return start >= fn.span.start && end <= fn.span.end;
		for (fn in ast.functions)
			if (holds(fn))
				return ModuleCanonicalizer.canonicalName(module.name, fn.name);
		for (decl in ast.classes)
			for (method in decl.methods)
				if (holds(method))
					return ModuleCanonicalizer.typePath(module.name, ast.packageName, decl.name, decl.visibility) + "."
						+ method.name;
		for (decl in ast.abstracts)
			for (method in decl.methods)
				if (holds(method))
					return ModuleCanonicalizer.typePath(module.name, ast.packageName, decl.name, decl.visibility) + "."
						+ method.name;
		return null;
	}

	/** Selects the bodies that failed in the analysis before, for `build` to type again whatever changed. */
	public static function select(build:FrontendCompilation.FrontendBuild, selected:Map<String, Bool>):Void {
		var owners = build.semanticAssembly.owners;
		for (name in build.names) {
			var state = build.context.state.modules.get(name),
				failed = state == null ? null : state.failedBodies;
			if (failed != null)
				for (body in failed.keys())
					if (owners.exists(body))
						selected.set(body, true);
		}
	}

	/** Records on the modules of `build` which of their bodies failed, by module (`of`): none of the others has one that did. */
	public static function record(build:FrontendCompilation.FrontendBuild,
			bodies:Map<String, Map<String, Bool>>):Void {
		for (name in build.names) {
			var state = build.context.state.modules.get(name), failed = bodies.get(name);
			if (state != null && (failed != null || state.failedBodies != null))
				build.context.state.writableState(name, build.rollbackModules).failedBodies = failed;
		}
	}

	/**
	 * Once the program of `build` is published, puts what the bodies that failed give as far as they type (`TypingFailure.partial`)
	 * in place of the signatures that stood for them, and indexes it where bodies are indexed: the editor reads it as it reads a
	 * typed body.
	 */
	public static function publishPartial(build:FrontendCompilation.FrontendBuild, failure:TypingFailure):Void {
		var context = build.context, moduleOf:Map<String, String> = [];
		for (fn in failure.partial) {
			var origin = fn.origin,
				module = build.semanticAssembly.owners.get(fn.name)
					?? (origin == null ? null : moduleOf.get(origin) ?? build.semanticAssembly.owners.get(origin));
			if (module == null || (origin != null && fn.originKind != FunctionOriginKind.Lambda))
				continue;
			moduleOf.set(fn.name, module);
			var state = context.state.writableState(module, build.rollbackModules);
			state.units.setTyped(fn.name, fn, state.revision);
			var model = state.semanticModel, indexed = context.indexedBodyModules;
			if (model == null)
				continue;
			if (indexed == null || indexed.exists(module))
				model.index.indexTypedFunction(fn, context.state.semanticWorkspace.resolveSymbolId,
					context.state.semanticWorkspace.resolveEnumCaseId, build.token);
			else if (context.session != null)
				context.session.moduleRecord(state).markUnindexedBody(fn.name);
		}
	}
}

/** An editor's analysis that failed in bodies and kept the program all the same (`FailedBodies`). */
class KeptFailure extends CompileError {
	/** The program's modules, as `AnalysisResult.moduleNames` names them. */
	public final moduleNames:Array<String>;

	public function new(diagnostics:Array<Diagnostic>, moduleNames:Array<String>) {
		super(diagnostics[0], diagnostics.slice(1));
		this.moduleNames = moduleNames;
	}
}
