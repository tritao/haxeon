package compiler.semantic;

/**
 * What whole-program inference says about the functions of a canonical program: which are pure, and which never return.
 *
 * `SemanticAssembly` keeps them up to date with each compile (`ProgramPurity`), because its invalidation compares them with the
 * answers cached bodies were typed against. The typer types the same program, over the same declarations, so it reads these instead of inferring again:
 * what it types against and what the next compile is compared with can only be the same answers.
 */
typedef ProgramFacts = {
	final pure:Map<String, Bool>;
	final noReturn:Map<String, Bool>;

	/**
	 * The inference the answers were found with, whose tables (what is overridden, the accessors, the enum constructors) the typer
	 * takes for the local functions and loop bodies it judges, as they are of the same declarations. Asked for while typing only,
	 * so a compile that keeps no session does not hold the inference past it.
	 */
	final inference:Null<() -> Null<compiler.types.analysis.PurityInference.PurityTables>>;
}
