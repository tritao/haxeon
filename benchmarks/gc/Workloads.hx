import std.process.Environment;

// Deterministic heap traffic. The Python runner checks the numeric result of each workload.
class Cell {
	public var next:Null<Cell>;
	public var value:Int;

	public function new(next:Null<Cell>, value:Int) {
		this.next = next;
		this.value = value;
	}
}

class Workloads {
	static function chain(n:Int, seed:Int):Null<Cell> {
		var head:Null<Cell> = null;
		for (i in 0...n)
			head = new Cell(head, (seed + i) & 255);
		return head;
	}

	static function check(head:Null<Cell>):Int {
		var sum = 0;
		while (head != null) {
			sum += head.value;
			head = head.next;
		}
		return sum;
	}

	static function run(mode:String):Int {
		// Slots simulate a request cache or frame state. Replacing a slot writes a young reference
		// into a surviving object. The persistent graph is read after all the temporary work.
		var slots = [for (i in 0...256) new Cell(null, i)];
		var graph = mode == "persistent" ? chain(524288, 0) : null;
		var sum = 0;
		for (round in 0...4096) {
			var batch = chain(4096, round);
			sum = (sum + check(batch)) % 1000000007;
			var slot = slots[round & 255];
			switch mode {
				case "mixed":
					// Survive several intervals, then release a whole cohort.
					slot.next = batch;
				case "requests":
					// Most request state dies immediately. Each cache entry keeps a small result.
					slot.next = chain(256, round);
					if (round >= 256)
						sum += check(slots[(round + 1) & 255].next);
				case "frames":
					// Retain a small scene update and request a collection at regular frame boundaries.
					slot.next = chain(256, round);
					if ((round & 63) == 63)
						std.memory.Collector.collect();
			}
		}
		for (slot in slots)
			sum += check(slot.next);
		return sum + check(graph);
	}

	public static function main() {
		println(run(Environment.arguments()[0]));
	}
}
