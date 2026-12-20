package compiler;

import compiler.backend.BackendTargets;
import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.core.SourceAnchor.SourceAnchors;
import compiler.ir.Ir.IrProgram;
import compiler.ir.pipeline.IrProgramAssembler;
import compiler.ir.pipeline.TargetProfile;
import compiler.runtime.CompilerIntrinsics;
import compiler.runtime.NativeRegistry;
import compiler.semantic.ModuleCanonicalizer;
import compiler.types.TypedAst.TypedProgram;

/**
 * One source compiled as a program's entry module, typed or to portable IR that none of the IR passes has run on, for a test
 * to check the typing or run the passes it checks. The source goes through the compiler's own frontend (`Compiler.analyze`):
 * its names resolve as a build resolves them, the prelude and the standard library (`stdlib`, as the command line's default)
 * included, and an error is thrown as a build's is. `options` are the build's options, the command line's defaults when
 * left out: a source written against the legacy Haxe 4 modules takes `compatHaxe`, as a build of it does (ADR 0047).
 */
class Frontend {
	/** `source`'s IR for `profile`, portable by default. */
	public static function compile(source:String, target = DEFAULT_TARGET, ?profile:TargetProfile,
			?options:CompileOptions):IrProgram
		return build(new SourceFile("<memory>", source), target, profile, options).program;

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
	public static function type(source:String, target = DEFAULT_TARGET, ?options:CompileOptions):TypedProgram
		return typeFile(new SourceFile("<memory>", source), target, false, null, options);

	/**
	 * `file` typed as the entry module of a build for `target`, its diagnostics naming the file. A `library` declares no
	 * `main`; `nativeAbi` names the C ABI its native layouts are for (`native-abi-target`), the target's own by default.
	 */
	public static function typeFile(file:SourceFile, target = DEFAULT_TARGET, library = false, ?nativeAbi:String,
			?options:CompileOptions):TypedProgram
		return analyze(file, target, library, nativeAbi, options).typed;

	/** The name a function the source declares at its top has in the program: `Main.name`. */
	public static function functionName(name:String):String
		return ModuleCanonicalizer.canonicalName(ENTRY, name);

	/** The module the source is. */
	public static inline final ENTRY = "Main";

	/** The target a source is typed for unless a test names another: the command line's default. */
	public static inline final DEFAULT_TARGET = "hl";

	static function build(file:SourceFile, target:String, ?profile:TargetProfile,
			?options:CompileOptions):{
				program:IrProgram,
				compiler:Compiler
			} {
		var analyzed = analyze(file, target, false, null, options), semantic = analyzed.compiler.state.semanticProgram;
		if (semantic == null)
			throw new compiler.core.InternalError("A typed program leaves its semantic program");
		// The IR stays portable unless a test names a profile: it runs the passes and the backend it checks on it.
		return {
			program: IrProgramAssembler.generate(analyzed.typed, semantic.declarations,
				profile ?? TargetProfile.portable,
				new NativeRegistry(CompilerIntrinsics.configuration()).irNatives()),
			compiler: analyzed.compiler
		};
	}

	/** `file` typed as the entry module of a build for `target` (`BackendTargets.defines`), as `typeFile` describes. */
	static function analyze(file:SourceFile, target:String, library:Bool, nativeAbi:Null<String>,
			options:Null<CompileOptions>):{
				typed:TypedProgram,
				compiler:Compiler
			} {
		var compiler = new Compiler("stdlib"), defines = BackendTargets.defines(target);
		compiler.options = new CompileOptions({compatHaxe: true});
		if (nativeAbi != null)
			defines.push("native-abi-target=" + nativeAbi);
		compiler.configure("frontend-" + target, "frontend", defines);
		if (options != null)
			compiler.options = options;
		compiler.update(file.path, file.text, ENTRY);
		compiler.analyze(ENTRY, null, {requireEntry: !library, lowers: true});
		var typed = compiler.lastTypedProgram;
		if (typed == null)
			throw new InternalError("An analysis keeps its typed program");
		return {typed: typed, compiler: compiler};
	}
}
