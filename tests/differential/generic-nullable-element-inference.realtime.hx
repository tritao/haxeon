// A generic `Array<Null<T>>` argument takes an array of a class, of strings or of `Null<Int>`, binding `T` to the element
// type as Haxe does: `Null<T>` meets a value that is not nullable too.
class Block {
	public var id:Int;

	public function new(id)
		this.id = id;
}

class Main {
	static function count<T>(a:Array<Null<T>>):Int {
		var n = 0;
		for (x in a)
			if (x != null)
				n++;
		return n;
	}

	static function first<T>(a:Array<Null<T>>):Null<T>
		return a.length > 0 ? a[0] : null;

	static function orNull<T>(value:Null<T>):Array<Null<T>>
		return [value, null];

	static function main() {
		var blocks:Array<Block> = [new Block(1), null, new Block(3)];
		println(count(blocks));
		var b = first(blocks);
		if (b != null)
			println(b.id);
		var names = ["a", null];
		println(count(names));
		var nullable:Array<Null<Int>> = [1, null];
		println(count(nullable));
		println(first(nullable));
		var empty:Array<Block> = [];
		println(first(empty) == null);
		println(count([new Block(2)]));
		println(count(orNull(new Block(9))));
		println(orNull(4));
		println(orNull("s").length);
	}
}
