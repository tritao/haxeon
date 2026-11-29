package compiler.types;

import compiler.semantic.GenericSpecializationRegistry;
import compiler.semantic.ProgramFacts;
import compiler.semantic.SemanticProgram;
import compiler.syntax.Ast.AstProgram;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.ProgramTyper;
import compiler.types.typing.RetainedFromPrevious;

typedef TyperPhaseMetrics = compiler.types.typing.TypingMetrics.TyperPhaseMetrics;
typedef MeasuredTypedProgram = compiler.types.typing.TypingMetrics.MeasuredTypedProgram;

/** Public entry points for semantic-to-typed-program conversion. */
class Typer {
	public static function type(program:AstProgram):TypedProgram
		return new ProgramTyper(new BodyTyper(null, null)).typeProgramMeasured(SemanticProgram.analyze(program), null,
			true, null).program;

	/** Type a reusable module without requiring an executable main function. */
	public static function typeLibrary(program:AstProgram, ?nativeAbiTarget:String):TypedProgram
		return new ProgramTyper(new BodyTyper(null, null,
			nativeAbiTarget)).typeProgramMeasured(SemanticProgram.analyze(program), null, false, null).program;

	public static function typeSelected(program:AstProgram, selected:Map<String, Bool>,
			?externals:Map<String, {
				arguments:Array<CompilerType>,
				result:CompilerType
			}>, ?entryPoint:String):TypedProgram
		return typeAnalyzed(SemanticProgram.analyze(program), selected, externals, entryPoint);

	public static function typeAnalyzed(semantic:SemanticProgram, selected:Map<String, Bool>,
			?externals:Map<String, {
				arguments:Array<CompilerType>,
				result:CompilerType
			}>, ?entryPoint:String):TypedProgram
		return typeAnalyzedMeasured(semantic, selected, externals, entryPoint).program;

	public static function typeAnalyzedMeasured(semantic:SemanticProgram, selected:Map<String, Bool>,
			?externals:Map<String, {
				arguments:Array<CompilerType>,
				result:CompilerType
			}>, ?entryPoint:String, ?specializations:GenericSpecializationRegistry,
			?nativeAbiTarget:String, ?cachedMetadata:TypedProgram, ?facts:ProgramFacts, requireMain:Bool = true,
			?retained:RetainedFromPrevious, reverseTypingOrder:Bool = false,
			?kept:compiler.types.typing.ProgramTyper.KeptDeclarations,
			elaborateGenerics:Bool = false,
			?entrySpan:compiler.core.Source.SourceSpan, ?nullSafety:Array<compiler.NullSafetyRule>,
			lambdaTrailingValues:Bool = false,
			?defaults:Array<compiler.types.typing.ProgramTyper.SelectedDefault>,
			keepDefaults:Bool = false):MeasuredTypedProgram
		return new ProgramTyper(new BodyTyper(externals, specializations, nativeAbiTarget),
			reverseTypingOrder, elaborateGenerics, nullSafety, lambdaTrailingValues).typeProgramMeasured(semantic,
			selected, requireMain,
			entryPoint,
			cachedMetadata, facts,
			retained, kept, entrySpan, defaults, keepDefaults);
}
