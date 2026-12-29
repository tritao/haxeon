package compiler.ir;

import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;

/**
 * The objects of a program as the inliner and its passes look them up, by name or `SymbolId`, and the direct subclasses of each.
 *
 * While `consulted` is set, every name looked up is recorded in it. A function's inlined form depends on the objects its
 * inlining consulted and on nothing else about them, so a cached form stays valid exactly while those objects are unchanged;
 * recording what was consulted is what lets one new class leave every function that never looked at it alone.
 */
class IrObjectTable {
	final objects:Null<Map<String, IrObject>>;
	final objectsById:Null<SymbolMap<IrObject>>;
	final children:Map<String, Array<String>>;
	final overlay:Null<SymbolMap<IrObject>>;

	/** Where the names looked up are recorded, or null to record nothing. */
	public var consulted:Null<Map<String, Bool>> = null;

	public function new(objects:Null<Map<String, IrObject>>, children:Map<String, Array<String>>,
			?overlay:SymbolMap<IrObject>, ?objectsById:SymbolMap<IrObject>) {
		this.objects = objects;
		this.children = children;
		this.overlay = overlay;
		this.objectsById = objectsById;
	}

	/** A table over `objects` alone, with an optional read-first `overlay`, for a pass tried by itself; no object has subclasses. */
	public static function of(objects:Map<String, IrObject>, ?overlay:SymbolMap<IrObject>,
			?objectsById:SymbolMap<IrObject>):IrObjectTable
		return new IrObjectTable(objects, [], overlay, objectsById);

	/** A table backed solely by `objectsById`, with an optional read-first `overlay`; no object has subclasses. */
	public static function ofSymbolMap(objectsById:SymbolMap<IrObject>, ?overlay:SymbolMap<IrObject>):IrObjectTable
		return new IrObjectTable(null, [], overlay, objectsById);

	/** A table backed by `index` with both `String` and `SymbolId` fast lookups; no object has subclasses. */
	public static function ofIndex(index:IrProgramIndex, ?overlay:SymbolMap<IrObject>):IrObjectTable
		return new IrObjectTable(index.objectsByName(), [], overlay, index.objectsById());

	public function get(name:String):Null<IrObject> {
		if (consulted != null)
			consulted.set(name, true);
		var ov = overlay;
		if (ov != null) {
			var id = SymbolTable.known(name);
			if (!id.isNone()) {
				var found = ov.get(id);
				if (found != null)
					return found;
			}
		}
		var byName = objects;
		if (byName != null)
			return byName.get(name);
		var byId = objectsById;
		if (byId != null) {
			var id = SymbolTable.known(name);
			return id.isNone() ? null : byId.get(id);
		}
		return null;
	}

	/** Fast `SymbolId` lookup (zero string hashing when `objectsById` is available and no `consulted` is active). */
	public inline function getById(id:SymbolId):Null<IrObject> {
		if (consulted != null)
			consulted.set(id.name(), true);
		var ov = overlay;
		var found:Null<IrObject> = ov == null ? null : ov.get(id);
		if (found != null)
			return found;
		var byId = objectsById;
		if (byId != null)
			return byId.get(id);
		var byName = objects;
		return byName == null ? null : byName.get(id.name());
	}

	/**
	 * Whether the function `functionName` takes an `object` as its receiver: its constructor or one of its methods. A method names
	 * its function by the name's one symbol (`IrSymbol`), so a name no symbol has is no method's.
	 */
	public static function hasReceiver(object:IrObject, functionName:String):Bool {
		var owner = object.name;
		if (functionName.byteLength() == owner.byteLength() + 4 && StringTools.startsWith(functionName, owner)
			&& StringTools.endsWith(functionName, ".new"))
			return true;
		var symbol = IrSymbol.known(functionName);
		if (symbol == null)
			return false;
		for (method in object.methods)
			if (method.functionName == symbol)
				return true;
		return false;
	}

	/**
	 * The names that `before` answers with another object than this table does (`IrObjectTools.sameShape`): every lookup recorded in
	 * `consulted` that named none of them reads now what it read then. Null where the two cannot be compared by name alone: a
	 * table with an overlay, with subclasses, or without its objects by their names' numbers.
	 */
	public function changedSince(before:IrObjectTable):Null<SymbolMap<Bool>> {
		var now = objectsById, was = before.objectsById;
		if (now == null || was == null || overlay != null || before.overlay != null || children.keys().hasNext()
			|| before.children.keys().hasNext())
			return null;
		var changed = new SymbolMap<Bool>();
		if (now == was)
			return changed;
		for (entry in now.keyValueIterator()) {
			var old = was.get(entry.key);
			if (old != entry.value && (old == null || !IrObjectTools.sameShape(old, entry.value)))
				changed.set(entry.key, true);
		}
		for (id in was.keys())
			if (!now.exists(id))
				changed.set(id, true);
		return changed;
	}

	/** The classes that extend `name` directly; what the answer is depends on `name`, so asking records it. */
	public function subclassesOf(name:String):Null<Array<String>> {
		if (consulted != null)
			consulted.set(name, true);
		return children.get(name);
	}
}
