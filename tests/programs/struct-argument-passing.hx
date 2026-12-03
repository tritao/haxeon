// Struct arguments (docs/design/STRUCTS.md, passing structs): a struct is passed as a copy, which the compiler may drop
// where the callee cannot tell. Each case below is a way a callee could tell a dropped copy from a kept one, and each must
// see the value as it was passed; and passing a struct down calls allocates nothing on HashLink.
struct Style {
	public var width:Int;
	public var height:Int;
	public var depth:Int;

	public function new(width:Int, height:Int, depth:Int) {
		this.width = width;
		this.height = height;
		this.depth = depth;
	}

	/** Reads its receiver through a callee that writes the array the receiver may be an element of. */
	@:noInline public function sumAfterWrite():Int
		return readAfterWrite(this);
}

var store:Array<Style> = [];
var calls = 0;
var kept:Array<Style> = [];

/** A chain that only reads its style, five calls deep, and stores elsewhere, as UI code does: no copy allocates. */
@:noInline function area1(style:Style):Int
	return area2(style);

@:noInline function area2(style:Style):Int
	return area3(style);

@:noInline function area3(style:Style):Int
	return area4(style);

@:noInline function area4(style:Style):Int
	return area5(style);

@:noInline function area5(style:Style):Int {
	calls++;
	return style.width * style.height * style.depth;
}

/** Reads `style` after the first stored style changed, which `style` may have been read from. */
@:noInline function readAfterWrite(style:Style):Int {
	store[0].width = 100;
	return style.width;
}

/** Writes its parameter: the caller's value must not change. */
@:noInline function widen(style:Style):Int {
	style.width = 99;
	return style.width;
}

/** Keeps its parameter: a later change to the caller's value must not reach it. */
@:noInline function keep(style:Style):Void
	kept.push(style);

/** Reads `style` after running `change`, which may write the caller's local `style` was passed from. */
@:noInline function readAfter(style:Style, change:() -> Void):Int {
	change();
	return style.width;
}

/** Passes its own parameter on to a callee that writes the array it was read from. */
@:noInline function forward(style:Style):Int
	return readAfterWrite(style);

/** Recursion through a read-only parameter. */
@:noInline function countDown(style:Style, steps:Int):Int
	return steps == 0 ? style.width : countDown(style, steps - 1);

/** Reads through a mutating method of its own copy. */
@:noInline function grownWidth(style:Style):Int {
	var copy = style;
	copy.width += 1;
	return copy.width;
}

function main():Int {
	var local = new Style(2, 3, 7);
	if (area1(local) != 42)
		return 1;
	#if !wasm
	var before = std.memory.Collector.allocatedBytes();
	#end
	for (_ in 0...64)
		if (area1(local) != 42)
			return 1;
	#if !wasm
	if (std.memory.Collector.allocatedBytes() != before)
		return 10;
	#end
	if (widen(local) != 99 || local.width != 2)
		return 2;
	keep(local);
	local.width = 5;
	if (kept[0].width != 2)
		return 3;
	store.push(new Style(1, 1, 1));
	if (readAfterWrite(store[0]) != 1)
		return 4;
	store[0].width = 1;
	if (store[0].sumAfterWrite() != 1)
		return 5;
	store[0].width = 1;
	var captured = new Style(3, 1, 1);
	if (readAfter(captured, () -> captured.width = 50) != 3)
		return 6;
	store[0].width = 1;
	if (forward(store[0]) != 1)
		return 7;
	if (countDown(local, 4) != 5)
		return 8;
	if (grownWidth(local) != 6 || local.width != 5)
		return 9;
	return 42;
}
