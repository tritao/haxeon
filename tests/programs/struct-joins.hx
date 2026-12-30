import std.Exception;
/**
 * A struct chosen between two values: each path's value is split into its fields, whatever blocks build it, so nothing is
 * allocated; and a value used after the choice stays a value of its own.
 */
struct JoinAxis implements Hashable {
	public var value:Int;
	public var min:Int;

	public function new(value:Int, min:Int) {
		this.value = value;
		this.min = min;
	}
}

struct JoinStyle {
	public var order:Int = 0;
	public var width:JoinAxis = JoinAxis(1, 2);
	public var grid:Null<JoinAxis> = null;

	public function new() {}

	public function sum():Int {
		var columns = grid;
		return order * 100 + width.value * 10 + width.min + (columns == null ? 0 : columns.value * 1000 + columns.min);
	}
}

class JoinHolder {
	public var style = JoinStyle();

	public function new() {}

	@:noInline public function setOptional(?value:JoinStyle):Void
		style = value == null ? JoinStyle() : value;

	@:noInline public function setCoalesced(?value:JoinStyle):Void
		style = value ?? JoinStyle();

	@:noInline public function setBranch(flag:Bool, value:JoinStyle):Void
		style = flag ? JoinStyle() : value;
}

/** Both the choice and the value it was made from are written after it. */
@:noInline function writeBoth(flag:Bool, order:Int):Int {
	var first = JoinStyle(), second = JoinStyle();
	first.order = order;
	if (order > 2)
		first.grid = JoinAxis(3, 4);
	second.order = order + 1;
	var chosen = flag ? first : second;
	chosen.width.value = 7;
	first.width.min = 5;
	second.order = 9;
	return chosen.sum() + first.sum() * 3 + second.sum() * 5;
}

/** One value made before the loop, chosen in it, written before the next choice. */
@:noInline function chooseInLoop(count:Int):Int {
	var kept = JoinStyle(), total = 0;
	for (index in 0...count) {
		kept.order += 1;
		if (index % 2 == 0)
			kept.grid = JoinAxis(index, 1);
		else
			kept.grid = null;
		var chosen = index % 3 == 0 ? JoinStyle() : kept;
		chosen.order += 10;
		chosen.width.min = index;
		total += chosen.sum() + kept.sum();
	}
	return total;
}

@:noInline function failWhen(flag:Bool):Void
	if (flag)
		throw new Exception("failed");

/** A handler reads the value the choice was made from. */
@:noInline function readInHandler(flag:Bool, fail:Bool):Int {
	var first = JoinStyle();
	first.order = 1;
	if (flag)
		first.grid = JoinAxis(2, 3);
	try {
		var chosen = flag ? first : JoinStyle();
		chosen.order = 6;
		first.width.value = 4;
		failWhen(fail);
		return chosen.sum();
	} catch (_:Exception)
		return first.sum();
}

function main():Int {
	var holder = JoinHolder(), given = JoinStyle();
	given.order = 4;
	given.grid = JoinAxis(5, 6);
	holder.setOptional(given);
	given.order = 8;
	if (holder.style.sum() != 5418)
		return 1;
	holder.setOptional();
	if (holder.style.sum() != 12)
		return 2;
	holder.setCoalesced(given);
	if (holder.style.sum() != 5818)
		return 3;
	holder.setCoalesced();
	if (holder.style.sum() != 12)
		return 4;
	holder.setBranch(false, given);
	if (holder.style.sum() != 5818)
		return 5;
	holder.setBranch(true, given);
	if (holder.style.sum() != 12)
		return 6;
	// Chosen, then the first and the second value, each with only its own writes.
	if (writeBoth(true, 3) != 3376 + (3004 + 315) * 3 + 912 * 5)
		return 7;
	if (writeBoth(false, 1) != 272 + 115 * 3 + 912 * 5)
		return 8;
	if (chooseInLoop(4) != expectedLoop(4))
		return 9;
	if (readInHandler(true, false) != 2615 || readInHandler(false, false) != 612)
		return 10;
	if (readInHandler(true, true) != 2145 || readInHandler(false, true) != 142)
		return 11;
	#if !wasm
	var before = std.memory.Collector.allocatedBytes();
	for (index in 0...1024) {
		given.order = index;
		holder.setOptional();
		holder.setOptional(given);
		holder.setCoalesced();
		holder.setCoalesced(given);
		holder.setBranch(index % 2 == 0, given);
	}
	if (std.memory.Collector.allocatedBytes() != before)
		return 12;
	#end
	return 42;
}

/** `chooseInLoop` in numbers alone. */
function expectedLoop(count:Int):Int {
	var order = 0, total = 0;
	for (index in 0...count) {
		order++;
		var grid = index % 2 == 0 ? index * 1000 + 1 : 0;
		total += index % 3 == 0 ? 1000 + 10 + index : (order + 10) * 100 + 10 + index + grid;
		total += order * 100 + 12 + grid;
	}
	return total;
}
