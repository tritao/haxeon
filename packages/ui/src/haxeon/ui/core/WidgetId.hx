package haxeon.ui.core;

import haxeon.ui.core.RenderScope;

/** Stable 31-bit identity used to reconnect ephemeral widgets across frames. */
class WidgetId {
	/** The id as a number, stable across frames for the same key path. */
	public final value:Int;

	/** The id `value`; `BuildContext.id` and `KeyScope.widgetId` make the ids of keyed widgets. */
	public function new(value:Int) {
		if (value <= 0)
			throw new Exception("Widget IDs must be positive 31-bit values");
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
 * A set of integer IDs that allocates nothing per insert, removal, clear or walk. `Map<Int, Bool>` boxes its value on
 * every `set` and makes a key array each time its keys are walked, and these sets are filled and walked every frame.
 * Open addressing over slot arrays, with the members also kept densely in insertion order (a removal moves the last
 * member into the gap), so `at` walks them by index; `clear` bumps a generation instead of touching the slots.
 */
internal class IdSet {
	var keys:Array<Int> = [];
	var stamps:Array<Int> = [];

	/** For each slot of the current generation, its key's index in `members`. */
	var positions:Array<Int> = [];

	final members:Array<Int> = [];
	var generation:Int = 1;
	var mask:Int = 0;

	public function new(capacity:Int = 1024) {
		var size = 16;
		while (size < capacity) size <<= 1;
		allocateSlots(size);
	}

	public function has(id:Int):Bool return slotOf(id) >= 0;

	/** Adds `id` and returns whether it was not already present. */
	public function add(id:Int):Bool {
		if (slotOf(id) >= 0) return false;
		if ((members.length + 1) * 2 > mask + 1) grow();
		place(id, members.length);
		members.push(id);
		return true;
	}

	public function clear():Void {
		generation++;
		members.truncate(0);
	}

	public function count():Int return members.length;

	/**
	 * The member at `index`, below `count()`. Members keep their insertion order until a removal, which moves the last
	 * member into the removed one's place; one added while walking comes after the members already there.
	 */
	public inline function at(index:Int):Int return members[index];

	/** Replaces the contents of `target` with the members, for a walk during which the set may change. */
	public function copyTo(target:Array<Int>):Void {
		target.resize(members.length);
		for (index in 0...members.length) target[index] = members[index];
	}

	/** Repair the following probe cluster in place; deletion needs no tombstones or allocations. */
	public function remove(id:Int):Bool {
		var slot = slotOf(id);
		if (slot < 0) return false;
		var index = positions[slot], last = members[members.length - 1];
		members.resize(members.length - 1);
		if (index < members.length) {
			members[index] = last;
			positions[slotOf(last)] = index;
		}
		stamps[slot] = 0;
		var next = (slot + 1) & mask;
		while (stamps[next] == generation) {
			stamps[next] = 0;
			place(keys[next], positions[next]);
			next = (next + 1) & mask;
		}
		return true;
	}

	function slotOf(id:Int):Int {
		var slot = (id ^ (id >>> 15)) & mask;
		while (stamps[slot] == generation) {
			if (keys[slot] == id) return slot;
			slot = (slot + 1) & mask;
		}
		return -1;
	}

	/** Puts `id`, absent from the slots, in its first free slot, at `index` in `members`. */
	function place(id:Int, index:Int):Void {
		var slot = (id ^ (id >>> 15)) & mask;
		while (stamps[slot] == generation) slot = (slot + 1) & mask;
		keys[slot] = id;
		stamps[slot] = generation;
		positions[slot] = index;
	}

	function allocateSlots(size:Int):Void {
		keys = [for (_ in 0...size) 0];
		stamps = [for (_ in 0...size) 0];
		positions = [for (_ in 0...size) 0];
		mask = size - 1;
		generation = 1;
	}

	function grow():Void {
		allocateSlots((mask + 1) * 2);
		for (index in 0...members.length) place(members[index], index);
	}
}
