package compiler.types.analysis;

import compiler.types.TypedAst.TypedLocal;

/** How a place is reached from the one above it, or what a root place is (`FlowPlace`). */
enum FlowStep {
	/** A binding's own value: the fact that narrows the local's type. Not an expression path. */
	BindingValue(local:TypedLocal);

	/** A local as the root of an expression path. */
	LocalRoot(local:TypedLocal);

	/** A capture, by the lambda environment's field, as the root of an expression path. */
	CapturedRoot(field:String);

	/** A class's statics, by the class: each static field is a `Field` below it. */
	StaticRoot(owner:String);

	Field(name:String);
	ArrayEntry(index:Int);

	/** The element at the index held by the place `index`. */
	ArrayEntryAt(index:FlowPlace);

	MapEntry(key:FlowMapKey);

	/** What the `async` slot this is below holds (`AsyncSlot`): the value of a source local, not an element others can reach. */
	SlotValue;
}

/** The key of a map entry flow facts can name: a place, or a constant. */
enum FlowMapKey {
	KeyPlace(place:FlowPlace);
	KeyString(value:String);
	KeyInt(value:Int);
}

/**
 * Something flow facts are about: a binding's value, or a place an expression reads (a local, a capture, a static, and the
 * fields and entries below them). Places are interned per function (`FlowPlaces`), so a fact found by its place is found by
 * identity, and what an invalidation forgets is decided by walking places rather than by matching their spelling.
 */
final class FlowPlace {
	public final parent:Null<FlowPlace>;
	public final step:FlowStep;

	/** Whether some branch recorded a fact here with more than one type (`FlowFacts.views`), so that others need not look. */
	public var hasViews:Bool = false;

	/**
	 * Whether some branch recorded what the entry this is holds, a type a test proved or null, rather than only that there is
	 * one: another value stored there falsifies that (`FlowRegion.StoredEntry`).
	 */
	public var knowsEntryValue:Bool = false;

	var fields:Null<Map<String, FlowPlace>> = null;
	var arrayEntries:Null<Map<Int, FlowPlace>> = null;
	var indexedEntries:Null<Map<FlowPlace, FlowPlace>> = null;
	var slot:Null<FlowPlace> = null;
	var placeEntries:Null<Map<FlowPlace, FlowPlace>> = null;
	var stringEntries:Null<Map<String, FlowPlace>> = null;
	var intEntries:Null<Map<Int, FlowPlace>> = null;

	public function new(parent:Null<FlowPlace>, step:FlowStep) {
		this.parent = parent;
		this.step = step;
	}

	/** Whether this is a binding's own value rather than a place an expression reads. */
	public function isBinding():Bool
		return step.match(BindingValue(_));

	/** The binding a `BindingValue` place is the value of. */
	public function bindingLocal():Null<TypedLocal>
		return switch step {
			case BindingValue(local): local;
			default: null;
		};

	/** The place below this one through field `name`; with `create` false, null when none was made. */
	public function field(name:String, create:Bool):Null<FlowPlace> {
		var table = fields;
		if (table == null) {
			if (!create)
				return null;
			table = fields = [];
		}
		var found = table.get(name);
		if (found == null && create)
			table.set(name, found = new FlowPlace(this, Field(name)));
		return found;
	}

	public function arrayEntry(index:Int, create:Bool):Null<FlowPlace> {
		var table = arrayEntries;
		if (table == null) {
			if (!create)
				return null;
			table = arrayEntries = [];
		}
		var found = table.get(index);
		if (found == null && create)
			table.set(index, found = new FlowPlace(this, ArrayEntry(index)));
		return found;
	}

	/** The element at the index the place `index` holds; with `create` false, null when none was made. */
	public function arrayEntryAt(index:FlowPlace, create:Bool):Null<FlowPlace> {
		var table = indexedEntries;
		if (table == null) {
			if (!create)
				return null;
			table = indexedEntries = [];
		}
		var found = table.get(index);
		if (found == null && create)
			table.set(index, found = new FlowPlace(this, ArrayEntryAt(index)));
		return found;
	}

	/** What this `async` slot holds; with `create` false, null when no fact named it. */
	public function slotValue(create:Bool):Null<FlowPlace> {
		if (slot == null && create)
			slot = new FlowPlace(this, SlotValue);
		return slot;
	}

