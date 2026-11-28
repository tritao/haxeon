package compiler.ir.analysis;

import compiler.ir.model.Ir.IrObject;

/**
 * Which function a method call reaches, answered once per program for every pass that asks.
 *
 * The passes that resolve a call on a class receiver (the optional-scalar flow, the scalar call ABI, the inliner) each used to walk
 * the base chain and the subclasses through string maps on every call, one of them without remembering the answer. This holds the
 * answers: each class's methods with its bases resolved, its direct subclasses, and for a (class, method) pair whether every class
 * that extends it runs the same function. A table is kept on the index of the objects it answers for while they are the same
 * (`IrProgramIndex`), whose maps it reads, kept on it.
 */
@:nullSafety(Strict)
class IrMethodResolution {
	final objects:Map<String, IrObject>;
	final children:Map<String, Array<String>>;
	final tables:Map<String, Map<String, String>> = [];
	final uniform:Map<String, Map<String, String>> = [];
	final subtree:Map<String, Array<String>> = [];

	/** Marks an answer of "no single function" in a memo, since a map cannot hold null for a missing key apart from absence. */
	static inline final NONE = "";

	/** The table for `program`'s objects: that of its index (`of`). */
	public static inline function ofProgram(program:compiler.ir.model.Ir.IrProgram):IrMethodResolution
		return of(compiler.ir.model.IrProgramIndex.of(program));

	/** The table for the objects `index` indexes, kept on it and made again when the objects are another table. */
	public static function of(index:compiler.ir.model.IrProgramIndex):IrMethodResolution {
		var table = index.methodResolution, objects = index.objectsByName();
		if (table == null || table.objects != objects) {
			table = new IrMethodResolution(objects, index.subclasses());
			index.methodResolution = table;
		}
		return table;
	}

	function new(objects:Map<String, IrObject>, children:Map<String, Array<String>>) {
		this.objects = objects;
		this.children = children;
	}

	/** The class named `name`, or null. */
	public function object(name:String):Null<IrObject>
		return objects.get(name);

	/** The function `typeName` runs for `method`, looking through its bases; null when there is none or the class is unknown. */
	public function find(typeName:String, method:String):Null<String> {
		var table = methodsOf(typeName, 0);
		if (table == null)
			return null;
		var found = table.get(method);
		return found == null ? null : found;
	}

	/**
	 * The function every class that is `typeName` or extends it runs for `method`, or null when they differ or one has none.
	 * Answered for a class by its direct subclasses' answers, so each pair is worked out once.
	 */
	public function uniqueImplementation(typeName:String, method:String):Null<String> {
		var memo = uniform.get(typeName);
		if (memo == null) {
			memo = [];
			uniform.set(typeName, memo);
		}
		var known = memo.get(method);
		if (known != null)
			return known == NONE ? null : known;
		var target = find(typeName, method);
		if (target != null) {
			var direct = children.get(typeName);
			if (direct != null)
				for (child in direct)
					if (uniqueImplementation(child, method) != target) {
						target = null;
						break;
					}
		}
		memo.set(method, target == null ? NONE : target);
		return target;
	}

	/** `typeName` and every class that extends it, so a caller that records what it looked at can record them all. */
	public function subtreeOf(typeName:String):Array<String> {
		var result = subtree.get(typeName);
		if (result == null) {
			result = [];
			var pending = [typeName], visited:Map<String, Bool> = [];
			while (pending.length > 0) {
				var name = pending.pop();
				if (name == null)
					break;
				if (visited.exists(name))
					continue;
				visited.set(name, true);
				result.push(name);
				var direct = children.get(name);
				if (direct != null)
					for (child in direct)
						pending.push(child);
			}
			subtree.set(typeName, result);
		}
		return result;
	}

	function methodsOf(typeName:String, depth:Int):Null<Map<String, String>> {
		var table = tables.get(typeName);
		if (table != null)
			return table;
		var object = objects.get(typeName);
		if (object == null || depth > 256)
			return null;
		table = [];
		if (object.base != null) {
			var inherited = methodsOf(Std.string(object.base), depth + 1);
			if (inherited != null)
				for (name => target in inherited)
					table.set(name, target);
		}
		// The first entry of a name wins, as the walks this replaces took the first match in a class's list.
		var own:Map<String, Bool> = [];
		for (entry in object.methods)
			if (!own.exists(entry.name)) {
				own.set(entry.name, true);
				table.set(entry.name, entry.functionName.name);
			}
		tables.set(typeName, table);
		return table;
	}
}
