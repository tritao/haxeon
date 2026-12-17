package haxeon.ui.core;

import haxeon.Hashing;

/** Caller-chosen stable key; the validated string is the complete identity value. */
abstract Key(String) {
	/** A key for `value`, which identifies a widget among its siblings. Throws when it is empty. */
	public inline function new(value:Null<String>) {
		if (value == null || value.isEmpty()) throw new Exception("Widget keys must not be empty");
		this = value;
	}

	/** The key as text. */
	public var rawValue(get, never):String;

	inline function get_rawValue():String
		return this;
}

/**
 * A scope of widget keys: a node of the tree of key paths a build walks, holding its parent, its key and the FNV-1a
 * state of its path, never the path itself. The ID of a widget in it is that state carried over the widget's local key:
 * the hash of the whole path, made without the path. The root owns the tables every scope of its tree is found in, its
 * child scopes and the widget paths a build resolved IDs for (ADR 0011), so a scope is one object and a cached ID one
 * `WidgetPath`; scopes the tables drop and a later build makes again are the same path, compared key by key.
 */
class KeyScope {
	/** The scope this one is a child of; null for the root. */
	public final parent:Null<KeyScope>;

	/** The key naming this scope in its parent; empty for the root. */
	public final key:String;

	/** How many keys deep it is: 0 for the root. */
	public final depth:Int;

	/* FNV-1a over the UTF-8 bytes of the path: each ancestor's segment, `byteLength:key|`. */
	final hash:Int;
	final table:KeyTable;

	/* The prune that last found a kept widget path below it. */
	var mark:Int = 0;

	/** A root scope, which a build starts from; `child` makes the deeper ones. */
	public static function root():KeyScope
		return new KeyScope(null, "", 0, FnvOffset, new KeyTable());

	function new(parent:Null<KeyScope>, key:String, depth:Int, hash:Int, table:KeyTable) {
		this.parent = parent;
		this.key = key;
		this.depth = depth;
		this.hash = hash;
		this.table = table;
	}

	/** The scope `key` names within this one, made once and reused while its tree keeps it. */
	public function child(key:Key):KeyScope {
		if (key == null) throw new Exception("A key scope requires a key");
		var name = key.rawValue;
		var found = table.findScope(this, name);
		if (found != null) return found;
		var made = new KeyScope(this, name, depth + 1, hashByte(segmentHash(hash, name), "|".code), table);
		table.addScope(made);
		return made;
	}

	/** Whether `other` is the same key path, though perhaps another object of a tree that dropped and remade it. */
	public function samePath(other:KeyScope):Bool {
		var left = this, right = other;
		if (left.depth != right.depth) return false;
		while (left != right) {
			if (left.key != right.key) return false;
			var leftParent = left.parent, rightParent = right.parent;
			if (leftParent == null || rightParent == null) return leftParent == rightParent;
			left = leftParent;
			right = rightParent;
		}
		return true;
	}

	/** The id of the widget `localKey` names in this scope: the same in every build, so its state and focus survive. */
	public function widgetId(localKey:String):WidgetId {
		var value = localHash(localKey) & 0x7fffffff;
		return new WidgetId(value == 0 ? 1 : value);
	}

	/** FNV-1a of this scope's path followed by `localKey`'s segment: the hash of `widgetPath(localKey)`'s text. */
	internal function localHash(localKey:String):Int {
		if (localKey == null || localKey.isEmpty()) throw new Exception("Local widget keys must not be empty");
		return segmentHash(hash, localKey);
	}

	/** The path of the widget `localKey` names in this scope: the one cached with its ID, or a new one. */
	public function widgetPath(localKey:String):WidgetPath {
		if (localKey == null || localKey.isEmpty()) throw new Exception("Local widget keys must not be empty");
		return table.findPath(this, localKey) ?? new WidgetPath(this, localKey);
	}

	/** The ID resolved for `localKey` in this scope while it is cached, or null. */
	internal function cachedWidgetId(localKey:String):Null<WidgetId> {
		var path = table.findPath(this, localKey);
		return path == null ? null : path.id;
	}

