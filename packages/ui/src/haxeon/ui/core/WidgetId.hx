package haxeon.ui.core;

import haxeon.ui.core.RenderScope;

/** Stable 31-bit identity used to reconnect ephemeral widgets across frames. */
class WidgetId {
	/** The id as a number, stable across frames for the same key path. */
	public final value:Int;

	/** The id `value`; `BuildContext.id` and `KeyScope.widgetId` make the ids of keyed widgets. */
	public function new(value:Int) {
		if (value <= 0)
			throw "Widget IDs must be positive 31-bit values";
		this.value = value;
	}

	/** Whether `other` names the same widget. */
	public inline function equals(other:WidgetId):Bool
		return other != null && value == other.value;

	/** The id as text, for diagnostics. */
	public function toString():String
		return '$value';
}

/** A scalar ownership-list entry. The low bit is the domain; the sign is payload. */
internal abstract ResourceId(Int) {
	@:allow(haxeon.ui.core.StateStore) inline function new(value:Int) this = value;

	public static inline function widget(id:WidgetId):ResourceId return new ResourceId(id.value << 1);
	internal static inline function scope(id:ScopeResourceId):ResourceId return new ResourceId((id.rawValue << 1)
		| 1);

	public var rawValue(get, never):Int;

	inline function get_rawValue():Int
		return this;
	public inline function isScope():Bool return (this & 1) != 0;

	@:allow(haxeon.ui.core.StateStore) inline function payload():Int return this >>> 1;
	@:allow(haxeon.ui.core.StateStore) inline function scopeId():ScopeResourceId return new ScopeResourceId(this >>> 1);
}

/**
 * A set of integer IDs that allocates nothing per insert or clear. `Map<Int, Bool>` boxes its value on every `set`, and these sets
 * are filled for every node of every frame. Open addressing over two arrays; `clear` bumps a generation instead of touching the
 * slots, so it is constant time whatever the size.
 */
internal class IdSet {
	var keys:Array<Int>;
	var stamps:Array<Int>;
	var generation:Int = 1;
	var mask:Int;
	var used:Int = 0;

	public function new(capacity:Int = 1024) {
		var size = 16;
		while (size < capacity) size <<= 1;
		keys = [for (_ in 0...size) 0];
		stamps = [for (_ in 0...size) 0];
		mask = size - 1;
	}

	public function has(id:Int):Bool {
		var slot = (id ^ (id >>> 15)) & mask;
		while (stamps[slot] == generation) {
			if (keys[slot] == id) return true;
			slot = (slot + 1) & mask;
		}
		return false;
	}

	/** Adds `id` and returns whether it was not already present. */
	public function add(id:Int):Bool {
		var slot = (id ^ (id >>> 15)) & mask;
		while (stamps[slot] == generation) {
			if (keys[slot] == id) return false;
			slot = (slot + 1) & mask;
		}
		if ((used + 1) * 2 > mask + 1) {
			grow();
			return add(id);
		}
		keys[slot] = id;
		stamps[slot] = generation;
		used++;
		return true;
	}

	public function clear():Void {
		generation++;
		used = 0;
	}

	public function count():Int return used;

	/** Repair the following probe cluster in place; deletion needs no tombstones or allocations. */
	public function remove(id:Int):Bool {
		var slot = (id ^ (id >>> 15)) & mask;
		while (stamps[slot] == generation) {
			if (keys[slot] == id) {
				stamps[slot] = 0;
				used--;
				var next = (slot + 1) & mask;
				while (stamps[next] == generation) {
					var key = keys[next];
					stamps[next] = 0;
					used--;
					add(key);
					next = (next + 1) & mask;
				}
				return true;
			}
			slot = (slot + 1) & mask;
		}
		return false;
	}

	function grow():Void {
		var oldKeys = keys, oldStamps = stamps, oldGeneration = generation;
		var size = (mask + 1) * 2;
		keys = [for (_ in 0...size) 0];
		stamps = [for (_ in 0...size) 0];
		mask = size - 1;
		generation = 1;
		used = 0;
		for (index in 0...oldKeys.length) if (oldStamps[index] == oldGeneration) add(oldKeys[index]);
	}
}