	/** The entry of this map at `key`; with `create` false, null when none was made. */
	public function mapEntry(key:FlowMapKey, create:Bool):Null<FlowPlace> {
		switch key {
			case KeyPlace(place):
				var table = placeEntries;
				if (table == null) {
					if (!create)
						return null;
					table = placeEntries = [];
				}
				var found = table.get(place);
				if (found == null && create)
					table.set(place, found = new FlowPlace(this, MapEntry(key)));
				return found;
			case KeyString(value):
				var table = stringEntries;
				if (table == null) {
					if (!create)
						return null;
					table = stringEntries = [];
				}
				var found = table.get(value);
				if (found == null && create)
					table.set(value, found = new FlowPlace(this, MapEntry(key)));
				return found;
			case KeyInt(value):
				var table = intEntries;
				if (table == null) {
					if (!create)
						return null;
					table = intEntries = [];
				}
				var found = table.get(value);
				if (found == null && create)
					table.set(value, found = new FlowPlace(this, MapEntry(key)));
				return found;
		}
	}

	/** The place whose value picks the entry this is, or null where a constant does, or it is no entry. */
	public function keyPlace():Null<FlowPlace>
		return switch step {
			case ArrayEntryAt(index): index;
			case MapEntry(KeyPlace(key)): key;
			default: null;
		};

	/** Whether `test` holds for this place or one read on the way to it, the keys of the entries on the way included. */
	public function passes(test:(FlowPlace) -> Bool):Bool {
		var current:Null<FlowPlace> = this;
		while (current != null) {
			if (test(current))
				return true;
			var key = current.keyPlace();
			if (key != null && key.passes(test))
				return true;
			current = current.parent;
		}
		return false;
	}

	/** Whether reaching this place reads `place`, or is it: storing there changes which value this one is. */
	public function reads(place:FlowPlace):Bool {
		if (place.isBinding())
			return this == place;
		var current:Null<FlowPlace> = this;
		while (current != null) {
			if (current == place)
				return true;
			var key = current.keyPlace();
			if (key != null && key.reads(place))
				return true;
			current = current.parent;
		}
		return false;
	}

	/** Whether reaching this place reads `local`: as its root, or as the root of an entry's key on the way. */
	public function mentions(local:TypedLocal):Bool {
		var current:Null<FlowPlace> = this;
		while (current != null) {
			switch current.step {
				case LocalRoot(root) if (root == local):
					return true;
				default:
			}
			var key = current.keyPlace();
			if (key != null && key.mentions(local))
				return true;
			current = current.parent;
		}
		return false;
	}

	/** Whether reaching this place reads a field `name` of some object, a key's included. */
	public function readsField(name:String):Bool {
		var current:Null<FlowPlace> = this;
		while (current != null) {
			switch current.step {
				case Field(field) if (field == name):
					return true;
				default:
			}
			var key = current.keyPlace();
			if (key != null && key.readsField(name))
				return true;
			current = current.parent;
		}
		return false;
	}
}

/** The places of one function's flow facts, interned so a place is one object however often it is named. */
final class FlowPlaces {
	// Most functions name few places, so each table is made with its first place.
	var bindings:Null<Map<TypedLocal, FlowPlace>> = null;
	var locals:Null<Map<TypedLocal, FlowPlace>> = null;
	var captured:Null<Map<String, FlowPlace>> = null;
	var statics:Null<Map<String, FlowPlace>> = null;

	/** In the lambda that runs the states of an `async` body: what is known where each begins. */
	public var asyncFacts:Null<AsyncFacts> = null;

	public function new() {}

	/** Forgets every place, for another function's. */
	public function reset():Void {
		clear(bindings);
		clear(locals);
		captured = null;
		statics = null;
		asyncFacts = null;
	}

	static inline function clear(table:Null<Map<TypedLocal, FlowPlace>>):Void
		if (table != null && !compiler.core.Maps.isEmpty(table))
			table.clear();

	/** Whether `slot` is a local of the `async` body whose states this function runs, which no closure writes. */
	public function ownsSlot(slot:TypedLocal):Bool {
		var written = slot.asyncSlot, facts = asyncFacts;
		return written != null && facts != null && written.plan == facts.plan && !written.closureWritten;
	}

