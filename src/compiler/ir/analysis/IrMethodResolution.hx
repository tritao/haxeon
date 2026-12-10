package compiler.ir.analysis;

import compiler.ir.model.Ir.IrObject;

/**
 * Which function a method call reaches, answered once per program for every pass that asks.
 *
 * The passes that resolve a call on a class receiver (the optional-scalar flow, the scalar call ABI, the inliner) each used to walk
 * the base chain and the subclasses through string maps on every call, one of them without remembering the answer. This holds the
 * answers: each class's direct subclasses, and for a (class, method) pair whether every class that extends it runs the same
 * function. A method is found up the base chain in each class's own list (`find`), with no table of what a class inherits. A
 * table is kept on the index of the objects it answers for while they are the same (`IrProgramIndex`), whose maps it reads.
 */
@:nullSafety(Strict)
class IrMethodResolution {
	final objects:Map<String, IrObject>;
	final children:Map<String, Array<String>>;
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
		// Up the base chain, each class's own methods: the first entry of a name in a class wins, as the walks this replaced took the
		// first match. Nothing is copied, so asking about a class costs no table of what it inherits.
		var object = objects.get(typeName), depth = 0;
		while (object != null && depth++ <= 256) {
			for (entry in object.methods)
				if (entry.name == method)
					return entry.functionName.name;
			var base = object.base;
			object = base == null ? null : objects.get(Std.string(base));
		}
		return null;
	}

	/**
	 * The function every class that is `typeName` or extends it runs for `method`, or null when they differ or one has none.
	 * Answered for a class by its direct subclasses' answers, so each pair is worked out once.
	 */
	public function uniqueImplementation(typeName:String, method:String):Null<String> {
		// A class nothing extends runs what it finds: no memo, which a run asking about every leaf class would fill.
		var direct = children.get(typeName);
		if (direct == null || direct.length == 0)
			return find(typeName, method);
		var memo = uniform.get(typeName);
		if (memo == null) {
			memo = [];
			uniform.set(typeName, memo);
		}
		var known = memo.get(method);
		if (known != null)
			return known == NONE ? null : known;
		var target = find(typeName, method);
		if (target != null)
			for (child in direct)
				if (uniqueImplementation(child, method) != target) {
					target = null;
					break;
				}
		memo.set(method, target == null ? NONE : target);
		return target;
	}

	/**
	 * Thread-safe read-only variant of `uniqueImplementation`: reads `uniform` if already cached, otherwise computes
	 * recursively without mutating any map. Safe to call concurrently from parallel IR passes.
	 */
	public function uniqueImplementationReadOnly(typeName:String, method:String):Null<String> {
		var direct = children.get(typeName);
		if (direct == null || direct.length == 0)
			return find(typeName, method);
		var memo = uniform.get(typeName);
		if (memo != null) {
			var known = memo.get(method);
			if (known != null)
				return known == NONE ? null : known;
		}
		var target = find(typeName, method);
		if (target != null)
			for (child in direct)
				if (uniqueImplementationReadOnly(child, method) != target)
					return null;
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

	/** Thread-safe read-only subtree size: reads `subtree` if cached, otherwise counts without mutating any map. */
	public function subtreeSizeReadOnly(typeName:String):Int {
		var cached = subtree.get(typeName);
		if (cached != null)
			return cached.length;
		var count = 0, pending = [typeName], visited:Map<String, Bool> = [];
		while (pending.length > 0) {
			var name = pending.pop();
			if (name == null)
				break;
			if (visited.exists(name))
				continue;
			visited.set(name, true);
			count++;
			var direct = children.get(name);
			if (direct != null)
				for (child in direct)
					pending.push(child);
		}
		return count;
	}
}
