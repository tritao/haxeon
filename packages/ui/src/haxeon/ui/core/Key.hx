package haxeon.ui.core;

/** Caller-chosen stable key; the validated string is the complete identity value. */
abstract Key(String) {
	/** A key for `value`, which identifies a widget among its siblings. Throws when it is empty. */
	public inline function new(value:String) {
		if (value == null || value.isEmpty()) throw "Widget keys must not be empty";
		this = value;
	}

	/** The key as text. */
	public var rawValue(get, never):String;

	inline function get_rawValue():String
		return this;
}

/**
 * Length-prefixed key path with deterministic UTF-8 hashing. A scope keeps the FNV-1a state of its path, so the ID of a
 * widget in it is that state carried over the widget's local key: the hash of the whole path, made without the path.
 * It also keeps the IDs a build resolved for its local keys (ADR 0011): the one cache of widget IDs, pruned with the
 * scopes.
 */
class KeyScope {
	final path:String;
	final root:KeyScope;
	/* FNV-1a over the UTF-8 bytes of `path`. */
	var hash:Int;
	var children:Null<Map<String, KeyScope>>;
	var widgetPaths:Null<Map<String, String>>;
	/* The IDs resolved for local keys of this scope, each with its path in `widgetPaths`. */
	var widgetIds:Null<Map<String, WidgetId>>;
	// Dense lists let pruning visit retained entries without map iterator snapshots.
	var childScopes:Null<Array<KeyScope>>;
	var widgetKeys:Null<Array<String>>;
	var childKey:String = "";
	/** The scope this one is a child of; null for the root. */
	var parentScope:Null<KeyScope> = null;
	var entries:Int;
	/* On the root: how many IDs the tree's scopes hold. */
	var ids:Int = 0;

	/** The scope at `path`; a build starts from the root scope, and `child` makes the deeper ones. */
	public function new(path:String = "", ?root:KeyScope) {
		this.path = path;
		this.root = root == null ? this : root;
		hash = hashText(FnvOffset, path);
		entries = 0;
	}

	/** The scope `key` names within this one, made once and reused. */
	public function child(key:Key):KeyScope {
		if (key == null) throw "A key scope requires a key";
		if (children == null) {
			children = new Map();
			childScopes = [];
		}
		var cached = children.get(key.rawValue);
		if (cached != null) return cached;
		var result = new KeyScope(path + key.rawValue.byteLength() + ":" + key.rawValue + "|", root);
		result.childKey = key.rawValue;
		result.parentScope = this;
		children.set(key.rawValue, result);
		childScopes.push(result);
		root.entries++;
		return result;
	}

	/** The id of the widget `localKey` names in this scope: the same in every build, so its state and focus survive. */
	public function widgetId(localKey:String):WidgetId {
		var value = localHash(localKey) & 0x7fffffff;
		return new WidgetId(value == 0 ? 1 : value);
	}

	/** FNV-1a of this scope's path followed by `localKey`'s segment: the hash of `widgetPath(localKey)`. */
	internal function localHash(localKey:String):Int {
		if (localKey == null || localKey.isEmpty()) throw "Local widget keys must not be empty";
		return hashText(hashByte(hashDecimal(hash, localKey.byteLength()), ":".code), localKey);
	}

	/** The ID resolved for `localKey` in this scope while it is cached, or null. */
	internal inline function cachedWidgetId(localKey:String):Null<WidgetId>
		return widgetIds == null ? null : widgetIds.get(localKey);

	/** Caches `id` as the one resolved for `localKey`, with its path. */
	internal function cacheWidgetId(localKey:String, id:WidgetId):Void {
		widgetPath(localKey);
		if (widgetIds == null) widgetIds = new Map();
		if (!widgetIds.exists(localKey)) root.ids++;
		widgetIds.set(localKey, id);
	}

	/** How many IDs the tree's scopes hold. */
	public inline function cachedIds():Int return root.ids;

	/**
	 * Drops the IDs `keep` declines, with their paths, and the scopes that leave empty; false when this scope holds
	 * nothing after. Allocates nothing: it walks the dense key lists.
	 */
	internal function pruneIds(keep:WidgetIdKeep):Bool {
		var keys = widgetKeys;
		if (widgetIds != null && keys != null) {
			var read = 0, write = 0;
			while (read < keys.length) {
				var key = keys[read++];
				var id = widgetIds.get(key);
				if (id == null || keep.keeps(id.value)) {
					keys[write++] = key;
					continue;
				}
				widgetIds.remove(key);
				root.ids--;
				widgetPaths.remove(key);
				root.entries--;
			}
			keys.resize(write);
		}
		var scopes = childScopes;
		if (children != null && scopes != null) {
			var read = 0, write = 0;
			while (read < scopes.length) {
				var child = scopes[read++];
				if (child.pruneIds(keep)) {
					scopes[write++] = child;
				} else {
					children.remove(child.childKey);
					root.entries--;
				}
			}
			scopes.resize(write);
		}
		return !empty();
	}