	/** Caches `id` as the one resolved for `path`, a path of this scope. */
	internal function cacheWidgetId(path:WidgetPath, id:WidgetId):Void {
		if (path.scope != this) throw new Exception("A widget path is cached in its own scope");
		if (path.id == null) table.addPath(path);
		path.id = id;
	}

	/** How many IDs the tree's scopes hold. */
	public inline function cachedIds():Int return table.paths;

	/** How many scopes and widget paths the tree holds. */
	public inline function cachedEntries():Int return table.scopes + table.paths;

	/**
	 * Drops the IDs `keep` declines, with their paths, and every scope no kept path is in or below. Allocates nothing: the
	 * tables are rebuilt in their spare arrays.
	 */
	internal inline function pruneIds(keep:WidgetIdKeep):Void table.prune(keep);

	/* The FNV-1a state `hash` carried over `name`'s segment, `byteLength:name`. */
	static function segmentHash(hash:Int, name:String):Int
		return hashText(hashByte(hashDecimal(hash, name.byteLength()), ":".code), name);

	/* The table slot of the scope or path `name` names under `scope`: from the runtime's string hash, which allocates nothing. */
	static inline function slotHash(scope:KeyScope, name:String):Int
		return Hashing.mix(scope.hash, Hashing.hash(name));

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

}

/**
 * The key path of one widget: its scope and its local key. A build caches the ID it resolved with it; the state store
 * keeps it as that ID's owner, comparing paths when two hash alike.
 */
@:allow(haxeon.ui.core.KeyScope)
class WidgetPath {
	/** The scope the widget is in. */
	public final scope:KeyScope;

	/** The widget's key within its scope. */
	public final localKey:String;

	/** The ID resolved for the path, once a build caches it. */
	public var id(default, null):Null<WidgetId> = null;

	function new(scope:KeyScope, localKey:String) {
		this.scope = scope;
		this.localKey = localKey;
	}

	/** Whether `other` names the same widget: the same local key in the same key path. */
	public function samePath(other:WidgetPath):Bool
		return this == other || (localKey == other.localKey && scope.samePath(other.scope));

	/** The path as text, `byteLength:key|` per scope then `byteLength:localKey`: what its ID hashes, for diagnostics. */
	public function toString():String {
		var segments:Array<String> = [];
		var current:Null<KeyScope> = scope;
		while (current != null && current.parent != null) {
			segments.push(current.key.byteLength() + ":" + current.key + "|");
			current = current.parent;
		}
		segments.reverse();
		return segments.join("") + localKey.byteLength() + ":" + localKey;
	}
}

/**
 * The scopes and cached widget paths of one key tree, in two open-addressed tables of references: what a scope's maps
 * of children, paths and IDs held, in a constant number of arrays for the whole tree. A prune rebuilds each table into
 * its spare array, so it allocates nothing.
 */
private class KeyTable {
	static inline var InitialSlots = 64;

	var scopeSlots:Array<Null<KeyScope>>;
	var spareScopes:Array<Null<KeyScope>>;
	var pathSlots:Array<Null<WidgetPath>>;
	var sparePaths:Array<Null<WidgetPath>>;
	var generation = 0;

	/** How many scopes, the root apart, the tables hold. */
	public var scopes(default, null) = 0;

	/** How many widget paths, each with its ID, the tables hold. */
	public var paths(default, null) = 0;

	public function new() {
		scopeSlots = emptySlots(InitialSlots);
		spareScopes = emptySlots(InitialSlots);
		pathSlots = emptySlots(InitialSlots);
		sparePaths = emptySlots(InitialSlots);
	}

	static function emptySlots<T>(count:Int):Array<Null<T>>
		return [for (_ in 0...count) null];

	public function findScope(parent:KeyScope, key:String):Null<KeyScope> {
		var mask = scopeSlots.length - 1, slot = @:privateAccess KeyScope.slotHash(parent, key) & mask;
		while (true) {
			var held = scopeSlots[slot];
			if (held == null) return null;
			if (held.parent == parent && held.key == key) return held;
			slot = (slot + 1) & mask;
		}
	}

