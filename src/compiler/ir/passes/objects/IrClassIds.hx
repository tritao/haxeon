package compiler.ir.passes.objects;

/**
 * Dense class ids for the interface dispatch tables (docs/design/INTERFACE_VALUES.md). The ids are persistent state of a live session:
 *
 * - a class that had an id keeps it, as long as the session lives;
 * - a class without one takes the next free id, in the order of the stable class identity (its name), never in declaration order or the order
 *   a map happens to iterate;
 * - the id of a removed class leaves a hole and is never reused within the session (`next` only grows).
 *
 * A cold build starts from nothing: every class takes its id by name order. A live session's ids can differ from a fresh cold build's exactly
 * because the state carries them; the check that a warm build equals a cold one therefore starts the cold build from the same state
 * (`IrClassIds.assign` with the warm build's state), and a separate check compares a state-free cold build with another for determinism.
 */
@:nullSafety(Strict)
class IrClassIds {
	/** The ids of `classes` given the `previous` assignment (null for a cold build) and the next free id it had reached. */
	public static function assign(previous:Null<IrClassIdState>, classes:Array<String>):IrClassIdState {
		var fresh = [for (name in classes) if (previous == null || !previous.ids.exists(name)) name];
		// A build that adds no class keeps the state as it is: the session shares it, and nothing writes to it.
		if (previous != null && fresh.length == 0)
			return previous;
		var ids:Map<String, Int> = [], next = 0;
		if (previous != null) {
			next = previous.next;
			for (name => id in previous.ids)
				ids.set(name, id);
		}
		fresh.sort((left, right) -> left < right ? -1 : left > right ? 1 : 0);
		for (name in fresh) {
			ids.set(name, next);
			next++;
		}
		return {ids: ids, next: next};
	}

	/** The built-in classes, which are not objects of the program but are objects at run time and can implement interfaces. */
	public static final BUILTIN_CLASSES = ["String"];

	/**
	 * Gives `program` the ids of its classes (the built-in ones and every object that is not a value), from the session's
	 * `previous` assignment, and returns the assignment the session keeps for its next build. The program reads the state's own
	 * map, which nothing writes once made: a build that adds no class copies nothing, as every build pays this.
	 */
	public static function assignTo(program:compiler.ir.model.Ir.IrProgram,
			previous:Null<IrClassIdState>):IrClassIdState {
		var state = previous != null && !addsClass(program, previous) ? previous : assign(previous,
			BUILTIN_CLASSES.concat([for (object in program.objects) if (!object.isValue) object.name]));
		program.classIds = state.ids;
		return state;
	}

	static function addsClass(program:compiler.ir.model.Ir.IrProgram, state:IrClassIdState):Bool {
		for (name in BUILTIN_CLASSES)
			if (!state.ids.exists(name))
				return true;
		for (object in program.objects)
			if (!object.isValue && !state.ids.exists(object.name))
				return true;
		return false;
	}
}

/** The persistent class ids: every id handed out in the session (also those of removed classes) and the next free one. */
typedef IrClassIdState = {
	final ids:Map<String, Int>;
	final next:Int;
}
