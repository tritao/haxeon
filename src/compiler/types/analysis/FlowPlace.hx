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
	MapEntry(key:FlowMapKey);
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

	var fields:Null<Map<String, FlowPlace>> = null;
	var arrayEntries:Null<Map<Int, FlowPlace>> = null;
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

	/** This place without the fields read last: `m[k].a.b` is based on `m[k]`. */
	public function base():FlowPlace {
		var place = this;
		while (true) {
			var above = place.parent;
			if (above == null || !place.step.match(Field(_)))
				return place;
			place = above;
		}
	}

	/** Whether this place is `place` or a field read from it, at any depth (`a`, `a.b`, `a.b.c` are under `a`). */
	public function isUnder(place:FlowPlace):Bool {
		var current = this;
		while (true) {
			if (current == place)
				return true;
			var above = current.parent;
			if (above == null || !current.step.match(Field(_)))
				return false;
			current = above;
		}
	}

	/** Whether reaching this place reads `local`: as its root, or as the root of a map key on the way. */
	public function mentions(local:TypedLocal):Bool {
		var current:Null<FlowPlace> = this;
		while (current != null) {
			switch current.step {
				case LocalRoot(root) if (root == local):
					return true;
				case MapEntry(KeyPlace(key)) if (key.mentions(local)):
					return true;
				default:
			}
			current = current.parent;
		}
		return false;
	}

	/** Whether reaching this place reads a field `name` of some object, a map key's included. */
	public function readsField(name:String):Bool {
		var current:Null<FlowPlace> = this;
		while (current != null) {
			switch current.step {
				case Field(field) if (field == name):
					return true;
				case MapEntry(KeyPlace(key)) if (key.readsField(name)):
					return true;
				default:
			}
			current = current.parent;
		}
		return false;
	}

	/** Whether reaching this place reads a field anywhere, a map key's included (`a.b`, `m[k.f]`, a static field). */
	public function readsAnyField():Bool {
		var current:Null<FlowPlace> = this;
		while (current != null) {
			switch current.step {
				case Field(_):
					return true;
				case MapEntry(KeyPlace(key)) if (key.readsAnyField()):
					return true;
				default:
			}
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

	public function new() {}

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

/** Which expression places a wholesale invalidation forgets (`FlowFacts.invalidateRegion`). */
enum FlowRegion {
	/** Every expression place: what a call may change. */
	Expressions;

	/** Every map entry, and the fields read from one. */
	MapEntries;

	/** Every array entry, and the fields read from one. */
	ArrayEntries;

	/** Every entry of one map, and the fields read from one. */
	EntriesOf(map:FlowPlace);
}

/** What a `FlowRegion` covers. */
final class FlowRegions {
	public static function same(a:FlowRegion, b:FlowRegion):Bool
		return switch [a, b] {
			case [Expressions, Expressions], [MapEntries, MapEntries], [ArrayEntries, ArrayEntries]: true;
			case [EntriesOf(left), EntriesOf(right)]: left == right;
			default: false;
		};

	/** Whether `region` covers `place`: an expression place in it, or a field read from one. */
	public static function contains(region:FlowRegion, place:FlowPlace):Bool {
		if (place.isBinding())
			return false;
		var base = place.base();
		return switch region {
			case Expressions: true;
			case MapEntries: base.step.match(MapEntry(_));
			case ArrayEntries: base.step.match(ArrayEntry(_));
			case EntriesOf(map): base.step.match(MapEntry(_)) && base.parent == map;
		};
	}
}
