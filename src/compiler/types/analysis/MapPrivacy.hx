package compiler.types.analysis;

import compiler.core.Source.SourceSpan;

/**
 * Which local maps of a function nothing else can reach, and where the analysis saw each of them used as a map operand.
 *
 * The second half is a check on the typer, not an input to it: the analysis resolved every use of a private map to
 * its declaration by its own scoping, and the typer resolves them again by its own. A use the typer meets that the
 * analysis did not classify means the two disagree, and a map treated as private then could be reachable after all.
 */
class MapPrivacy {
	public static final none = new MapPrivacy([], []);

	final privateDeclarations:Map<Int, Bool>;

	/** By `useKey`. */
	final operandUses:Map<String, Bool>;

	public function new(privateDeclarations:Map<Int, Bool>, operandUses:Map<String, Bool>) {
		this.privateDeclarations = privateDeclarations;
		this.operandUses = operandUses;
	}

	/** Whether the declaration with identity `declaration` (`BindingWalker`) is a map only this function can reach. */
	public function isPrivate(declaration:Int):Bool
		return privateDeclarations.exists(declaration);

	/** Whether the analysis classified the use of `name` at `span` as a map operand. */
	public function isOperandUse(name:String, span:SourceSpan):Bool
		return operandUses.exists(useKey(name, span.start));

	/** A use of `name` at offset `position`: several names can be used at one position. */
	public static inline function useKey(name:String, position:Int):String
		return name + "@" + position;
}
