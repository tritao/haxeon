package compiler;

import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.core.SourceAnchor.SourceAnchors;
import compiler.ir.model.Ir.IrProgram;
import compiler.ir.pipeline.IrProgramAssembler;
import compiler.ir.pipeline.TargetProfile;
import compiler.runtime.CompilerIntrinsics;
import compiler.runtime.NativeRegistry;
import compiler.semantic.ModuleCanonicalizer;
import compiler.tools.CompilerDriver;
import compiler.types.TypedAst.TypedProgram;

/**
 * One source compiled as a program's entry module, typed or to portable IR that none of the IR passes has run on, for a test
 * to check the typing or run the passes it checks. The source goes through the compiler's own frontend (`Compiler.analyze`):
 * its names resolve as a build resolves them, the prelude and the standard library (`stdlib`, as the command line's default)
 * included, and an error is thrown as a build's is.
 */
class Frontend {
	public static function compile(source:String, target = DEFAULT_TARGET):IrProgram
		return compileFile(new SourceFile("<memory>", source), target);

	public static function compileFile(file:SourceFile, target = DEFAULT_TARGET):IrProgram
		return build(file, target).program;

	/** `source`'s IR with the anchors its positions count from, for a backend to place them (`BackendOptions.sources`). */
	public static function compileWithSources(source:String, target = DEFAULT_TARGET):{
		program:IrProgram,
		sources:SourceAnchors
	} {
		var built = build(new SourceFile("<memory>", source), target);
		return {program: built.program, sources: built.compiler.sourceAnchors()};
	}

	/** `source` typed as a program's entry module, as a build types it. */
	public static function type(source:String, target = DEFAULT_TARGET):TypedProgram
		return typeFile(new SourceFile("<memory>", source), target).typed;

	/** The name a function the source declares at its top has in the program: `Main.name`, and `main` for `main`. */
	public static function functionName(name:String):String
		return ModuleCanonicalizer.canonicalName(ENTRY, ENTRY, name);

	/** The module the source is. */
	public static inline final ENTRY = "Main";

	/** The target a source is typed for unless a test names another: the command line's default. */
	public static inline final DEFAULT_TARGET = "hl";

	static function build(file:SourceFile, target:String):{program:IrProgram, compiler:Compiler} {
		var analyzed = typeFile(file, target);
		// The IR stays portable: a test runs the passes and the backend it checks on it.
		return {
			program: IrProgramAssembler.generate(analyzed.typed, TargetProfile.portable,
				new NativeRegistry(CompilerIntrinsics.configuration()).irNatives()),
			compiler: analyzed.compiler
		};
	}

	/** `file` typed as the entry module of a build for `target` (`CompilerDriver.targetDefines`). */
	static function typeFile(file:SourceFile, target:String):{typed:TypedProgram, compiler:Compiler} {
		var compiler = new Compiler();
		CompilerIntrinsics.register(compiler);
		compiler.addStandardLibrarySourceRoot("stdlib");
		compiler.configure("frontend-" + target, "frontend", CompilerDriver.targetDefines(target));
		compiler.update(file.path, file.text, ENTRY);
		compiler.analyze(ENTRY, null, true);
		var typed = compiler.lastTypedProgram;
		if (typed == null)
			throw new InternalError("An analysis keeps its typed program");
		return {typed: typed, compiler: compiler};
	}
}
