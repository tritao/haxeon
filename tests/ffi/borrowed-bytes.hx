import BorrowedBytes;
import std.bytes.Bytes;
import std.memory.Collector;

/**
 * The bytes a C structure's pointer field borrows stay where the field points, through moving collections
 * (tests/integration/test-gc-borrowed-bytes.sh, with HL_GC_MOVE_STRESS). A structure's storage is not scanned, so the
 * collector never rewrites a pointer in it: data that moved would be read, or written, at its old address.
 */
class BorrowedBytesCheck {
	static inline final COUNT = 64;
	static inline final SIZE = 96;

	static function filled(seed:Int):Bytes {
		var bytes = Bytes.alloc(SIZE);
		for (index in 0...SIZE)
			bytes.set(index, seed + index & 0xff);
		return bytes;
	}

	static function holds(bytes:Bytes, seed:Int):Bool {
		for (index in 0...bytes.length)
			if (bytes.get(index) != (seed + index & 0xff))
				return false;
		return bytes.length > 0;
	}

	/** Fragments the heap, so that a collection has somewhere to move what is left. */
	static function churn():Void {
		var kept:Array<Bytes> = [];
		for (_ in 0...3) {
			for (index in 0...4000) {
				var bytes = filled(index + 1);
				if (index % 13 == 0)
					kept.push(bytes);
			}
			Collector.collectFully();
		}
	}

	public static function run():Int {
		var views = [for (index in 0...COUNT) {
			var view = new borrowed_view();
			view.set_data_bytes(filled(index));
			view;
		}];
		// Copies of a structure into another's fields.
		var pair = new borrowed_pair();
		pair.set_first(views[1]);
		pair.set_second(views[2]);
		churn();
		var failures = 0;
		for (index => view in views)
			if (!holds(view.get_data_bytes(), index))
				failures++;
		if (!holds(pair.get_first().get_data_bytes(), 1) || !holds(pair.get_second().get_data_bytes(), 2))
			failures++;
		println('borrowed bytes: ${failures == 0 ? "ok" : "$failures moved"}');
		return failures == 0 ? 42 : 1;
	}
}

function main():Int
	return BorrowedBytesCheck.run();
