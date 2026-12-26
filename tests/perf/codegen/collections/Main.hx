import std.bytes.Bytes;
#if !wasm
import std.memory.Collector;
import std.process.Environment;
import std.time.Instant;
#end

class ListNode {
	public var key:Int;
	public var value:Int;
	public var prev:Null<ListNode>;
	public var next:Null<ListNode>;

	public function new(key:Int, value:Int) {
		this.key = key;
		this.value = value;
		this.prev = null;
		this.next = null;
	}
}

class LruCache {
	final capacity:Int;
	final lookup:Map<Int, ListNode> = [];
	var head:Null<ListNode> = null;
	var tail:Null<ListNode> = null;
	var length:Int = 0;

	public function new(capacity:Int) {
		this.capacity = capacity;
	}

	function unlink(node:ListNode):Void {
		var p = node.prev, n = node.next;
		if (p != null)
			p.next = n;
		else
			head = n;
		if (n != null)
			n.prev = p;
		else
			tail = p;
		node.prev = null;
		node.next = null;
	}

	function append(node:ListNode):Void {
		var t = tail;
		if (t == null) {
			head = node;
			tail = node;
		} else {
			t.next = node;
			node.prev = t;
			tail = node;
		}
		node.next = null;
	}

	public function get(key:Int):Null<Int> {
		var node = lookup.get(key);
		if (node == null)
			return null;
		unlink(node);
		append(node);
		return node.value;
	}

	public function put(key:Int, value:Int):Void {
		var existing = lookup.get(key);
		if (existing != null) {
			existing.value = value;
			unlink(existing);
			append(existing);
			return;
		}
		if (length == capacity) {
			var oldest = head;
			if (oldest != null) {
				lookup.remove(oldest.key);
				unlink(oldest);
				oldest.key = key;
				oldest.value = value;
				append(oldest);
				lookup.set(key, oldest);
				return;
			}
		}
		var created = new ListNode(key, value);
		append(created);
		lookup.set(key, created);
		length++;
	}
}

class Main {
	static function lcgNext(seed:Int):Int {
		var next = (1103515245 * seed + 12345) & 0x7fffffff;
		return next;
	}

	@:noInline static function runWorkload(scale:Int):Int {
		// 1. IntMap + doubly-linked list LRU simulation
		var cache = new LruCache(128), mod = 1280, s0 = 0, s1 = 1, hits = 0, misses = 0;
		var ops = 300000 * scale;
		for (_ in 0...ops) {
			s0 = lcgNext(s0);
			var k0 = s0 % mod;
			cache.put(k0, k0);
			s1 = lcgNext(s1);
			if (cache.get(s1 % mod) != null)
				hits++;
			else
				misses++;
		}

		// 2. StringMap aggregation over deterministic keys
		var keys = [for (i in 0...64) 'key_$i'];
		var freq:Map<String, Int> = [];
		for (i in 0...(60000 * scale)) {
			var k = keys[(i * 13 + 7) & 63];
			freq.set(k, (freq.get(k) ?? 0) + 1);
		}
		var mapSum = 0;
		for (k in keys)
			mapSum += freq.get(k) ?? 0;

		// 3. Bytes buffer transformation & Array sorting
		var buf = Bytes.alloc(4096);
		for (round in 0...(64 * scale))
			for (i in 0...buf.length)
				buf.set(i, ((i * 31 + round * 17) ^ (i >> 2)) & 255);
		var byteSum = 0;
		for (i in 0...buf.length)
			byteSum += buf.get(i);

		var arr = [for (i in 0...512)(i * 197 + 13) & 1023];
		arr.sort((a, b) -> a - b);
		var arrSum = arr[0] + arr[255] * 3 + arr[511] * 7;

		return hits * 17 + misses * 3 + mapSum + byteSum + arrSum;
	}

	#if wasm
	public static function main():Int
		return runWorkload(1);
	#else
	static function medianOf(values:Array<Float>):Float {
		for (i in 1...values.length) {
			var v = values[i], j = i - 1;
			while (j >= 0 && values[j] > v) {
				values[j + 1] = values[j];
				j--;
			}
			values[j + 1] = v;
		}
		return values[values.length >> 1];
	}

	public static function main():Void {
		var args = Environment.arguments(), scale = args.length > 0 && args[0] == "2" ? 2 : 1;
		var allocsBefore = Collector.allocations(),
			bytesBefore = Collector.allocatedBytes(),
			checksum = runWorkload(scale),
			allocs = Collector.allocations() - allocsBefore,
			allocBytes = Collector.allocatedBytes() - bytesBefore;
		var times:Array<Float> = [];
		for (_ in 0...5) {
			var t0 = Instant.now(), check = runWorkload(scale), elapsed = t0.elapsed() * 1000.0;
			if (check != checksum)
				throw 'checksum mismatch: $check != $checksum';
			times.push(elapsed);
		}
		var medianMs = Math.round(medianOf(times) * 100.0) / 100.0;
		println('BENCH collections checksum=$checksum allocs=$allocs alloc_bytes=$allocBytes median_ms=$medianMs');
	}
	#end
}
