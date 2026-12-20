// Four threads moving the nodes of a fixed population between the places that hold them while concurrent marks run
// (tests/integration/test-gc-concurrent-mark.sh): object fields, enum payloads, closures, anonymous objects, arrays
// shifted by insert and splice, maps, and a queue the threads share. A move reads a node out of one place, clears or
// overwrites that place, and stores the node into another, often one the mark has already scanned: the pattern a
// snapshot-at-the-beginning barrier exists for. A barrier that misses the cleared place lets the collector free a node
// that is still held, which the checks below see as a wrong field, or the final count as a lost or duplicated node.
// Garbage between moves keeps collections coming. With GC_CM_TOGGLE=1 concurrent marking starts off and the main thread
// turns it on over the heap the population already fills, then off and on again while the threads move nodes: off
// dropping the mark under way when there is one, on again with the mark workers already running.
import std.memory.Collector;
import std.process.Environment;
import std.thread.Mutex;
import std.thread.Thread;
import std.time.Clock;

class Node {
	public final id:Int;
	public final label:String;
	public final check:Int;
	public final payload:Array<Int>;
	public var link:Null<Node>;

	public function new(id:Int) {
		this.id = id;
		label = "n" + id;
		check = id * 7919 + 13;
		payload = [for (k in 0...(id % 5) + 1) id + k];
		link = null;
	}

	public function verify():Int {
		if (label != "n" + id || check != id * 7919 + 13 || payload.length != (id % 5) + 1)
			throw 'node $id is corrupt: "$label" $check ${payload.length}';
		for (k in 0...payload.length)
			if (payload[k] != id + k)
				throw 'node $id payload $k reads ${payload[k]}';
		return 1;
	}
}

enum Box {
	Empty;
	One(node:Node);
	Pair(tag:Int, node:Node);
}

class Holder {
	public var a:Null<Node> = null;
	public var b:Null<Node> = null;
	public var box:Box = Empty;
	public var fn:Null<() -> Node> = null;
	public var anon:Dynamic = {};

	public function new() {}
}

class Shared {
	public static final lock = new Mutex();
	public static final queue:Array<Node> = [];
}

class Worker {
	static inline final HOLDERS = 512;
	static inline final PLACES = 7;

	final first:Int;
	final count:Int;
	final holders:Array<Holder> = [];
	final bag:Array<Node> = [];
	final map:Map<Int, Node> = new Map();
	var seed:Int;
	var garbage:Array<Dynamic> = [];

	public function new(first:Int, count:Int) {
		this.first = first;
		this.count = count;
		seed = first + 12345;
		for (_ in 0...HOLDERS)
			holders.push(new Holder());
		for (id in first...first + count)
			put(new Node(id));
	}

	inline function random(n:Int):Int {
		seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF;
		return (seed >> 8) % n;
	}

	// Takes a node out of a random place, leaving the place empty; null when the place held none.
	function take():Null<Node> {
		var h = holders[random(HOLDERS)];
		switch random(PLACES) {
			case 0:
				var n = h.a;
				h.a = null;
				return n;
			case 1:
				var n = h.b;
				h.b = h.a;
				h.a = null;
				return n;
			case 2:
				switch h.box {
					case One(n):
						h.box = Empty;
						return n;
					case Pair(_, n):
						h.box = Empty;
						return n;
					case Empty:
						return null;
				}
			case 3:
				var f = h.fn;
				h.fn = null;
				return f == null ? null : f();
			case 4:
				var n:Null<Node> = h.anon.node;
				h.anon.node = null;
				return n;
			case 5:
				if (bag.length == 0)
					return null;
				// splice shifts the rest of the array over the slot it removes
				return bag.splice(random(bag.length), 1)[0];
			default:
				for (id in map.keys()) {
					var n = map.get(id);
					map.remove(id);
					return n;
				}
				return null;
		}
	}

	// Stores a node into a random place; what the place held moves to the bag.
	function put(n:Node):Void {
		var h = holders[random(HOLDERS)];
		switch random(PLACES) {
			case 0:
				if (h.a != null)
					bag.push(h.a);
				h.a = n;
			case 1:
				if (h.b != null)
					bag.push(h.b);
				h.b = n;
			case 2:
				switch h.box {
					case One(old) | Pair(_, old):
						bag.push(old);
					case Empty:
				}
				h.box = random(2) == 0 ? One(n) : Pair(n.id, n);
			case 3:
				var f = h.fn;
				if (f != null)
					bag.push(f());
				h.fn = () -> n;
			case 4:
				var old:Null<Node> = h.anon.node;
				if (old != null)
					bag.push(old);
				h.anon.node = n;
			case 5:
				bag.insert(bag.length == 0 ? 0 : random(bag.length), n);
			default:
				var old = map.get(n.id);
				if (old != null)
					throw 'node ${n.id} is held twice';
				map.set(n.id, n);
		}
	}

