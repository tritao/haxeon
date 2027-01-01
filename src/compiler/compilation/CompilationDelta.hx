package compiler.compilation;

/**
 * What differs between a build and the last one of its state, for the phases after semantic assembly: each finds it here rather
 * than deriving it again.
 */
class CompilationDelta {
	/**
	 * No declaration of the program changed (`SemanticAssemblyResult.declarationsFollowedAgain`), and no edit can have stopped the
	 * program reaching a library body (`wholeReach`): what a class declaration gives the program is what it gave.
	 */
	public final declarationsUnchanged:Bool;

	/** The program's units are the last build's (`ProgramUnits.of`, which sets it). */
	public var unitsUnchanged = false;

	public function new(declarationsUnchanged:Bool) {
		this.declarationsUnchanged = declarationsUnchanged;
	}
}
