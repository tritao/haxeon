package compiler.service;

import compiler.Compiler;
import compiler.Compiler.CompileResult;
import compiler.CompilerBase;
import compiler.core.CancellationToken;
import compiler.core.InternalError;

/**
 * A language service whose compilers build as well (`Compiler`, every backend), for hosts that compile through it, such as the
 * JSON-lines editor service. The language server uses `LanguageService`, which links no backend.
 */
class BuildingLanguageService extends LanguageService {
	public function new(stdlib:String, ?identityState:std.bytes.Bytes) {
		super(stdlib, identityState, false, null, null, null, compiler.compilation.AllBackendsRegistry.instance);
	}

	override function makeCompiler(identityState:Null<std.bytes.Bytes>,
			ffi:Null<compiler.ffi.FfiRegistry.FfiConfiguration>,
			stored:Null<compiler.query.QueryStore.StoredQueries>):CompilerBase
		return new Compiler(stdlib, identityState, ffi, stored);

	public function compile(entryModule:String, ?token:CancellationToken):CompileResult {
		var built:Null<Compiler> = compiler is Compiler ? cast compiler : null;
		if (built == null)
			throw new InternalError("The building language service holds a compiler that does not build");
		return built.compile(entryModule, token);
	}
}
