import std.bytes.Bytes;
import std.bytes.BytesView;
import std.memory.Arena;

/** Whether `action` throws an `Exception`. */
function throws(action:() -> Void):Bool {
	try {
		action();
	} catch (_:Exception) {
		return true;
	}
	return false;
}

struct Pair {
	public var tag:UInt8;
	public var value:Int;

	public function new(tag:UInt8, value:Int) {
		this.tag = tag;
		this.value = value;
	}
}

/** An abstract of `Bytes` whose own `view` is the one a call of it finds. */
abstract Packet(Bytes) {
	public inline function new(bytes:Bytes)
		this = bytes;

	public inline function view():Int
		return this.length;
}

@:noGc function sum(view:BytesView):Int {
	var total = 0;
	for (index in 0...view.length)
		total += view.get(index);
	return total;
}

function reads():Int {
	var bytes = Bytes.alloc(32);
	bytes.setInt32(2, -70000);
	bytes.setInt64(6, -5000000000);
	bytes.setFloat(14, 1.5);
	bytes.setDouble(18, -2.25);
	bytes.set(26, 0xFE);
	bytes.set(27, 0xFF);
	var view = bytes.view(2);
	if (view.length != 30 || view.isEmpty() || !bytes.view(32).isEmpty() || bytes.view().length != 32
		|| bytes.view(4, 6).length != 6)
		return 1;
	if (view.getInt32(0) != -70000 || view.getInt64(4) != -5000000000 || view.getFloat32(12) != 1.5
		|| view.getFloat64(16) != -2.25 || view.getInt16(24) != -2 || view.getUInt16(24) != 0xFFFE
		|| view.get(24) != 0xFE)
		return 2;
	// It reads the bytes, not a copy of them; `toBytes` copies.
	var copy = view.toBytes();
	bytes.set(2, 9);
	if (view.get(0) != 9 || copy.get(0) == 9 || copy.length != 30)
		return 3;
	var part = view.slice(24, 4);
	if (part.length != 4 || part.get(0) != 0xFE || sum(part) != 0xFE + 0xFF || view.slice(30, 0).length != 0)
		return 4;
	var target = Bytes.alloc(4);
	part.copyTo(1, target, 2, 1);
	if (target.get(2) != 0xFF || target.get(1) != 0 || target.get(3) != 0)
		return 5;
	bytes.setStruct(8, Pair(3, 1000));
	var pair:Pair = view.getStruct<Pair>(6);
	if (pair.tag != 3 || pair.value != 1000 || Bytes.ofString("a view").view(2).getString(0, 4) != "view")
		return 6;
	return Packet(bytes).view() == 32 ? 0 : 7;
}

function bounds():Int {
	var bytes = Bytes.alloc(8);
	for (failed in [
		throws(() -> bytes.view(-1)),
		throws(() -> bytes.view(9)),
		throws(() -> bytes.view(4, 5)),
		throws(() -> bytes.view(4, -1)),
		throws(() -> bytes.view(1, 2147483647)),
		throws(() -> BytesView.of(bytes, 1, 8)),
		throws(() -> bytes.view(4).get(4)),
		throws(() -> bytes.view(4).get(-1)),
		throws(() -> bytes.view(0, 4).getInt16(3)),
		throws(() -> bytes.view(0, 4).getInt32(1)),
		throws(() -> bytes.view(0, 4).getInt64(0)),
		throws(() -> bytes.view(0, 4).getFloat32(1)),
		throws(() -> bytes.view(0, 4).getFloat64(0)),
		throws(() -> bytes.view(0, 4).getStruct<Pair>(0)),
		throws(() -> bytes.view(0, 4).slice(2, 3)),
		throws(() -> bytes.view(0, 4).copyTo(0, Bytes.alloc(8), 0, 5)),
		throws(() -> bytes.view(0, 4).copyTo(0, Bytes.alloc(2), 0, 4))
	])
		if (!failed)
			return 11;
	return 0;
}

/** Arena memory and the memory of an array of structs, as bytes. */
function memory():Int {
	scoped var arena = Arena(64);
	var pairs = arena.alloc<Pair>(2);
	pairs.set(1, Pair(7, 0x01020304));
	var view = pairs.asView();
	if (view.length != 16 || view.get(8) != 7 || view.getInt32(12) != 0x01020304)
		return 21;
	var bytes = arena.allocBytes(12);
	bytes.setStruct(1, 0.5);
	bytes.setStruct(9, view.getStruct<UInt8>(8));
	if (bytes.asView().getFloat64(1) != 0.5 || bytes.get(9) != 7 || !throws(() -> bytes.setStruct(5, 0.5)))
		return 22;
	bytes.setBytes(0, view.slice(12, 4));
	if (bytes.asView().getInt32(0) != 0x01020304 || !throws(() -> bytes.setBytes(9, view.slice(12, 4))))
		return 23;
	#if !wasm
	var items = [Pair(1, 2), Pair(3, 4)], lane = BytesView.viewStructs(items);
	items[1].value = 5;
	if (lane.length != 16 || lane.getInt32(4) != 2 || lane.get(8) != 3 || lane.getInt32(12) != 5)
		return 24;
	#end
	return 0;
}

function main():Int {
	for (check in [reads, bounds, memory]) {
		var failure = check();
		if (failure != 0)
			return failure;
	}
	return 42;
}
