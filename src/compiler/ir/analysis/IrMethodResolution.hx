package compiler.ir.analysis;

import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrObject;
import compiler.ir.IrSymbol;

/**
 * Which function a method call reaches, answered once per program for every pass that asks.
 *
 * The passes that resolve a call on a class receiver (the optional-scalar flow, the scalar call ABI, the inliner) each used to walk
 * the base chain and the subclasses through string maps on every call, one of them without remembering the answer. This holds the
 * answers: each class's direct subclasses, and for a (class, method) pair whether every class that extends it runs the same
 * function. A method is found up the base chain in each class's own list (`find`), with no table of what a class inherits. A
 * table is kept on the index of the objects it answers for while they are the same (`IrProgramIndex`), whose maps it reads.
 */
class IrMethodResolution {
	final objects:Map<String, IrObject>;
	var objectsById:Null<SymbolMap<IrObject>> = null;
	var baseIds:Null<SymbolMap<SymbolId>> = null;
	final children:Map<String, Array<String>>;
	var childrenById:Null<SymbolMap<Array<SymbolId>>> = null;
	final uniform:Map<String, Map<String, String>> = [];
	final uniformById:SymbolMap<Map<Int, String>> = new SymbolMap();
	final subtree:Map<String, Array<String>> = [];

	/** Marks an answer of "no single function" in a memo, since a map cannot hold null for a missing key apart from absence. */
	static inline final NONE = "";

	/** The table for `program`'s objects: that of its index (`of`). */
	public static inline function ofProgram(program:compiler.ir.Ir.IrProgram):IrMethodResolution
		return of(compiler.ir.IrProgramIndex.of(program));

	/** The table for the objects `index` indexes, kept on it and made again when the objects are another table. */
	public static function of(index:compiler.ir.IrProgramIndex):IrMethodResolution {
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

	/**
	 * Materializes the `SymbolId` tables for large/cold batches before parallel workers read them; warm single-edit builds
	 * skip this O(|objects|) setup and fall back to string lookup on the few edited functions.
	 */
	public function materializeById(index:compiler.ir.IrProgramIndex):Void {
		if (objectsById != null)
			return;
		var byId = new SymbolMap<Array<SymbolId>>();
		for (parent => direct in children) {
			var ids:Array<SymbolId> = [for (child in direct) SymbolTable.intern(child)];
			byId.set(SymbolTable.intern(parent), ids);
		}
		objectsById = index.objectsById();
		baseIds = index.objectBaseIds();
		childrenById = byId;
	}

	/** The class named `name`, or null. */
	public function object(name:String):Null<IrObject>
		return objects.get(name);

	/** Fast `SymbolId` class lookup (zero string hashing when materialized). */
	public inline function objectById(id:SymbolId):Null<IrObject> {
		var byId = objectsById;
		return byId != null ? byId.get(id) : objects.get(id.name());
	}

	/** Fast `SymbolId` variant of `find` using pure integer map lookups up the base chain when materialized. */
	public function findById(typeId:SymbolId, method:String):Null<String> {
		var objMap = objectsById, baseMap = baseIds;
		if (objMap == null || baseMap == null)
			return find(typeId.name(), method);
		var current = typeId, depth = 0;
		while (!current.isNone() && depth++ <= 256) {
			var object = objMap.get(current);
			if (object == null)
				break;
			for (entry in object.methods)
				if (entry.name == method)
					return entry.functionName.name;
			var baseId = baseMap.get(current);
			if (baseId == null)
				break;
			current = baseId;
		}
		return null;
	}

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

	/** Fast `SymbolId` + `IrSymbol` variant of `uniqueImplementation` (zero string hashing when materialized). */
	public function uniqueImplementationById(typeId:SymbolId, methodSym:IrSymbol):Null<String> {
		var kidsMap = childrenById;
		if (kidsMap == null)
			return uniqueImplementation(typeId.name(), methodSym.name);
		var direct = kidsMap.get(typeId);
		if (direct == null || direct.length == 0)
			return findById(typeId, methodSym.name);
		var memo = uniformById.get(typeId);
		if (memo == null) {
			memo = [];
			uniformById.set(typeId, memo);
		}
		var known = memo.get(methodSym.id);
		if (known != null)
			return known == NONE ? null : known;
		var target = findById(typeId, methodSym.name);
		if (target != null)
			for (child in direct)
				if (uniqueImplementationById(child, methodSym) != target) {
					target = null;
					break;
				}
		memo.set(methodSym.id, target == null ? NONE : target);
		return target;
	}

	/** Thread-safe read-only `SymbolId` + `IrSymbol` variant of `uniqueImplementationReadOnly` (zero string hashing when materialized). */
	public function uniqueImplementationReadOnlyById(typeId:SymbolId, methodSym:IrSymbol):Null<String> {
		var kidsMap = childrenById;
		if (kidsMap == null)
			return uniqueImplementationReadOnly(typeId.name(), methodSym.name);
		var direct = kidsMap.get(typeId);
		if (direct == null || direct.length == 0)
			return findById(typeId, methodSym.name);
		var memo = uniformById.get(typeId);
		if (memo != null) {
			var known = memo.get(methodSym.id);
			if (known != null)
				return known == NONE ? null : known;
		}
		var target = findById(typeId, methodSym.name);
		if (target != null)
			for (child in direct)
				if (uniqueImplementationReadOnlyById(child, methodSym) != target)
					return null;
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
			// Most classes have no subclass, and a caller that readies every class's subtree asks about each of them.
			if (!children.exists(typeName)) {
				result = [typeName];
				subtree.set(typeName, result);
				return result;
			}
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

	/**
	 * Readies the subtree of every class that has a subclass, for workers that then read them (`subtreeReadOnly`): a class with
	 * none reads as not cached, which its readers take as the class alone, so readying it would only allocate.
	 */
	public function readySubtrees():Void
		for (parent in children.keys())
			subtreeOf(parent);

	/** Thread-safe read-only lookup of a pre-populated `subtreeOf(typeName)` entry; returns null if not cached. */
	public inline function subtreeReadOnly(typeName:String):Null<Array<String>>
		return subtree.get(typeName);

	/** Thread-safe read-only `SymbolId` variant of `subtreeSizeReadOnly` (zero string hashing when materialized; leaf fast path). */
	public function subtreeSizeReadOnlyById(typeId:SymbolId):Int {
		var kidsMap = childrenById;
		if (kidsMap == null)
			return subtreeSizeReadOnly(typeId.name());
		var direct = kidsMap.get(typeId);
		if (direct == null || direct.length == 0)
			return 1;
		var count = 0, pending = [typeId], visited = new SymbolMap<Bool>();
		while (pending.length > 0) {
			var id = pending.pop();
			if (id == null)
				break;
			if (visited.exists(id))
				continue;
			visited.set(id, true);
			count++;
			var kids = kidsMap.get(id);
			if (kids != null)
				for (child in kids)
					pending.push(child);
		}
		return count;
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
