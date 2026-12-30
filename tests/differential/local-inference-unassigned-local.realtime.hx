// `var x;` takes its type from the value first assigned to it, wherever that is, as in Haxe.
class Box {
	public final label:String;

	public function new(label:String)
		this.label = label;
}

class Main {
	static function name(flag:Bool):String {
		var name;
		if (flag)
			name = "left";
		else
			name = "right";
		return name;
	}

	static function main():Void {
		println(name(true) + " " + name(false));

		var box;
		box = new Box("abc");
		println(box.label.byteLength());

		var count;
		count = 0;
		for (i in 0...5)
			count += i;
		println(count);

		var total;
		total = 0.5;
		total += 2;
		println(total);

		var pick;
		var later = () -> pick = "from a lambda";
		pick = "first";
		later();
		println(pick);
	}
}