	/**
	 * The value of the binding of `local`, which flow facts narrow the local's type by; with `create` false, null when none was
	 * made, as for a local no fact was ever about.
	 */
	public function binding(local:TypedLocal, create:Bool):Null<FlowPlace> {
		var table = bindings;
		if (table == null) {
			if (!create)
				return null;
			table = bindings = [];
		}
		var found = table.get(local);
		if (found == null && create)
			table.set(local, found = new FlowPlace(null, BindingValue(local)));
		return found;
	}

	/** `local` as the root of a path; with `create` false, null when none was made. */
	public function local(local:TypedLocal, create:Bool):Null<FlowPlace> {
		var table = locals;
		if (table == null) {
			if (!create)
				return null;
			table = locals = [];
		}
		var found = table.get(local);
		if (found == null && create)
			table.set(local, found = new FlowPlace(null, LocalRoot(local)));
		return found;
	}

	public function capture(field:String, create:Bool):Null<FlowPlace> {
		var table = captured;
		if (table == null) {
			if (!create)
				return null;
			table = captured = [];
		}
		var found = table.get(field);
		if (found == null && create)
			table.set(field, found = new FlowPlace(null, CapturedRoot(field)));
		return found;
	}

	/** Static field `name` of class `owner`. */
	public function staticField(owner:String, name:String, create:Bool):Null<FlowPlace> {
		var table = statics;
		if (table == null) {
			if (!create)
				return null;
			table = statics = [];
		}
		var root = table.get(owner);
		if (root == null) {
			if (!create)
				return null;
			table.set(owner, root = new FlowPlace(null, StaticRoot(owner)));
		}
		return root.field(name, create);
	}
}

/** Which expression places a wholesale invalidation forgets (`FlowFacts.invalidateRegion`): those whose reading reads one of these. */
enum FlowRegion {
	/** Every expression place: what a call may change. */
	Expressions;

	/** Every map entry. */
	MapEntries;

	/** Every array entry. */
	ArrayEntries;

	/** Every entry of one map. */
	EntriesOf(map:FlowPlace);

	/**
	 * What a store of a map entry replaces: every place read through an entry it may be, which is one of any map, as two may be
	 * the same; and what is known of the value of such an entry (`FlowPlace.knowsEntryValue`), but not that there is one, as
	 * there still is. `nullable` maps hold null too, so there it is not known to be a value. `entry` is null where the
	 * stored one has no place.
	 */
	StoredEntry(entry:Null<FlowPlace>, nullable:Bool);
}

/** What a `FlowRegion` covers. */
final class FlowRegions {
	public static function same(a:FlowRegion, b:FlowRegion):Bool
		return switch [a, b] {
			case [Expressions, Expressions], [MapEntries, MapEntries], [ArrayEntries, ArrayEntries]: true;
			case [EntriesOf(left), EntriesOf(right)]: left == right;
			case [StoredEntry(left, leftNullable), StoredEntry(right, rightNullable)]:
				left == right && leftNullable == rightNullable;
			default: false;
		};

	/** Whether `region` covers `place`. */
	public static function contains(region:FlowRegion, place:FlowPlace):Bool {
		if (place.isBinding())
			return false;
		return switch region {
			case Expressions: true;
			case MapEntries: place.passes(isMapEntry);
			case ArrayEntries: place.passes(isArrayEntry);
			case EntriesOf(map): place.passes(read -> read.parent == map && isMapEntry(read));
			case StoredEntry(entry, nullable):
				place.passes(read -> isMapEntry(read) && !isAnother(read, entry)
					&& (read != place || nullable || read.knowsEntryValue));
		};
	}

	static function isMapEntry(place:FlowPlace):Bool
		return place.step.match(MapEntry(_));

	static function isArrayEntry(place:FlowPlace):Bool
		return place.step.match(ArrayEntry(_) | ArrayEntryAt(_));

	/** Whether the map entries `left` and `right` are of one map, under two constant keys. */
	static function isAnother(left:FlowPlace, right:Null<FlowPlace>):Bool {
		if (right == null || left.parent != right.parent)
			return false;
		return switch [left.step, right.step] {
			case [MapEntry(KeyString(a)), MapEntry(KeyString(b))]: a != b;
			case [MapEntry(KeyInt(a)), MapEntry(KeyInt(b))]: a != b;
			default: false;
		};
	}
}
