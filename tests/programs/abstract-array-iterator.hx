// An abstract over an Array whose iterator() is its representation's (`this.iterator()`), as haxe.CallStack's is: for-in
// and a direct call both iterate the Array, with the elements' own type, an enum's here.
enum Color {
	Red;
	Green(level:Int);
}

abstract Palette(Array<Color>) from Array<Color> {
	public function iterator():Iterator<Color>
		return this.iterator();
}

function main():Int {
	var palette:Palette = [Red, Green(3), Green(4)];
	var levels = 0;
	for (color in palette)
		switch color {
			case Green(level): levels += level;
			case Red:
		}
	var direct = palette.iterator(), count = 0;
	while (direct.hasNext()) {
		direct.next();
		count++;
	}
	var stack:haxe.CallStack = [haxe.CallStack.StackItem.Module("a"), haxe.CallStack.StackItem.Module("b")];
	var frames = 0;
	for (_ in stack)
		frames++;
	return levels == 7 && count == 3 && frames == 2 ? 42 : 1;
}
