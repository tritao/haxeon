package compiler.ir.passes.objects;

import compiler.ir.Ir;
import compiler.semantic.LambdaName;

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
 * What closures capture (`LambdaName.isCapture`) takes no id: nothing asks for its class, and a closure an edit adds then moves no
 * class's id. But the frame of an async function that waits is a future (`TypedTaskEnvironment`), which is asked for its class.
 * The classes the compiler makes of a declared one, as a specialization, are numbered after all declared classes, so one
 * an edit adds moves no declared class's.
 *
 * A live session's ids can therefore differ from a fresh build's; the check that a warm live build equals a fresh one starts the fresh build
 * from the same state (`Compiler.withClassIdsOf`).
 */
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
		return {ids: ids, next: next, ofProgram: false, parents: null, subtrees: null};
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
			BUILTIN_CLASSES.concat([for (object in objects) if (isClass(object)) object.name]));

	/**
	 * The ids of a build that keeps no running objects: the built-in classes and the classes among `objects` (not values) that
	 * `numbered` keeps, in preorder of the class tree, roots and the subclasses of each class by name. The classes under a class
	 * then have the ids after it, and those `numbered` keeps a range of their own, so a class test is a range test
	 * (docs/design/INTERFACE_VALUES.md). Last build's (`previous`) stay when they number the same classes of the same tree, which a
	 * body edit leaves alone: it then allocates nothing.
	 */
	public static function numberClasses(previous:Null<IrClassIdState>, objects:Array<IrObject>,
			numbered:(String) -> Bool):IrClassIdState {
		if (previous != null && sameProgram(previous, objects, numbered))
			return previous;
		var classes:Map<String, Bool> = [for (object in objects) if (isClass(object)) object.name => true],
			children:Map<String, Array<String>> = [],
			roots = BUILTIN_CLASSES.copy(),
			parents:Map<String, String> = [];
		for (object in objects)
			if (isClass(object)) {
				var base = object.base;
				parents.set(object.name, base ?? "");
				if (base == null || !classes.exists(base))
					roots.push(object.name);
				else {
					var list = children.get(base);
					if (list == null)
						children.set(base, list = []);
					list.push(object.name);
				}
			}
		var ids:Map<String, Int> = [], subtrees:Map<String, IrClassRange> = [], next = 0;
		function visit(name:String):Void {
			var first = next;
			if (BUILTIN_CLASSES.contains(name) || numbered(name))
				ids.set(name, next++);
			var list = children.get(name);
			if (list != null) {
				list.sort(byName);
				for (child in list)
					visit(child);
			}
			subtrees.set(name, {first: first, end: next});
		}
		roots.sort(byName);
		for (root in roots)
			visit(root);
		return {ids: ids, next: next, ofProgram: true, parents: parents, subtrees: subtrees};
	}

	/** Whether `object` can take an id: a class, and not what closures capture, unless it extends one (an async function's frame). */
	static inline function isClass(object:IrObject):Bool
		return !object.isValue && (object.base != null || !LambdaName.isCapture(object.name));

	/** By name, the compiler's own classes (`$`) after the declared ones. */
	static function byName(left:String, right:String):Int {
		var made = StringTools.startsWith(left, "$");
		return if (made != StringTools.startsWith(right, "$")) made ? 1 : -1 else left < right ? -1 : left > right
			? 1 : 0;
	}

	/**
	 * Whether `state` numbers the classes of `objects` that `numbered` keeps, and the built-in ones, from the same tree: every class has
	 * the base it had, and the same classes have ids. Allocates nothing.
	 */
	static function sameProgram(state:IrClassIdState, objects:Array<IrObject>, numbered:(String) -> Bool):Bool {
		var parents = state.parents;
		if (!state.ofProgram || parents == null)
			return false;
		var classes = 0, kept = BUILTIN_CLASSES.length;
		for (object in objects)
			if (isClass(object)) {
				classes++;
				if (parents.get(object.name) != (object.base ?? ""))
					return false;
				var hasId = state.ids.exists(object.name);
				if (numbered(object.name) != hasId)
					return false;
				if (hasId)
					kept++;
			}
		return classes == Lambda.count(parents) && kept == state.next;
	}

	static function addsClass(objects:Array<IrObject>, state:IrClassIdState):Bool {
		for (name in BUILTIN_CLASSES)
			if (!state.ids.exists(name))
				return true;
		for (object in objects)
			if (isClass(object) && !state.ids.exists(object.name))
				return true;
		return false;
	}
}
