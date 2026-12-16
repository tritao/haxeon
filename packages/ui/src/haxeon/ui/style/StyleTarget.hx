package haxeon.ui.style;

import haxeon.Hashing;

/** Style-facing identity and interaction data for one render node. */
class StyleTarget {
	/** The widget type, such as "button". */
	public final widgetType:String;

	/** The box's key. */
	public final key:Null<String>;

	/** The box's ID. */
	public final id:Null<String>;

	/** Its classes. */
	public final classes:Array<String>;

	/** Its current states. */
	public final states:StyleState;
	/** Hash of the selector inputs other than pseudo-state, computed without allocating. */
	public final selectorHash:Int;
	/** Hash of type and classes only (key, id and pseudo-state excluded). */
	internal final unkeyedHash:Int;
	/** Shared by every target without classes; never mutated. */
	static final NoStrings:Array<String> = [];
	static final interned:Map<String, Array<String>> = new Map();
	static var internedCount = 0;
	static inline var MaxInterned = 512;

	/**
	 * An array of class names that nobody will mutate. The common one-name array is shared by every node that uses
	 * it, so a widget's `["row"]` costs no copy per node; anything else is copied. Style identity arrays are only ever read.
	 */
	public static function shared(values:Null<Array<String>>):Array<String> {
		if (values == null || values.length == 0)
			return NoStrings;
		if (values.length == 1) {
			var name = values[0];
			if (name != null) {
				var known = interned.get(name);
				if (known != null)
					return known;
				if (internedCount < MaxInterned) {
					var copy = values.copy();
					interned.set(name, copy);
					internedCount++;
					return copy;
				}
			}
		}
		return values.copy();
	}

	/** `shared` over declared classes or tags, which are their names. */
	public static inline function sharedNames(values:Null<Array<StyleClass>>):Array<String>
		return shared(cast values);

	/** What a box is, for matching against selectors. */
	public function new(widgetType:StyleType, ?key:String, ?id:String,
			?classes:Array<StyleClass>, states:StyleState = StyleState.empty()) {
		this.widgetType = widgetType.name;
		this.key = key;
		this.id = id;
		this.classes = sharedNames(classes);
		this.states = states;
		selectorHash = computeSelectorHash(widgetType, key, id, this.classes);
		unkeyedHash = computeUnkeyedHash(widgetType, this.classes);
	}

	/** The target `identity` describes, in `states`; its names were declared as values when it was made. */
	internal static inline function ofIdentity(identity:StyleIdentity, states:StyleState):StyleTarget
		return new StyleTarget(cast identity.type, identity.key, identity.id, cast identity.classes, states);

	internal static function computeSelectorHash(widgetType:String, key:Null<String>, id:Null<String>,
			classes:Array<String>):Int {
		var hash = hashString(widgetType, -2128831035);
		hash = hashString(key, hash * 31 + 1);
		hash = hashString(id, hash * 31 + 2);
		return hashValues(classes, hash * 31 + 3);
	}

	internal static function computeUnkeyedHash(widgetType:String, classes:Array<String>):Int {
		var hash = hashString(widgetType, -2128831035);
		return hashValues(classes, hash * 31 + 3);
	}

	/** Whether both targets select on identical type, key, id and classes (pseudo-state excluded). */
	public function sameSelector(other:StyleTarget):Bool
		return this == other || matchesIdentity(other.widgetType, other.key, other.id, other.classes);

	/** Whether both targets select on identical type and classes (key, id and pseudo-state excluded). */
	internal function sameUnkeyedSelector(other:StyleTarget):Bool
		return this == other || matchesUnkeyedIdentity(other.widgetType, other.classes);

	/** Whether this target selects on the given identity (pseudo-state excluded). */
	internal function matchesIdentity(type:String, key:Null<String>, id:Null<String>, classes:Array<String>):Bool
		return widgetType == type && this.key == key && this.id == id && sameValues(this.classes, classes);

	/** Whether this target selects on the given type and classes (key, id and pseudo-state excluded). */
	internal function matchesUnkeyedIdentity(type:String, classes:Array<String>):Bool
		return widgetType == type && sameValues(this.classes, classes);

	/** Stable text form of the selector inputs, for diagnostics; the style cache compares structurally instead. */
	public var selectorFingerprint(get, never):String;

	function get_selectorFingerprint():String
		return stringKey(widgetType) + "|key=" + stringKey(key) + "|id=" + stringKey(id) + "|classes="
			+ valuesKey(classes);

	static function hashString(value:Null<String>, seed:Int):Int {
		if (value == null)
			return seed * 16777619 + 0x9e3779b;
		return Hashing.mix(seed, Hashing.hash(value));
	}

	static function hashValues(values:Array<String>, seed:Int):Int {
		var hash = seed * 16777619 + values.length;
		for (value in values)
			hash = hashString(value, hash);
		return hash;
	}

	static function sameValues(left:Array<String>, right:Array<String>):Bool {
		if (left == right)
			return true;
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	static function valuesKey(values:Array<String>):String {
		var result = values.length + ":";
		for (value in values)
			result += stringKey(value) + ";";
		return result;
	}

	static function stringKey(value:Null<String>):String
		return value == null ? "-1:" : value.byteLength() + ":" + value;

	/** Whether it is in `state`. */
	public function hasState(state:StyleState):Bool
		return (states & state) != StyleState.empty();

	/** Whether it has the class `name`. */
	public function hasClass(name:StyleClass):Bool
		return contains(classes, name.name);

	static function contains(values:Array<String>, value:String):Bool {
		if (value == null)
			return false;
		for (present in values)
			if (present == value)
				return true;
		return false;
	}
}
