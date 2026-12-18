class SharedCell {
	public var left:Null<SharedCell>;
	public var right:Null<SharedCell>;
	public var common:Null<SharedCell>;
	public var value:Int;

	public function new(previous:Null<SharedCell>, common:Null<SharedCell>, value:Int) {
		left = previous;
		right = previous;
		this.common = common;
		this.value = value;
	}
}

// These classes occupy five words on 64-bit targets, but only SharedLink
// has a pointer in the last word. It is the only path to its subgraph.
class SharedLink {
	public var size:Int;
	public var next:Null<SharedLink>;
	public var index:Int;
	public var root:SharedCell;

	public function new(size:Int, next:Null<SharedLink>, index:Int, root:SharedCell) {
		this.size = size;
		this.next = next;
		this.index = index;
		this.root = root;
	}
}

function makeGraph(size:Int):SharedCell {
	var common = new SharedCell(null, null, 42);
	common.left = common;
	common.right = common;
	common.common = common;
	var root:Null<SharedCell> = null;
	for (i in 0...size)
		root = new SharedCell(root, common, i);
	return root != null ? root : common;
}

function main():Int {
	var size = 30000;
	var links:Null<SharedLink> = null;
	for (i in 0...128)
		links = new SharedLink(i + 1, links, i, makeGraph(i + 1));
	var root = makeGraph(size);
	for (round in 0...16) {
		#if !wasmgc
		std.memory.Collector.collectFully();
		#end
		var link = links;
		for (i in 0...128) {
			if (link == null || link.index != 127 - i || link.root.value != link.size - 1 || link.root.common == null
				|| link.root.common.value != 42)
				return 5;
			link = link.next;
		}
		var common = root.common;
		if (common == null || common.value != 42 || common.left != common || common.right != common
			|| common.common != common)
			return 1;
		var cursor:Null<SharedCell> = root;
		var count = 0;
		var checksum = 0;
		while (cursor != null) {
			if (cursor.left != cursor.right || cursor.common != common || cursor.value != size - count - 1)
				return 2;
			checksum ^= cursor.value;
			cursor = cursor.left;
			count++;
		}
		if (count != size || checksum != 0)
			return 3;
		var garbage:Array<SharedCell> = [];
		for (i in 0...10000)
			garbage.push(new SharedCell(null, common, i));
		if (garbage.length != 10000)
			return 4;
	}
	return 42;
}
