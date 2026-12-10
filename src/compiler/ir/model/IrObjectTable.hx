package compiler.ir.model;

import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.ir.model.Ir;

/**
 * The objects of a program as the inliner and its passes look them up, by name or `SymbolId`, and the direct subclasses of each.
 *
 * While `consulted` is set, every name looked up is recorded in it. A function's inlined form depends on the objects its
 * inlining consulted and on nothing else about them, so a cached form stays valid exactly while those objects are unchanged;
 * recording what was consulted is what lets one new class leave every function that never looked at it alone.
 */
@:nullSafety(Strict)
class IrObjectTable {
	final objects:Map<String, IrObject>;
	final objectsById:Null<SymbolMap<IrObject>>;
	final children:Map<String, Array<String>>;
	final overlay:Null<Map<String, IrObject>>;

	/** Where the names looked up are recorded, or null to record nothing. */
	public var consulted:Null<Map<String, Bool>> = null;

	public function new(objects:Map<String, IrObject>, children:Map<String, Array<String>>,
			?overlay:Map<String, IrObject>, ?objectsById:SymbolMap<IrObject>) {
		this.objects = objects;
		this.children = children;
		this.overlay = overlay;
		this.objectsById = objectsById;
	}

	/** A table over `objects` alone, with an optional read-first `overlay`, for a pass tried by itself; no object has subclasses. */
	public static function of(objects:Map<String, IrObject>, ?overlay:Map<String, IrObject>,
			?objectsById:SymbolMap<IrObject>):IrObjectTable
		return new IrObjectTable(objects, [], overlay, objectsById);

	/** A table backed by `index` with both `String` and `SymbolId` fast lookups; no object has subclasses. */
	public static function ofIndex(index:IrProgramIndex, ?overlay:Map<String, IrObject>):IrObjectTable
		return new IrObjectTable(index.objectsByName(), [], overlay, index.objectsById());

	public function get(name:String):Null<IrObject> {
		if (consulted != null)
			consulted.set(name, true);
		if (overlay != null) {
			var found = overlay.get(name);
			if (found != null)
				return found;
		}
		return objects.get(name);
	}

	/** Fast `SymbolId` lookup (zero string hashing when `objectsById` is available and no `overlay`/`consulted` is active). */
	public inline function getById(id:SymbolId):Null<IrObject> {
		if (consulted != null)
			consulted.set(id.name(), true);
		var found:Null<IrObject> = overlay == null ? null : overlay.get(id.name());
		var byId = objectsById;
		return found != null ? found : (byId != null ? byId.get(id) : objects.get(id.name()));
	}

	/** The classes that extend `name` directly; what the answer is depends on `name`, so asking records it. */
	public function subclassesOf(name:String):Null<Array<String>> {
		if (consulted != null)
			consulted.set(name, true);
		return children.get(name);
	}
}
