import std.Exception;
struct StoredInset {
	public var left:Float;
	public var right:Float;
	public function new(left:Float, right:Float) {
		this.left = left;
		this.right = right;
	}
}

struct StoredStyle {
	public var width:Float;
	public var order:Int;
	public var inset:StoredInset;
	public var label:String;
	public function new(width:Float, order:Int) {
		this.width = width;
		this.order = order;
		inset = StoredInset(1.0, 2.0);
		label = "style";
	}
}

class StoredBase {
	public var style:StoredStyle;
	public function new() style = StoredStyle(0.0, 0);
}

class StoredHolder extends StoredBase {
	public var other:StoredStyle;
	public var total:Float = 0.0;
	public function new() {
		super();
		other = StoredStyle(0.0, 0);
	}

	@:noInline public function store(value:StoredStyle):Void
		other = value;

	/** Into a field its base declares. */
	@:noInline public function storeInBase(value:StoredStyle):Void
		style = value;

	@:noInline public function storeIf(flag:Bool, value:StoredStyle):Void
		if (flag) other = value;

	@:noInline public function storeAndRead(value:StoredStyle):Void {
		other = value;
		total += value.width + value.inset.right;
	}

	@:noInline public function storeTwice(value:StoredStyle):Void {
		style = value;
		other = value;
	}

	@:noInline public function storeMaybe(?value:StoredStyle):Void
		if (value != null) other = value;

	@:noInline public function storeGuarded(value:StoredStyle):Void
		try {
			other = value;
			if (value.order < 0) throw new Exception("negative");
		} catch (error:Exception) {
			total = error.message == "negative" ? -1.0 : -2.0;
		}
}

struct StoredOuter {
	public var inner:StoredStyle;
	public var count:Int;
	public function new() {
		inner = StoredStyle(0.0, 0);
		count = 0;
	}

	@:noInline public function setInner(value:StoredStyle):Void {
		inner = value;
		count++;
	}
}

@:noInline function swapInto(target:StoredOuter, value:StoredStyle):StoredOuter {
	target.inner = value;
	return target;
}

/**
 * A function that stores a struct argument whole into a field of that struct's type copies it there: the argument reaches it as
 * its slots, without a box, and the field keeps its own copy.
 */
function main():Int {
	var holder = new StoredHolder(), value = StoredStyle(3.0, 1);
	holder.store(value);
	value.width = 9.0;
	value.inset.right = 7.0;
	if (holder.other.width != 3.0 || holder.other.inset.right != 2.0 || holder.other.label != "style") return 1;
	holder.storeInBase(value);
	if (holder.style.width != 9.0 || holder.style.inset.right != 7.0) return 2;
	holder.storeIf(false, StoredStyle(5.0, 5));
	if (holder.other.order != 1) return 3;
	holder.storeIf(true, StoredStyle(5.0, 5));
	if (holder.other.order != 5) return 4;
	holder.storeAndRead(StoredStyle(4.0, 2));
	if (holder.other.width != 4.0 || holder.total != 6.0) return 5;
	holder.storeTwice(StoredStyle(6.0, 3));
	holder.style.order = 30;
	if (holder.other.order != 3 || holder.style.order != 30) return 6;
	holder.storeMaybe();
	if (holder.other.order != 3) return 7;
	holder.storeMaybe(StoredStyle(8.0, 8));
	if (holder.other.order != 8) return 8;
	holder.storeGuarded(StoredStyle(1.0, -1));
	if (holder.other.order != -1 || holder.total != -1.0) return 9;
	var outer = StoredOuter();
	outer.setInner(StoredStyle(2.0, 4));
	if (outer.inner.order != 4 || outer.count != 1) return 10;
	var swapped = swapInto(outer, StoredStyle(1.5, 6));
	if (swapped.inner.order != 6 || outer.inner.order != 4) return 11;
	#if !wasm
	var reused = StoredStyle(1.0, 0);
	var before = std.memory.Collector.allocatedBytes();
	for (index in 0...1024) {
		reused.order = index;
		holder.store(reused);
		holder.storeInBase(reused);
		holder.storeIf(index % 2 == 0, reused);
		holder.storeAndRead(reused);
		holder.storeTwice(reused);
		holder.storeMaybe();
		holder.storeMaybe(reused);
	}
	var allocated = std.memory.Collector.allocatedBytes() - before;
	if (allocated != 0) {
		println('storing struct arguments allocated $allocated bytes');
		return 12;
	}
	if (holder.other.order != 1023) return 13;
	#end
	return 42;
}
