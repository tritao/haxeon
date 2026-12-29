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

/** Generated types of the last build that kept code names (`RetainedFromPrevious`). */
typedef RetainedTypes = {
	final classes:Map<String, Bool>;
	final enums:Map<String, Bool>;
}

/**
	What unchanged code still takes from the previous typed program: the generated classes it refers to (generic owners and
	other classes no source declares), and the enum specializations it uses. The typer asks for these again when it types the
	program, so they are built from the current declarations and nothing else of the previous program is kept.
 **/
typedef RetainedFromPrevious = {
	/**
	 * The types of `declarations.genericOwnerAliases` whose alias is not restored: only code typed again lowered them
	 * (`compiler.compilation.LoweringFacts.releasedOwners`). Null for none.
	 */
	var ?releasedAliases:Null<Map<String, Bool>>;
	/** The last build's typed declarations, which the generated classes and enum specializations are taken from. */
	final declarations:compiler.types.TypedDeclarations;
	final classes:Map<String, Bool>;

	/** The enum specializations retained code uses. */
	final enums:Map<String, Bool>;

	/**
	 * In a build compilation units gave bodies, which hold more than it reaches: what the kept bodies typing reached since this was
	 * last asked take besides, or null for nothing. Null when `classes` and `enums` are all there is.
	 */
	final ?takenSince:Null<() -> Null<RetainedTypes>>;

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