	// Every node this worker holds, checked; the ids are added to `seen`.
	public function verify(seen:Array<Int>):Int {
		var checked = 0;
		function see(n:Null<Node>) {
			if (n == null)
				return;
			checked += n.verify();
			seen.push(n.id);
			if (n.link != null)
				n.link.verify();
		}
		for (h in holders) {
			see(h.a);
			see(h.b);
			switch h.box {
				case One(n) | Pair(_, n):
					see(n);
				case Empty:
			}
			var f = h.fn;
			if (f != null)
				see(f());
			see(h.anon.node);
		}
		for (n in bag)
			see(n);
		for (id in map.keys())
			see(map.get(id));
		return checked;
	}

	public function run(rounds:Int, moves:Int):Int {
		var checked = 0;
		for (_ in 0...rounds) {
			for (k in 0...moves) {
				var n = take();
				if (n == null)
					continue;
				// a node is often replaced by a copy, its old self garbage
				if (random(8) == 0) {
					var copy = new Node(n.id);
					copy.link = n.link;
					n = copy;
				}
				if (random(16) == 0)
					n.link = new Node(n.id);
				if (random(64) == 0) {
					Shared.lock.acquire();
					Shared.queue.push(n);
					var front = Shared.queue.shift(); // never empty: n was just pushed
					if (front != null)
						n = front;
					Shared.lock.release();
				}
				put(n);
				// garbage, some of it pointing at live nodes
				garbage.push([n, {node: n, text: "g" + k}, [k, k + 1, k + 2]]);
				if (garbage.length > 256)
					garbage = [];
			}
			var seen = [];
			checked += verify(seen);
		}
		return checked;
	}
}

class Main {
	// Only the old box holds the node at the snapshot. Its replacement was allocated during
	// marking and will not be scanned. Dynamic keeps the enum boxed even in optimized builds.
	static function replaceBoxes():Void {
		var holders = [for (id in 0...65536) {
			var holder = new Holder();
			holder.anon = Pair(0, new Node(id));
			holder;
		}];
		if (!Collector.setConcurrentMark(true))
			throw "concurrent marking did not turn on";
		for (_ in 0...24)
			for (holder in holders)
				switch (cast holder.anon:Box) {
					case Pair(tag, node): holder.anon = Pair(tag + 1, node);
					case _: throw "lost box";
				}
		for (id in 0...holders.length)
			switch (cast holders[id].anon:Box) {
				case Pair(24, node) if (node.id == id): node.verify();
				case _: throw 'corrupt box $id';
			}
		println("verified replacement boxes");
	}

	static function main():Void {
		if (Environment.variable("GC_CM_REBOX") == "1")
			return replaceBoxes();
		var args = Environment.arguments();
		var rounds = args.length > 0 ? Int.parse(args[0]).unwrapOr(20) : 20;
		var moves = args.length > 1 ? Int.parse(args[1]).unwrapOr(20000) : 20000;
		var perThread = 4000, threads = 4;
		var workers = [for (t in 0...threads) new Worker(t * perThread, perThread)];
		// the queue starts with nodes of its own, so a handoff always finds one
		for (id in threads * perThread...threads * perThread + 16)
			Shared.queue.push(new Node(id));
		var toggle = Environment.variable("GC_CM_TOGGLE") == "1";
		if (toggle && !Collector.setConcurrentMark(true))
			throw "concurrent marking did not turn on";
		var running = [for (t in 0...threads) {
			var worker = workers[t];
			Thread.spawn("gc.cm." + t, () -> worker.run(rounds, moves));
		}];
		if (toggle)
			for (step in 0...12) {
				Clock.sleep(0.02);
				var on = step % 2 == 1;
				if (Collector.setConcurrentMark(on) != on || Collector.concurrentMark() != on)
					throw 'concurrent marking did not turn ${on ? "on" : "off"}';
			}
		var checked = 0;
		for (thread in running)
			checked += thread.join();
		// every node is held exactly once at the end
		var seen = [];
		for (worker in workers)
			worker.verify(seen);
		for (n in Shared.queue) {
			n.verify();
			seen.push(n.id);
		}
		var total = threads * perThread + 16;
		if (seen.length != total)
			throw 'held ${seen.length} nodes, expected $total';
		seen.sort((a, b) -> a - b);
		for (k in 0...total)
			if (seen[k] != k)
				throw 'node $k is missing or held twice';
		println('concurrent mark: $total nodes held once each, $checked checks in rounds');
	}
}
