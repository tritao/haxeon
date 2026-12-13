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

	/** Its tags. */
	public final tags:Array<String>;

	/** Its current states. */
	public final states:StyleState;
	/** Hash of the selector inputs other than pseudo-state, computed without allocating. */
	public final selectorHash:Int;
	/** Hash of type, classes and tags only (key, id and pseudo-state excluded). */
	internal final unkeyedHash:Int;
	/** Shared by every target without classes or tags; never mutated. */
	static final NoStrings:Array<String> = [];
	static final interned:Map<String, Array<String>> = new Map();
	static var internedCount = 0;
	static inline var MaxInterned = 512;

	/**
	 * An array of class or tag names that nobody will mutate. The common one-name array is shared by every node that uses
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

	/** What a box is, for matching against selectors. Throws when `widgetType` is empty. */
	public function new(widgetType:String, ?key:String, ?id:String,
			?classes:Array<String>, ?tags:Array<String>, states:StyleState = StyleState.empty()) {
		if (widgetType == null || widgetType.isEmpty())
			throw "Style targets require a widget type";
		this.widgetType = widgetType;
		this.key = key;
		this.id = id;
		this.classes = shared(classes);
		this.tags = shared(tags);
		this.states = states;
		selectorHash = computeSelectorHash(widgetType, key, id, this.classes, this.tags);
		unkeyedHash = computeUnkeyedHash(widgetType, this.classes, this.tags);
	}

	internal static function computeSelectorHash(widgetType:String, key:Null<String>, id:Null<String>,
			classes:Array<String>, tags:Array<String>):Int {
		var hash = hashString(widgetType, -2128831035);
		hash = hashString(key, hash * 31 + 1);
		hash = hashString(id, hash * 31 + 2);
		hash = hashValues(classes, hash * 31 + 3);
		return hashValues(tags, hash * 31 + 4);
	}

	internal static function computeUnkeyedHash(widgetType:String, classes:Array<String>, tags:Array<String>):Int {
		var hash = hashString(widgetType, -2128831035);
		hash = hashValues(classes, hash * 31 + 3);
		return hashValues(tags, hash * 31 + 4);
	}

	/** Whether both targets select on identical type, key, id, classes and tags (pseudo-state excluded). */
	public function sameSelector(other:StyleTarget):Bool
		return this == other || matchesIdentity(other.widgetType, other.key, other.id, other.classes, other.tags);

	/** Whether both targets select on identical type, classes and tags (key, id and pseudo-state excluded). */
	internal function sameUnkeyedSelector(other:StyleTarget):Bool
		return this == other || matchesUnkeyedIdentity(other.widgetType, other.classes, other.tags);

	/** Whether this target selects on the given identity (pseudo-state excluded). */
	internal function matchesIdentity(type:String, key:Null<String>, id:Null<String>,
			classes:Array<String>, tags:Array<String>):Bool
		return widgetType == type && this.key == key && this.id == id
			&& sameValues(this.classes, classes) && sameValues(this.tags, tags);

	/** Whether this target selects on the given type, classes and tags (key, id and pseudo-state excluded). */
	internal function matchesUnkeyedIdentity(type:String, classes:Array<String>, tags:Array<String>):Bool
		return widgetType == type && sameValues(this.classes, classes) && sameValues(this.tags, tags);

	/** Stable text form of the selector inputs, for diagnostics; the style cache compares structurally instead. */
	public var selectorFingerprint(get, never):String;

	function get_selectorFingerprint():String
		return stringKey(widgetType) + "|key=" + stringKey(key) + "|id=" + stringKey(id) + "|classes="
			+ valuesKey(classes) + "|tags=" + valuesKey(tags);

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
	public function hasClass(name:String):Bool
		return contains(classes, name);

	/** Whether it has the tag `name`. */
	public function hasTag(name:String):Bool
		return contains(tags, name);

	static function contains(values:Array<String>, value:String):Bool {
		if (value == null)
			return false;
		for (present in values)
			if (present == value)
				return true;
		return false;
	}
}
