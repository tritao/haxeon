// A strict class's field under `@:nullSafety(Off)` may be null, so a use of it keeps its null check: a build that releases
// declaration expressions after typing must still know the field opted out.
class Item {
	public final size:Int;

	public function new(size:Int)
		this.size = size;

	public function doubled():Int
		return size * 2;
}

class Holder {
	@:nullSafety(Off) public var item:Item;
	public final kept:Item;

	public function new()
		kept = new Item(3);
}

/** 1 when `use` throws a null access that `catch (e:haxe.Exception)` catches. */
function throws(use:() -> Void):Int {
	try {
		use();
	} catch (e:haxe.Exception) {
		return 1;
	}
	return 0;
}

function main():Int {
	var holder = new Holder();
	if (holder.kept.doubled() != 6)
		return 1;
	var unset = throws(() -> holder.item.doubled()) + throws(() -> {
		var size = holder.item.size;
		if (size == 0)
			return;
	});
	holder.item = new Item(4);
	return unset == 2 && holder.item.doubled() == 8 ? 42 : 2;
}
