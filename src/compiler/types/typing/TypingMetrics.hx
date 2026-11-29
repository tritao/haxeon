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

	/** The key path literals each freshly typed function uses, by function name. */
	final keyPathUses:Map<String, Map<String, Bool>>;

	/** The units this typing typed: function bodies, and field initializers (`Class.__init.x`). */
	final typedUnits:Map<String, Bool>;

	/**
	 * The anonymous types each unit this typing typed or registered met, by unit, each unit's ordered by name: what its module keeps
	 * for the builds that do not type it again (`ModuleState.structures`).
	 */
	final anonymousUnits:Map<String, Array<compiler.types.TypedAst.TypedAnonymous>>;

	/** The generic owner specializations of the program, typed or kept, that a next build may keep (`SessionState.ownerSpecializations`). */
	final ownerSpecializations:Array<RetainedFromPrevious.OwnerSpecialization>;

	/** The signatures of the unannotated functions whose bodies this typing typed, by key (`DeclarationTypeTable.typedSignatures`). */
	final inferredSignatures:Map<String, compiler.types.DeclarationTypes.InferredSignature>;

	/**
	 * The default methods of interfaces, typed in the interfaces' own terms for the editor alone
	 * (`ProgramTyper.typeDefaultsForEditor`): no code is made from them.
	 */
	final defaultBodies:Array<DefaultBody>;
}

/** A default method of an interface, or a lambda written in one, typed in the interface's terms for the editor. */
typedef DefaultBody = {
	/** The interface. */
	final owner:String;

	final typed:compiler.types.TypedAst.TypedFunction;
}