	/** Reuses the exact scoped path for hashing and diagnostic identity. */
	public function widgetPath(localKey:String):String {
		if (localKey == null || localKey.isEmpty()) throw "Local widget keys must not be empty";
		if (widgetPaths == null) {
			widgetPaths = new Map();
			widgetKeys = [];
		}
		var cached = widgetPaths.get(localKey);
		if (cached != null) return cached;
		var result = path + localKey.byteLength() + ":" + localKey;
		widgetPaths.set(localKey, result);
		widgetKeys.push(localKey);
		root.entries++;
		return result;
	}

	/** Whether it holds no widget path and no child scope. */
	function empty():Bool
		return (widgetKeys == null || widgetKeys.length == 0) && (childScopes == null || childScopes.length == 0);

	/** Number of retained child scopes and widget paths in this scope tree. */
	public inline function cachedEntries():Int return root.entries;

	/** Discard cached paths for unmounted widgets; IDs remain deterministic on remount. */
	public function prune(keep:String->Bool):Bool {
		var live = false;
		var keys = widgetKeys;
		if (widgetPaths != null && keys != null) {
			var read = 0, write = 0;
			while (read < keys.length) {
				var key = keys[read++];
				if (keep(widgetPaths.get(key))) {
					live = true;
					keys[write++] = key;
				} else {
					widgetPaths.remove(key);
					if (widgetIds != null && widgetIds.remove(key)) root.ids--;
					root.entries--;
				}
			}
			keys.resize(write);
		}
		var scopes = childScopes;
		if (children != null && scopes != null) {
			var read = 0, write = 0;
			while (read < scopes.length) {
				var child = scopes[read++];
				if (child.prune(keep)) {
					live = true;
					scopes[write++] = child;
				} else {
					children.remove(child.childKey);
					root.entries--;
				}
			}
			scopes.resize(write);
		}
		return live;
	}

	static inline var FnvOffset = -2128831035;

	static inline function hashByte(hash:Int, byte:Int):Int return (hash ^ byte) * 16777619;

	/* FNV-1a over `value`'s decimal digits. */
	static function hashDecimal(hash:Int, value:Int):Int {
		var divisor = 1;
		while (divisor <= value / 10) divisor *= 10;
		while (divisor > 0) {
			hash = hashByte(hash, "0".code + Std.int(value / divisor) % 10);
			divisor = Std.int(divisor / 10);
		}
		return hash;
	}

	/* FNV-1a over `text`'s UTF-8 bytes, encoded as it goes so nothing is allocated. */
	static function hashText(hash:Int, text:String):Int {
		for (code in text.codePoints()) {
			if (code < 0x80) hash = hashByte(hash, code);
			else if (code < 0x800) {
				hash = hashByte(hash, 0xc0 | (code >> 6));
				hash = hashByte(hash, 0x80 | (code & 0x3f));
			} else if (code < 0x10000) {
				hash = hashByte(hash, 0xe0 | (code >> 12));
				hash = hashByte(hash, 0x80 | ((code >> 6) & 0x3f));
				hash = hashByte(hash, 0x80 | (code & 0x3f));
			} else {
				hash = hashByte(hash, 0xf0 | (code >> 18));
				hash = hashByte(hash, 0x80 | ((code >> 12) & 0x3f));
				hash = hashByte(hash, 0x80 | ((code >> 6) & 0x3f));
				hash = hashByte(hash, 0x80 | (code & 0x3f));
			}
		}
		return hash;
	}

	internal inline function pathValue():String return path;
}

/** Which widget IDs a prune keeps. */
internal interface WidgetIdKeep {
	function keeps(id:Int):Bool;
}

/**
 * Accumulates a cache key from numbers and strings without building a string. Two 32-bit lanes with different mixing
 * make an accidental match between two different keys about as unlikely as a 64-bit hash collision. Reuse one instance
 * with `reset`: nothing here allocates. Floats count to a resolution of 2^-24.
 */
internal class KeyHash {
	static inline var SeedA = 0x811c9dc5;
	static inline var SeedB = 0x2545f491;
	static inline var PrimeA = 16777619;

	public var a(default, null):Int = SeedA;
	public var b(default, null):Int = SeedB;

	public function new() {}

	public function reset():KeyHash {
		a = SeedA;
		b = SeedB;
		return this;
	}

	public function addInt(value:Int):KeyHash {
		a = (a ^ value) * PrimeA;
		b ^= value + 0x9e3779b9 + (b << 6) + (b >>> 2);
		return this;
	}

	public function addBool(value:Bool):KeyHash
		return addInt(value ? 1 : 0);

	public function addFloat(value:Float):KeyHash {
		if (value != value)
			return addInt(0x7fc00000);
		if (value >= 2147483647.0)
			return addInt(2147483647).addInt(1);
		if (value <= -2147483647.0)
			return addInt(-2147483647).addInt(-1);
		var whole = value.toInt();
		return addInt(whole).addInt(((value - whole) * 16777216.0).toInt());
	}

	/** The code points, then an end no code point is, so ("ab", "c") and ("a", "bc") differ. */
	public function addString(value:Null<String>):KeyHash {
		if (value == null)
			return addInt(-1);
		for (code in value.codePoints())
			addInt(code);
		return addInt(-2);
	}
}
