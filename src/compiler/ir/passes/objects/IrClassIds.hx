package compiler.ir.passes.objects;

import compiler.ir.model.Ir;

/**
 * Dense class ids for the interface dispatch tables (docs/design/INTERFACE_VALUES.md).
 *
 * A build that keeps no running objects numbers its classes by name (`numberClasses`): its ids are a function of the program, so a warm
 * build's are a fresh build's. A live session's objects keep their type's id across a reload, so there the ids are its persistent state
 * (`assignClasses`):
 *
 * - a class that had an id keeps it, as long as the session lives;
 * - a class without one takes the next free id, in the order of the stable class identity (its name), never in declaration order or the order
 *   a map happens to iterate;
 * - the id of a removed class leaves a hole and is never reused within the session (`next` only grows).
 *
 * A live session's ids can therefore differ from a fresh build's; the check that a warm live build equals a fresh one starts the fresh build
 * from the same state (`Compiler.withClassIdsOf`).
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
		return {ids: ids, next: next, byName: previous == null};
	}

	/** The built-in classes, which are not objects of the program but are objects at run time and can implement interfaces. */
	public static final BUILTIN_CLASSES = ["String"];

	/**
	 * The ids of the classes among `objects` (the built-in ones and every object that is not a value), from the `previous` assignment.
	 * The result reads the state's own map, which nothing writes once made: a build that adds no class copies nothing, as every
	 * build pays this.
	 */
	public static function assignClasses(previous:Null<IrClassIdState>, objects:Array<IrObject>):IrClassIdState
		return previous != null && !addsClass(objects, previous) ? previous : assign(previous,
			BUILTIN_CLASSES.concat([for (object in objects) if (!object.isValue) object.name]));

	/**
	 * The ids of a build that keeps no running objects: the built-in classes and the classes among `objects` (not values), numbered by
	 * name. Last build's (`previous`) stay when they numbered the same classes so, which a body edit leaves alone: it then allocates
	 * nothing.
	 */
	public static function numberClasses(previous:Null<IrClassIdState>, objects:Array<IrObject>):IrClassIdState
		return previous != null && previous.byName && numbersExactly(objects, previous) ? previous : assign(null,
			BUILTIN_CLASSES.concat([for (object in objects) if (!object.isValue) object.name]));

	/** Whether `state` has an id for each class of `objects` and the built-in ones, and for no other. */
	static function numbersExactly(objects:Array<IrObject>, state:IrClassIdState):Bool {
		var count = 0;
		for (name in BUILTIN_CLASSES) {
			if (!state.ids.exists(name))
				return false;
			count++;
		}
		for (object in objects)
			if (!object.isValue) {
				if (!state.ids.exists(object.name))
					return false;
				count++;
			}
		return count == state.next;
	}

	static function addsClass(objects:Array<IrObject>, state:IrClassIdState):Bool {
		for (name in BUILTIN_CLASSES)
			if (!state.ids.exists(name))
				return true;
		for (object in objects)
			if (!object.isValue && !state.ids.exists(object.name))
				return true;
		return false;
	}
}
