package compiler.types.typing;

import compiler.types.Type.CompilerType;

/** Records structural types discovered while bodies are typed. */
@:nullSafety(Strict)
class AnonymousTypeRegistry {
	final session:TypingSession;

	public function new(session:TypingSession)
		this.session = session;

	/**
	 * Registers the structures `type` reaches with the program, and attributes them to the unit being typed. A shared unit's types
	 * wait for its merge, so one typed for its errors alone and dropped adds none (`TypingSession.beginDroppedUnit`). A type that names a type
	 * parameter is registered by the elaboration pass, for each type it stands for (`TypingSession.deferParameterUse`).
	 */
	public function register(type:CompilerType):Void {
		if (session.deferParameterUse(type, false))
			return;
		var uses = ProgramTypeUses.structuresOf(session, type);
		if (uses == null)
			return;
		var structures = uses.structures;
		if (structures != null)
			for (structure in structures)
				session.recordAnonymousUse(structure.name, structure.fields);
		var output = session.output;
		if (output.shared)
			output.deferStructures(uses);
		else
			uses.registerStructures(session);
	}
}
