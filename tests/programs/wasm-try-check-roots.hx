// What a handler reads survives the collection a failed runtime check starts when it allocates its error. Each value here is
// a reference field of a local struct, which wasm32 keeps in a local of its own: it is assigned inside the try after the
// last call, and its only other reference is then dropped, so only the failing check's own roots keep it. wasm32 parity
// also runs it collecting at every allocation, where a freed block is reused at once.

class Label {
	public var code:Int;

	public function new(code:Int)
		this.code = code;
}

class Holder {
	public var label:Null<Label>;
	public var missing:Null<Label>;

	public function new(code:Int)
		label = new Label(code);
}

struct Kept {
	public var label:Null<Label>;
	public var other:Int = 0;
}

// Takes the blocks a collection freed, so a reference to one reads another value.
function reuse():Void
	for (_ in 0...16)
		new Label(100);

function read(kept:Null<Label>):Int
	return kept == null ? 0 : kept.code;

function bounds(holder:Holder, values:Array<Int>, index:Int):Int {
	var kept = new Kept(null);
	try {
		kept.label = holder.label;
		holder.label = null;
		return values[index];
	} catch (error:Dynamic) {
		reuse();
		return read(kept.label);
	}
}

function boundsWrite(holder:Holder, values:Array<Int>, index:Int):Int {
	var kept = new Kept(null);
	try {
		kept.label = holder.label;
		holder.label = null;
		values[index] = 1;
		return 0;
	} catch (error:Dynamic) {
		reuse();
		return read(kept.label);
	}
}

function nullAccess(holder:Holder):Int {
	var kept = new Kept(null);
	try {
		kept.label = holder.label;
		holder.label = null;
		return (cast holder.missing:Label).code;
	} catch (error:Dynamic) {
		reuse();
		return read(kept.label);
	}
}

function invalidCast(holder:Holder, value:Dynamic):Int {
	var kept = new Kept(null);
	try {
		kept.label = holder.label;
		holder.label = null;
		var flag:Bool = value;
		return flag ? 1 : 2;
	} catch (error:Dynamic) {
		reuse();
		return read(kept.label);
	}
}

// A check of an inner try that only an outer handler catches, after safepoints that left the value's slot empty.
function nested(values:Array<Int>):Int {
	var total = 0;
	for (round in 0...4) {
		var holder = new Holder(round + 1), kept = new Kept(null);
		try {
			try {
				kept.label = holder.label;
				holder.label = null;
				total += values[round + values.length];
			} catch (error:String) {
				return 0;
			}
		} catch (error:Dynamic) {
			reuse();
			total += read(kept.label);
		}
	}
	return total;
}

function main():Int {
	var values = [1, 2, 3];
	if (bounds(new Holder(11), values, 3) != 11)
		return 1;
	if (boundsWrite(new Holder(12), values, -1) != 12)
		return 2;
	if (nullAccess(new Holder(13)) != 13)
		return 3;
	if (invalidCast(new Holder(14), "no") != 14)
		return 4;
	return nested(values) == 10 ? 42 : 5;
}
