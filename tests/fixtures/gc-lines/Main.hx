import haxe.io.Bytes;

// Medium pointer-free blocks of every size a line page holds, kept and dropped at random between collections, each
// stamped with its slot and checked when it is dropped and at the end: test-gc-lines.sh runs it on line pages.
class Main {
	static inline final SLOTS = 3000;

	static function stamp(bytes:Bytes, slot:Int):Void {
		for (i in 0...bytes.length)
			bytes.set(i, (slot * 31 + i) & 0xFF);
	}

	static function intact(bytes:Bytes, slot:Int):Bool {
		for (i in 0...bytes.length)
			if (bytes.get(i) != (slot * 31 + i) & 0xFF)
				return false;
		return true;
	}

	static function main():Void {
		var kept:Array<Null<Bytes>> = [for (_ in 0...SLOTS) null];
		var seed = 12345, checked = 0;
		for (step in 0...400000) {
			seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF;
			var slot = (seed >> 4) % SLOTS;
			var bytes = kept[slot];
			if (bytes != null) {
				if (!intact(bytes, slot))
					throw 'a kept block changed (slot $slot, step $step)';
				checked++;
				kept[slot] = null;
			} else {
				// 264 to 8192 bytes: past the fixed classes, within a line page
				var created = Bytes.alloc(264 + (seed >> 12) % (8192 - 264 + 1));
				stamp(created, slot);
				kept[slot] = created;
			}
		}
		for (slot in 0...SLOTS) {
			var bytes = kept[slot];
			if (bytes != null && !intact(bytes, slot))
				throw 'a kept block changed (slot $slot, at the end)';
		}
		Sys.println("blocks checked " + checked);
	}
}
