struct SnapshotScalar {
	public final number:Int;
	public function new(number:Int) this.number = number;
	public function doubled():Int return number * 2;
	public function inspect(callback:Void->Void):Int {
		callback();
		return doubled();
	}
}
function makeScalar(number:Int):SnapshotScalar return new SnapshotScalar(number);
function noEffect():Void {}
struct SnapshotLabel {
	public final text:String;
	public function new(text:String) this.text = text;
}
struct SnapshotValue {
	public final number:Int;
	public final label:SnapshotLabel;
	public function new(number:Int, text:String) {
		this.number = number;
		label = new SnapshotLabel(text);
	}
	public function doubled():Int return number * 2;
	public function inspect(callback:Void->Void):Int {
		callback();
		return doubled() + label.text.byteLength();
	}
}
interface SnapshotSized {
	function size():Int;
}
struct SnapshotOffset {
	public final amount:Float;
	public function new(amount:Float) this.amount = amount;
}
struct SnapshotPair implements SnapshotSized {
	public final first:Int;
	public final second:Int;
	public final offset:SnapshotOffset;
	public function new(first:Int, second:Int) {
		this.first = first;
		this.second = second;
		offset = new SnapshotOffset(2);
	}
	public function size():Int return first + second;
	@:noInline function spread(count:Int):Int {
		var total = 0;
		for (index in 0...count)
			total += first + index + Math.trunc(offset.amount);
		return total;
	}
	@:noInline function counted(extra:Int):Int return second + extra;
	@:noInline public function mixed(count:Int):Int return spread(count) + counted(count);
	@:noInline function noticed(callback:Void->Void):Int {
		callback();
		return first;
	}
	@:noInline public function observed(callback:Void->Void):Int return noticed(callback) + counted(0);
}
struct SnapshotPart implements Equatable {
	public final first:Int;
	public final text:String;
}
/** Equality written by hand that compares a struct field with `==`, which calls the field's equality with it. */
struct SnapshotWhole implements Equatable {
	public final number:Int;
	public final part:SnapshotPart;
	public function new(number:Int, text:String) {
		this.number = number;
		part = new SnapshotPart(number, text);
	}
	@:noInline public function equals(other:SnapshotWhole):Bool return number == other.number && part == other.part;
}
class SnapshotHolder {
	public var latest:SnapshotSized;
	public function new(latest:SnapshotSized) this.latest = latest;
}
class SnapshotPairBox {
	public var pair:SnapshotPair;
	public function new(pair:SnapshotPair) this.pair = pair;
}
class SnapshotBox {
	public var value:SnapshotValue;
	public function new(value:SnapshotValue) this.value = value;
	public function getValue(ignored:Int):SnapshotValue return value;
}
class SnapshotEvents {
	public static var calls:Int = 0;
	public static function sideEffect():Int {
		calls++;
		return 0;
	}
	public static function reenter():Void {
		calls++;
		if (calls == 1 && makeValue(3).inspect(() -> {}) != 9) throw "reentry";
	}
}
function makeValue(number:Int):SnapshotValue return new SnapshotValue(number, "abc");
function copyValue(value:SnapshotValue):SnapshotValue return value;
@:nullSafety(Off)
function absentBox():SnapshotBox return null;
function makeReader(box:SnapshotBox):Void->SnapshotValue return () -> box.value;
function main():Int {
	var callback:Void->Void = noEffect, total = 0;
	var before = hostAllocatedBytes();
	for (i in 0...10000) total += makeScalar(21).inspect(callback);
	if (total != 420000 || hostAllocatedBytes() - before > 4096) return 7;
	var managed = makeValue(5);
	total = 0;
	before = hostAllocatedBytes();
	for (i in 0...10000) total += copyValue(managed).inspect(callback);
	if (total != 130000 || hostAllocatedBytes() - before > 4096) return 8;
	total = 0;
	before = hostAllocatedBytes();
	for (i in 0...10000) total += makeValue(5).inspect(callback);
	if (total != 130000 || hostAllocatedBytes() - before > 4096) return 10;
	// A copy out of an interface value, given to a method that calls two different ones on it, neither of which writes it.
	var held = new SnapshotHolder(new SnapshotPair(5, 2));
	total = 0;
	before = hostAllocatedBytes();
	for (i in 0...10000) total += (cast held.latest:SnapshotPair).mixed(2);
	if (total != 190000 || hostAllocatedBytes() - before > 4096) return 11;
	// The receiver's field passed to its equality is a copy of its slots: neither value is boxed.
	var whole = new SnapshotWhole(3, "abc"), same = new SnapshotWhole(3, "abc"), equal = 0;
	before = hostAllocatedBytes();
	for (i in 0...10000) if (whole == same) equal++;
	if (equal != 10000 || hostAllocatedBytes() - before > 4096) return 13;
	var box = new SnapshotBox(makeValue(4));
	var temporary = makeValue(5).inspect(() -> {
		box.value = makeValue(9);
	});
	if (temporary != 13 || box.value.number != 9) return 1;
	var reader:Void->SnapshotValue = makeReader(box);
	var indirect = reader().inspect(() -> {
		box.value = makeValue(6);
	});
	if (indirect != 21 || box.value.number != 6) return 2;
	var place = box.value.inspect(() -> {
		box.value = makeValue(8);
	});
	if (place != 19 || box.value.number != 8) return 3;
	// A place receiver is not fresh: the second call sees what the first one's callback stored there.
	var pairs = new SnapshotPairBox(new SnapshotPair(1, 1));
	if (pairs.pair.observed(() -> pairs.pair = new SnapshotPair(7, 4)) != 11 || pairs.pair.first != 7) return 12;
	if (makeValue(4).inspect(SnapshotEvents.reenter) != 11 || SnapshotEvents.calls != 1) return 4;
	try {
		makeValue(1).inspect(() -> {
			throw "expected";
		});
		return 5;
	}
	catch (error:Exception) if (error.message != "expected") return 6;
	#if !wasm
	SnapshotEvents.calls = 0;
	var caught = false;
	try absentBox().getValue(SnapshotEvents.sideEffect()) catch (_:Dynamic) caught = true;
	if (!caught || SnapshotEvents.calls != 1) return 9;
	#end
	return 42;
}

/** Bytes the collector has counted so far; Wasm counts none, so there every interval allocates nothing. */
function hostAllocatedBytes():std.Int64 {
	#if wasm
	return 0;
	#else
	return std.memory.Collector.allocatedBytes();
	#end
}