	public function addScope(scope:KeyScope):Void {
		if ((scopes + 1) * 2 > scopeSlots.length) {
			var grown:Array<Null<KeyScope>> = emptySlots(scopeSlots.length * 2);
			for (held in scopeSlots) if (held != null) placeScope(grown, held);
			scopeSlots = grown;
			spareScopes = emptySlots(grown.length);
		}
		placeScope(scopeSlots, scope);
		scopes++;
	}

	static function placeScope(slots:Array<Null<KeyScope>>, scope:KeyScope):Void {
		var parent = scope.parent;
		if (parent == null) throw new Exception("The root scope is not held in its table");
		var mask = slots.length - 1, slot = @:privateAccess KeyScope.slotHash(parent, scope.key) & mask;
		while (slots[slot] != null) slot = (slot + 1) & mask;
		slots[slot] = scope;
	}

	public function findPath(scope:KeyScope, localKey:String):Null<WidgetPath> {
		var mask = pathSlots.length - 1, slot = @:privateAccess KeyScope.slotHash(scope, localKey) & mask;
		while (true) {
			var held = pathSlots[slot];
			if (held == null) return null;
			if (held.scope == scope && held.localKey == localKey) return held;
			slot = (slot + 1) & mask;
		}
	}

	public function addPath(path:WidgetPath):Void {
		if ((paths + 1) * 2 > pathSlots.length) {
			var grown:Array<Null<WidgetPath>> = emptySlots(pathSlots.length * 2);
			for (held in pathSlots) if (held != null) placePath(grown, held);
			pathSlots = grown;
			sparePaths = emptySlots(grown.length);
		}
		placePath(pathSlots, path);
		paths++;
	}

	static function placePath(slots:Array<Null<WidgetPath>>, path:WidgetPath):Void {
		var mask = slots.length - 1, slot = @:privateAccess KeyScope.slotHash(path.scope, path.localKey) & mask;
		while (slots[slot] != null) slot = (slot + 1) & mask;
		slots[slot] = path;
	}

	/** Keeps the paths whose IDs `keep` keeps, and the scopes they are in or below. */
	public function prune(keep:WidgetIdKeep):Void {
		generation++;
		var kept = sparePaths;
		paths = 0;
		for (index in 0...pathSlots.length) {
			var path = pathSlots[index];
			if (path == null) continue;
			pathSlots[index] = null;
			var id = path.id;
			if (id == null || !keep.keeps(id.value)) {
				@:privateAccess path.id = null;
				continue;
			}
			placePath(kept, path);
			paths++;
			var scope:Null<KeyScope> = path.scope;
			while (scope != null && @:privateAccess scope.mark != generation) {
				@:privateAccess scope.mark = generation;
				scope = scope.parent;
			}
		}
		sparePaths = pathSlots;
		pathSlots = kept;
		if (pathSlots.length > InitialSlots && paths * 8 < pathSlots.length) {
			var target = InitialSlots;
			while (target < paths * 4) target <<= 1;
			var shrunk:Array<Null<WidgetPath>> = emptySlots(target);
			for (held in pathSlots) if (held != null) placePath(shrunk, held);
			pathSlots = shrunk;
			sparePaths = emptySlots(target);
		}
		var keptScopes = spareScopes;
		scopes = 0;
		for (index in 0...scopeSlots.length) {
			var scope = scopeSlots[index];
			if (scope == null) continue;
			scopeSlots[index] = null;
			if (@:privateAccess scope.mark != generation) continue;
			placeScope(keptScopes, scope);
			scopes++;
		}
		spareScopes = scopeSlots;
		scopeSlots = keptScopes;
		if (scopeSlots.length > InitialSlots && scopes * 8 < scopeSlots.length) {
			var target = InitialSlots;
			while (target < scopes * 4) target <<= 1;
			var shrunk:Array<Null<KeyScope>> = emptySlots(target);
			for (held in scopeSlots) if (held != null) placeScope(shrunk, held);
			scopeSlots = shrunk;
			spareScopes = emptySlots(target);
		}
	}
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
