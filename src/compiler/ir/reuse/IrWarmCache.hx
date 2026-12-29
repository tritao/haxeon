package compiler.ir.reuse;

import compiler.query.WrittenQueryKind;

/**
 * Type-erased handle for a warm pass cache tracked by `IrStageMemos` (`IrWarmCache<T>`), so `registerWarmCaches()` and `clear()`
 * iterate over one list instead of repeating every warm-cache field by hand.
 */
class IrWarmCacheBase {
	public function new() {}

	public function register(database:compiler.query.QueryDatabase):Void {}

	public function clear():Void {}
}

/**
 * A session warm cache backed by a `WrittenQueryKind<T>` (`namesMemos = true`) on `QueryDatabase`:
 * automatically tracks itself in `IrStageMemos`'s warm-cache list on construction for uniform registration and clearing, and
 * provides `get` / `set` / `setAt` / `changeInPlace` / `active` helpers (plus `value` / `write` aliases).
 */
@:generic
class IrWarmCache<T> extends IrWarmCacheBase {
	public final kind:WrittenQueryKind<T>;

	public function new(registry:Array<IrWarmCacheBase>, name:String) {
		super();
		kind = new WrittenQueryKind<T>(name, true);
		registry.push(this);
	}

	override public function register(database:compiler.query.QueryDatabase):Void
		database.register(kind, Recomputable);

	override public function clear():Void
		kind.clear();

	/** Returns the cached value at `key` (default 0), or null when none is held. */
	public inline function get(key:Int = 0):Null<T>
		return kind.value(key);

	/** Returns the cached value at `key` (default 0) when `checks` is false, or null under `--check-reuse`. */
	public inline function active(checks:Bool, key:Int = 0):Null<T>
		return checks ? null : kind.value(key);

	/** Alias of `get(key)` matching `WrittenQueryKind.value`. */
	public inline function value(key:Int = 0):Null<T>
		return kind.value(key);

	/** Sets the singleton (key 0) value, or removes it (null), in the transaction of the build in progress. */
	public inline function set(value:Null<T>):Void
		kind.write(0, value);

	/** Sets `key`'s value, or removes it (null), in the transaction of the build in progress. */
	public inline function setAt(key:Int, value:Null<T>):Void
		kind.write(key, value);

	/** Alias of `setAt(key, value)` matching `WrittenQueryKind.write`. */
	public inline function write(key:Int, value:Null<T>):Void
		kind.write(key, value);

	/** Marks `key`'s value (default 0) as modified in place during the build in progress. */
	public inline function changeInPlace(key:Int = 0):Void
		kind.changeInPlace(key);
}
