#if !wasm
import std.memory.Collector;
import std.process.Environment;
import std.time.Instant;
#end

class BinNode {
	public final left:Null<BinNode>;
	public final right:Null<BinNode>;

	public function new(left:Null<BinNode>, right:Null<BinNode>) {
		this.left = left;
		this.right = right;
	}

	public function check():Int {
		var l = left, r = right;
		return l != null && r != null ? 1 + l.check() + r.check() : 1;
	}
}

class MerkleNode {
	public var hash:Null<Int>;

	final value:Null<Int>;
	final left:Null<MerkleNode>;
	final right:Null<MerkleNode>;

	public function new(value:Null<Int>, left:Null<MerkleNode>, right:Null<MerkleNode>) {
		this.value = value;
		this.left = left;
		this.right = right;
		this.hash = null;
	}

	public function calHash():Void {
		if (hash != null)
			return;
		var v = value;
		if (v != null) {
			hash = v;
			return;
		}
		var l = left, r = right;
		if (l != null && r != null) {
			l.calHash();
			r.calHash();
			var lh = l.hash, rh = r.hash;
			if (lh != null && rh != null)
				hash = lh + rh;
		}
	}

	public function check():Bool {
		if (hash == null)
			return false;
		if (value != null)
			return true;
		var l = left, r = right;
		return l != null && r != null && l.check() && r.check();
	}
}

typedef RecordNode = {
	var left:Null<RecordNode>;
	var right:Null<RecordNode>;
}

class Main {
	static function makeBin(depth:Int):BinNode
		return depth < 1 ? new BinNode(null, null) : new BinNode(makeBin(depth - 1), makeBin(depth - 1));

	static function makeMerkle(depth:Int):MerkleNode
		return depth < 1 ? new MerkleNode(1, null, null) : new MerkleNode(null, makeMerkle(depth - 1),
			makeMerkle(depth - 1));

	static function makeRecord(depth:Int):RecordNode
		return depth < 1 ? {left: null, right: null} : {left: makeRecord(depth - 1), right: makeRecord(depth - 1)};

	static function checkRecord(node:RecordNode):Int {
		var l = node.left, r = node.right;
		return l != null && r != null ? 1 + checkRecord(l) + checkRecord(r) : 1;
	}

	@:noInline static function runWorkload(scale:Int):Int {
		var total = 0;
		for (_ in 0...(64 * scale)) {
			var b = makeBin(12);
			total += b.check();
		}
		for (_ in 0...(48 * scale)) {
			var m = makeMerkle(11);
			m.calHash();
			var h = m.hash;
			if (m.check() && h != null)
				total += h;
		}
		for (_ in 0...(32 * scale)) {
			var r = makeRecord(11);
			total += checkRecord(r);
		}
		return total;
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
		println('BENCH trees checksum=$checksum allocs=$allocs alloc_bytes=$allocBytes median_ms=$medianMs');
	}
	#end
}
