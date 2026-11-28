// A structure pattern below a constructor or an array matches the part it stands for and binds its names, as in Haxe.
enum Shape {
	Named(item:{name:String, size:Int});
	Group(items:Array<{name:String, size:Int}>, tag:String);
	Empty;
}

class Main {
	static function describe(shape:Shape):String
		return switch shape {
			case Named({name: "big", size: size}): "big " + size;
			case Named({name: name, size: 0}): "empty " + name;
			case Named(item = {name: name}): name + " of " + item.size;
			case Group([{name: first}, {size: size}], tag): tag + ":" + first + "+" + size;
			case Group(_, tag): tag;
			case Empty: "none";
		}

	static function main() {
		Sys.println(describe(Named({name: "big", size: 7})));
		Sys.println(describe(Named({name: "box", size: 0})));
		Sys.println(describe(Named({name: "cup", size: 2})));
		Sys.println(describe(Group([{name: "a", size: 1}, {name: "b", size: 2}], "pair")));
		Sys.println(describe(Group([], "lone")));
		Sys.println(describe(Empty));
		var total = 0;
		switch [Named({name: "x", size: 4}), 3] {
			case [Named({size: size}), n]: total = size * n;
			case _:
		}
		Sys.println(total);
		var options:Array<Null<{label:String}>> = [{label: "on"}, null];
		for (option in options)
			switch option {
				case {
					label:label
				}
				: Sys.println(label);
				case null: Sys.println("null");
			}
	}
}
