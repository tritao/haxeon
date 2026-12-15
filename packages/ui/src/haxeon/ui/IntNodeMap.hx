package haxeon.ui;

/**
 * Open-addressed map from `Int` keys to non-null reference values without per-entry bucket allocations.
 * Uses linear probing with backward-shift deletion so long-lived tables never accumulate tombstones.
 */
public class IntNodeMap<T> {
	var slotKeys:Array<Int>;
	var values:Array<Null<T>>;
	var mask:Int;
	var count:Int = 0;

	public function new(capacity:Int = 256) {
		var size = 16;
		while (size < capacity)
			size <<= 1;
		slotKeys = [for (_ in 0...size) 0];
		values = [for (_ in 0...size) null];
		mask = size - 1;
	}

	public inline function size():Int return count;

	public function get(key:Int):Null<T> {
		var slot = (key ^ (key >>> 15)) & mask;
		while (true) {
			var v = values[slot];
			if (v == null) return null;
			if (slotKeys[slot] == key) return v;
			slot = (slot + 1) & mask;
		}
	}

	public function exists(key:Int):Bool {
		var slot = (key ^ (key >>> 15)) & mask;
		while (true) {
			if (values[slot] == null) return false;
			if (slotKeys[slot] == key) return true;
			slot = (slot + 1) & mask;
		}
	}

	public function set(key:Int, value:T):Void {
		if ((count + 1) * 2 > mask + 1) grow();
		var slot = (key ^ (key >>> 15)) & mask;
		while (true) {
			if (values[slot] == null) {
				slotKeys[slot] = key;
				values[slot] = value;
				count++;
				return;
			}
			if (slotKeys[slot] == key) {
				values[slot] = value;
				return;
			}
			slot = (slot + 1) & mask;
		}
	}

	public function remove(key:Int):Bool {
		var slot = (key ^ (key >>> 15)) & mask;
		while (true) {
			if (values[slot] == null) return false;
			if (slotKeys[slot] == key) {
				count--;
				var hole = slot;
				var next = (hole + 1) & mask;
				while (values[next] != null) {
					var home = (slotKeys[next] ^ (slotKeys[next] >>> 15)) & mask;
					var distNext = (next - home) & mask;
					var distHole = (next - hole) & mask;
					if (distNext >= distHole) {
						slotKeys[hole] = slotKeys[next];
						values[hole] = values[next];
						hole = next;
					}
					next = (next + 1) & mask;
				}
				values[hole] = null;
				return true;
			}
			slot = (slot + 1) & mask;
		}
	}

	public function clear():Void {
		if (count == 0) return;
		for (i in 0...values.length) values[i] = null;
		count = 0;
	}

	public function keys():Array<Int> {
		var out:Array<Int> = [];
		for (i in 0...values.length)
			if (values[i] != null) out.push(slotKeys[i]);
		return out;
	}

	public inline function forEachValue(visit:T->Void):Void {
		for (i in 0...values.length) {
			var v = values[i];
			if (v != null) visit(v);
		}
	}

	public inline function forEach(visit:(Int, T) -> Void):Void {
		for (i in 0...values.length) {
			var v = values[i];
			if (v != null) visit(slotKeys[i], v);
		}
	}

	function grow():Void {
		var oldKeys = slotKeys, oldValues = values;
		var nextSize = (mask + 1) * 2;
		slotKeys = [for (_ in 0...nextSize) 0];
		values = [for (_ in 0...nextSize) null];
		mask = nextSize - 1;
		count = 0;
		for (i in 0...oldValues.length) {
			var v = oldValues[i];
			if (v != null) set(oldKeys[i], v);
		}
	}
}
