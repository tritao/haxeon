package compiler.types;

import compiler.semantic.GenericSpecializationRegistry;
import compiler.semantic.ProgramFacts;
import compiler.semantic.SemanticProgram;
import compiler.types.Type.CompilerType;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.ProgramTyper;
import compiler.types.typing.ProgramTyper.KeptDeclarations;
import compiler.types.typing.ProgramTyper.SelectedDefault;
import compiler.types.typing.RetainedFromPrevious;
import compiler.types.typing.RetainedFromPrevious.OwnerSpecialization;

typedef TyperPhaseMetrics = compiler.types.typing.TypingMetrics.TyperPhaseMetrics;
typedef MeasuredTypedProgram = compiler.types.typing.TypingMetrics.MeasuredTypedProgram;

/** What a typing of an analyzed program types and keeps: each field optional, the default the one a plain build takes. */
typedef TypingRequest = {
	/** The declarations to type, by name; every one when null. */
	final ?selected:Map<String, Bool>;

	/**
	 * Leave untyped a body outside `selected` that typed code calls (`ProgramTyper.typeReachedBodies`): for a typing that
	 * leaves bodies for a later one (`AnalysisRequest.defersBodies`).
	 */
	final ?leavesReachedBodies:Bool;

	/** The signatures of the native functions the program may call, by name. */
	final ?externals:Map<String, {arguments:Array<CompilerType>, result:CompilerType}>;

	/** The function the program starts at; without one, `main` of a program typed as parsed, else `Main.main`. */
	final ?entryPoint:String;

	/** Where the entry point is declared, for the error a missing one reports. */
	final ?entrySpan:Null<compiler.core.Source.SourceSpan>;

	/** Whether the program must have an entry point; true by default, false for a library. */
	final ?requireMain:Bool;

	/** The specializations the session made of generic code, which this typing adds to. */
	final ?specializations:GenericSpecializationRegistry;
	final ?syntaxResolutions:compiler.types.typing.SyntaxResolutions;

	/** The C ABI native layouts are computed for. */
	final ?nativeAbiTarget:String;

	/** The last build's typed declarations, which a warm build keeps while none changed (`ProgramTyper.declarationsKept`). */
	final ?keptTyped:compiler.types.TypedDeclarations;

	/** When `keptTyped` is assembled from restored unchanged modules (ADR 0025, F5.3), source paths of unkept modules. */
	final ?unkeptSources:Map<String, Bool>;

	/** With `unkeptSources`: the natives and each declaration's checks are made again for every module (`ProgramTyper.setupAgain`). */
	final ?setupAgain:Bool;

	/** Previous build's native declaration order, used to preserve order when `unkeptSources` merges fresh and kept natives. */
	final ?nativeOrder:Array<String>;

	/** Insertion indices in `keptTyped` for unkept modules when typing a lazily materialized `SemanticProgram` (ADR 0025, F5.3c). */
	final ?lazySlots:compiler.types.typing.ProgramTyper.LazyDeclarationSlots;

	/** What whole-program inference says of the functions (which are pure, which never return), read instead of inferred. */
	final ?facts:ProgramFacts;

	/** What a warm build keeps of the last one's typed bodies. */
	final ?retained:RetainedFromPrevious;

	/** What a warm build keeps of the last one's declarations. */
	final ?kept:KeptDeclarations;

	/** Type the bodies in reverse order: `CompileOptions.reverseTypingOrder`, which checks that typing is order-independent. */
	final ?reverseTypingOrder:Bool;

	/** The null-safety rules the program is checked against. */
	final ?nullSafety:Array<compiler.NullSafetyRule>;

	/** `CompileOptions.lambdaTrailingValues`. */
	final ?lambdaTrailingValues:Bool;

	/**
	 * Whether every member of an owner specialization is typed, as a live layout keeps every declared method
	 * (docs/design/LIVE_PRUNING.md), and not only those the program reaches (`SpecializationMembers`).
	 */
	final ?everyMember:Bool;

	/** The interface defaults to check in the interface's own terms (`ProgramTyper.checkDefaults`). */
	final ?defaults:Array<SelectedDefault>;

	/** Return the bodies typed for their errors alone (`TypingSession.keepChecked`), for the editor to index and lint to read. */
	final ?keepCheckedBodies:Bool;

	/** Keep the program whole when bodies fail, with their signatures standing for them (`TypingSession.standIn`). */
	final ?keepsFailedBodies:Bool;

	/** Return the lint facts by unit (`TypingSession.recordsUnitLintFacts`): a build that keeps a session keeps them with its modules. */
	final ?unitLintFacts:Bool;

	/** Whether the program's native type descriptors are written, as a build's are and an analysis's are not; true if not given. */
	final ?emitsDescriptors:Bool;

	/**
	 * The syntax errors of the modules typed as the parser repaired them (`ModuleState.syntaxRepairs`): the typing fails with them
	 * first, as with a failed body's, once the bodies are typed.
	 */
	final ?repairedSyntax:Array<compiler.core.Diagnostic>;

	/** Previous build's cached owner specialization by name, for per-method reuse when only some methods were invalidated. */
	final ?previousSpecialization:(name:String) -> Null<OwnerSpecialization>;

	/** Artifacts invalidated in this build, used to guard per-method reuse of partially invalidated owner specializations. */
	final ?invalidated:Map<String, Bool>;
}

/**
 * Typing of an analyzed program: the frontend's step (`FrontendCompilation`). A program is typed with its standard library,
 * which declares the built-in types' methods, so code outside the compiler types sources through `Compiler` or `Frontend`.
 */
class Typer {
	/** `semantic` typed as `request` asks. */
	public static function type(semantic:SemanticProgram, request:TypingRequest):MeasuredTypedProgram {
		var session = new compiler.types.typing.TypingSession(request.externals, request.specializations,
			request.nativeAbiTarget, null, request.syntaxResolutions);
		session.keepsFailedBodies = request.keepsFailedBodies == true;
		var typer = new ProgramTyper(BodyTyper.fromSession(session),
			request.reverseTypingOrder == true, request.nullSafety,
			request.lambdaTrailingValues == true, request.everyMember == true);
		typer.setupAgain = request.setupAgain == true;
		typer.leavesReachedBodies = request.leavesReachedBodies == true;
		typer.emitsDescriptors = request.emitsDescriptors != false;
		return typer.typeProgramMeasured(semantic,
			request.selected,
			request.requireMain != false, request.entryPoint, request.keptTyped, request.facts, request.retained,
			request.kept, request.entrySpan, request.defaults, request.keepCheckedBodies == true,
			request.unkeptSources, request.nativeOrder, request.lazySlots, request.previousSpecialization,
			request.invalidated, request.repairedSyntax, request.unitLintFacts == true);
	}
}
