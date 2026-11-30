package compiler.types.typing;

import compiler.types.Type.CompilerType;

/** Records structural types discovered while bodies are typed. */
class AnonymousTypeRegistry {
	final session:TypingSession;

	public function new(session:TypingSession)
		this.session = session;

	/**
	 * Registers the structures `type` reaches with the program, and attributes them to the unit being typed. A unit typed to be
	 * checked and dropped adds no type to the program, and a shared unit's types wait for its merge.
	 */
	public function register(type:CompilerType):Void {
		var representation = session.currentContext.localTypeRepresentation;
		if (representation != null)
			type = representation(type);
		var uses = ProgramTypeUses.structuresOf(session, type);
		if (uses == null)
			return;
		var structures = uses.structures;
		if (structures != null)
			for (structure in structures)
				session.recordAnonymousUse(structure.name, structure.fields);
		var output = session.output;
		if (output.checkOnly)
			return;
		if (output.shared)
			output.deferStructures(uses);
		else
			uses.registerStructures(session);
	}
}
