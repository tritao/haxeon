package compiler.types.typing;

import compiler.types.TypedAst.TypedClass;

/**
 * A generic owner's specialization as the unit a build typed it as (`TypingSession.typeOwnerSpecialization`): the class, and what
 * typing it produced besides (`TypingOutput`: the helpers, owners and enums it asked for, its lambdas, the structures it met). A
 * build that keeps it merges that output again instead of typing the class (`TypingSession.keepOwnerSpecialization`), and registers
 * it as it was registered (`TypedProgramAssembler.registerSpecialization`); one without an output is typed again.
 */
typedef OwnerSpecialization = {
	final typed:TypedClass;
	final output:Null<TypingOutput>;
	final ?methodOutputs:Null<Array<{name:String, output:TypingOutput}>>;

	/** What registering it gave the program, which a build that keeps it registers again as it is; null to register it afresh. */
	final ?registration:Null<TypedProgramAssembler.SpecializationRegistration>;
}

/**
	What unchanged code still takes from the previous typed program: the generated classes it refers to (generic owners and
	other classes no source declares), and the enum specializations it uses. The typer asks for these again when it types the
	program, so they are built from the current declarations and nothing else of the previous program is kept.
**/
typedef RetainedFromPrevious = {
	/** The last build's typed declarations, which the generated classes and enum specializations are taken from. */
	final declarations:compiler.types.TypedDeclarations;
	final classes:Map<String, Bool>;

	/** The enum specializations retained code uses. */
	final enums:Map<String, Bool>;

	/**
	 * The generated helpers the build keeps without typing them again, by name: not selected or invalidated, nor made for an origin
	 * that is. One the build asks for again from the same origin is the last build's (`TypingSession.keptHelper`), as a unit that read
	 * nothing that changed.
	 */
	final helpers:Map<String, compiler.types.TypedAst.TypedFunction>;

	/**
	 * The generic owner specializations of the previous program that nothing they read changed since, by name: one the build asks
	 * for again is the last build's (`SessionState.ownerSpecializations`).
	 */
	final specializations:Map<String, OwnerSpecialization>;
}
