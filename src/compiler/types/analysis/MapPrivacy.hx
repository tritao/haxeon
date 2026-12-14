package compiler.types.analysis;

/**
 * Which local maps of a function nothing else can reach, and where the analysis saw each of them used as a map operand.
 *
 * The second half is a check on the typer, not an input to it: the analysis resolved every use of a private map to
 * its declaration by its own scoping, and the typer resolves them again by its own. A use the typer meets that the
 * analysis did not classify means the two disagree, and a map treated as private then could be reachable after all.
 */
@:nullSafety(Strict)
class MapPrivacy {
	public static final none = new MapPrivacy([]);

	/** Each private map's declaration identity (`BindingWalker`), to the positions of its uses as a map operand. */
	final operandUses:Map<Int, Array<Int>>;

	public function new(operandUses:Map<Int, Array<Int>>) {
		this.operandUses = operandUses;
	}

	/** Whether the declaration with identity `declaration` is a map only this function can reach. */
	public function isPrivate(declaration:Int):Bool
		return operandUses.exists(declaration);

	/** Whether the analysis classified the use of private map `declaration` at offset `position` as a map operand. */
	public function isOperandUse(declaration:Int, position:Int):Bool {
		var uses = operandUses.get(declaration);
		return uses != null && uses.contains(position);
	}
}
