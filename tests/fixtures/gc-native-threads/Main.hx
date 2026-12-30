// Natives storing new values into old containers from several threads at once, for young collections
// (tests/integration/test-gc-native-threads.sh): maps of each key kind growing, shrinking and rehashing, arrays growing,
// inserting and sorting, anonymous objects gaining fields, strings built piece by piece, and one map all threads share.
// A store a native makes without the write barrier lets a young collection free a value an old container still holds,
// which the young verifier reports, and which the checks below see as a wrong label or a crash.
import runtime.DynamicAccess;
import std.thread.Mutex;
import std.thread.Thread;

class Item {
	public final id:Int;
	public final label:String;
	public var next:Null<Item>;

	public function new(id:Int) {
		this.id = id;
		label = "item" + id;
		next = null;
	}
}

class Worker {
	static inline final ROUNDS = 6;
	static inline final STORES = 1500;

	final base:Int;
	final names:Map<String, Item> = new Map();
	final numbers:Map<Int, Item> = new Map();
	final objects:Map<Item, Item> = new Map();
	final list:Array<Item> = [];
	final fields:Dynamic = {};
	final keys:Array<Item> = [];

	public function new(base:Int) {
		this.base = base;
		for (k in 0...64)
			keys.push(new Item(base + k));
	}

	static function check(item:Null<Item>, id:Int):Int {
		if (item == null)
			throw 'missing item $id';
		if (item.id != id || item.label != "item" + id)
			throw 'item $id reads as ${item.id} "${item.label}"';
		return 1;
	}

	public function run(shared:Map<Int, Item>, lock:Mutex):Int {
		var checked = 0;
		for (round in 0...ROUNDS) {
			for (k in 0...STORES) {
				var id = base + round * STORES + k;
				var item = new Item(id);
				item.next = new Item(id + 1);
				names.set(item.label, item);
				numbers.set(id, item);
				objects.set(keys[k % keys.length], item);
				if (k % 3 == 0)
					list.push(item);
				else
					list.insert(list.length >> 1, item);
				DynamicAccess.setField(fields, "f" + (k % 97), item);
				if (k % 5 == 0) {
					lock.acquire();
					shared.set(id, item);
					lock.release();
				}
				// removals make the maps rehash and move their entries
				if (k % 7 == 0) {
					names.remove("item" + (id - 3));
					numbers.remove(id - 3);
				}
			}
			list.sort((a, b) -> a.id - b.id);
			var text = new std.text.StringBuilder();
			for (item in list)
				if (item.id % 11 == 0)
					text.append(item.label);
			for (id in numbers.keys())
				checked += check(numbers.get(id), id) + check(names.get("item" + id), id);
			for (key in keys) {
				var item = objects.get(key);
				if (item != null)
					checked += check(item.next, item.id + 1);
			}
			var last = -1;
			for (item in list) {
				if (item.id < last)
					throw "list out of order";
				last = item.id;
				checked += check(item, item.id);
			}
			for (k in 0...97) {
				var item:Null<Item> = DynamicAccess.field(fields, "f" + k);
				if (item != null)
					checked += check(item, item.id);
			}
			if (text.byteLength() == 0)
				throw "no text built";
			// the next round stores into what is old by then
			if (list.length > 4000)
				list.splice(0, 2000);
		}
		return checked;
	}
}

class Main {
	static function main():Void {
		var shared:Map<Int, Item> = new Map(), lock = new Mutex();
		var threads = [for (t in 0...4) {
			var worker = new Worker(t * 1000000);
			Thread.spawn("gc.native." + t, () -> worker.run(shared, lock));
		}];
		var checked = 0;
		for (thread in threads)
			checked += thread.join();
		for (id in shared.keys())
			if (shared.get(id).id != id)
				throw 'shared item $id is wrong';
		println("natives checked " + checked);
	}
}
