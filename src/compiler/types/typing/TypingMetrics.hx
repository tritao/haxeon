package compiler.types.typing;

import compiler.core.AllocationMeter.PhaseAllocation;
import compiler.types.TypedAst.TypedProgram;

typedef TyperPhaseMetrics = {
	final allocationPhases:Array<PhaseAllocation>;
	final declarationMs:Float;
	final shapeConnectionMs:Float;
	final signatureTypingMs:Float;
	final setupMs:Float;
	final noReturnMs:Float;

	/** Enum, interface and class declarations (fields, signatures, native layouts); no bodies. */
	final metadataMs:Float;

	/** Source class method and initializer bodies. */
	final classBodiesMs:Float;

	/** Source top-level functions and static abstract methods. */
	final functionBodiesMs:Float;

	/** Generic owner specializations and generated helpers (equality, flags, codecs, adapters), drained to a fixed point. */
	final generatedMs:Float;

	final bodyTransitionMs:Float;
	final assemblyMs:Float;
	final finalizationMs:Float;
}

typedef MeasuredTypedProgram = {
	final program:TypedProgram;
	final metrics:TyperPhaseMetrics;
	final runtimeDependencies:Array<{
		var functionName:String;
		var target:String;
	}>;

	/** The structure shapes each freshly typed function opens (ADR 0040), by function name. */
	final openedStructures:Map<String, Map<String, Bool>>;

	/** The enum specializations each freshly typed function's typing made, by function name. */
	final enumSpecializations:Map<String, Map<String, Bool>>;

	/** The units this typing typed: function bodies, and field initializers (`Class.__init.x`). */
	final typedUnits:Map<String, Bool>;

	/**
	 * The anonymous types each unit this typing typed or registered met, by unit, each unit's ordered by name: what its module keeps
	 * for the builds that do not type it again (`ModuleState.structures`).
	 */
	final anonymousUnits:Map<String, Array<compiler.types.TypedAst.TypedAnonymous>>;

	/**
	 * The lint facts this typing recorded, by the unit that recorded each, when they are kept by unit
	 * (`TypingSession.recordsUnitLintFacts`); empty otherwise. Their modules keep them (`ModuleUnit.lintFacts`).
	 */
	final lintUnits:Map<String, Array<compiler.types.TypedAst.LintFact>>;

	/** The generic owner specializations of the program, typed or kept, that a next build may keep (`SessionState.ownerSpecializations`). */
	final ownerSpecializations:Array<RetainedFromPrevious.OwnerSpecialization>;

	/** The signatures of the unannotated functions whose bodies this typing typed, by key (`DeclarationTypeTable.typedSignatures`). */
	final inferredSignatures:Map<String, compiler.types.DeclarationTypes.InferredSignature>;

	/**
	 * The bodies typed for their errors alone that no code is made from, when the editor keeps them (`TypingSession.checkedBodies`).
	 */
	final checkedBodies:Array<CheckedBody>;

	/**
	 * What this typing recovered from, when `program` is whole all the same (`TypingSession.standIn`): the program fails with it, and
	 * an editor's analysis keeps the program.
	 */
	final ?failure:TypingFailure;
}

/**
 * A body typed for its errors alone, which the program does not keep, or a lambda written in one: an interface's default method,
 * typed in the interface's terms; a generic body, typed with its type parameters as themselves; an abstract's member nothing
 * calls; a function bound to a native. The editor indexes it and lint reads it, as it reads the program's bodies.
 */
typedef CheckedBody = {
	/** The declaration it is checked as (`Interface.method`, `Abstract.method`, a function's name), whose module it is written in. */
	final unit:String;

	/** The kind of the type `this` is an instance of: Interface in a default. */
	final ownerKind:compiler.types.Type.NominalKind;

	final typed:compiler.types.TypedAst.TypedFunction;
}
