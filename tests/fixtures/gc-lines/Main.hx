import std.bytes.Bytes;
import std.regex.Regex;

class SmallObj {
	public var tag:Int;
	public var next:Null<SmallObj>;
	public var payload:Null<Bytes>;

	public function new(tag:Int, next:Null<SmallObj>, payload:Null<Bytes>) {
		this.tag = tag;
		this.next = next;
		this.payload = payload;
	}
}

// Small and medium blocks (8 B to 8192 B, pointer-free Bytes, typed objects and pointer arrays) kept and dropped at
// random between collections, each stamped with its slot and checked when dropped and at the end: test-gc-lines.sh
// runs it on line pages with HL_GC_LINES_VERIFY=1.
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
		var keptObjs:Array<Null<SmallObj>> = [for (_ in 0...SLOTS) null];
		var keptRegex:Array<Null<Regex>> = [for (_ in 0...64) null];
		var seed = 12345, checked = 0;
		for (step in 0...400000) {
			seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF;
			if ((step & 255) == 0) {
				// Exercise MEM_KIND_FINALIZER blocks on line pages (a Regex allocates finalizer-backed pcre2 handles).
				var rslot = (step >> 8) & 63;
				var r = keptRegex[rslot];
				if (r != null && r.find("aaabbb") == null)
					throw 'a kept finalizer-backed Regex failed (slot $rslot, step $step)';
				keptRegex[rslot] = Regex.compile("a+b+").unwrap();
			}
			var slot = (seed >> 4) % SLOTS;
			var bytes = kept[slot];
			if (bytes != null) {
				if (!intact(bytes, slot))
					throw 'a kept block changed (slot $slot, step $step)';
				var obj = keptObjs[slot];
				if (obj == null || obj.tag != slot || obj.payload != bytes)
					throw 'a kept object changed (slot $slot, step $step)';
				checked++;
				kept[slot] = null;
				keptObjs[slot] = null;
			} else {
				// Mix small (8..256 B, via line TLABs) and medium (264..8192 B, via overflow cursor) blocks
				var size = ((seed >> 28) & 1) == 0 ? 8 + ((seed >> 12) % 249) : 264 + ((seed >> 12) % (8192 - 264 + 1));
				var created = Bytes.alloc(size);
				stamp(created, slot);
				kept[slot] = created;
				var prev = keptObjs[(slot + 1) % SLOTS];
				keptObjs[slot] = new SmallObj(slot, prev, created);
			}
		}
		for (slot in 0...SLOTS) {
			var bytes = kept[slot];
			if (bytes != null) {
				if (!intact(bytes, slot))
					throw 'a kept block changed (slot $slot, at the end)';
				var obj = keptObjs[slot];
				if (obj == null || obj.tag != slot || obj.payload != bytes)
					throw 'a kept object changed (slot $slot, at the end)';
			}
		}
		println("blocks checked " + checked);
	}
}
