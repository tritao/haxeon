// A structure below a constructor or in a tuple never matches a null part: the case is passed over, as in Haxe.
enum Shape {
	Labeled(item:Null<{label:String}>, size:Int);
	Plain;
}

class Main {
	static function shape(value:Shape):String
		return switch value {
			case Labeled({label: label}, 0): label + " empty";
			case Labeled({label: label}, size): label + " " + size;
			case Labeled(null, size): "unlabeled " + size;
			case Plain: "plain";
		}

	static function tuple(option:Null<{label:String}>, n:Int):String
		return switch [option, n] {
			case [{label: "x"}, _]: "x";
			case [{label: label}, 0]: label + " zero";
			case [{label: label}, n]: label + " " + n;
			case [null, _]: "null";
		}

	static function statement(option:Null<{label:String}>, n:Int):String {
		var result = "";
		switch [option, n] {
			case [{label: label}, 1]:
				result = "one " + label;
			case [other, _]:
				result = other == null ? "null" : "other " + other.label;
		}
		return result;
	}

	static function main() {
		Sys.println(shape(Labeled({label: "box"}, 0)));
		Sys.println(shape(Labeled({label: "box"}, 3)));
		Sys.println(shape(Labeled(null, 0)));
		Sys.println(shape(Labeled(null, 2)));
		Sys.println(shape(Plain));
		Sys.println(tuple({label: "x"}, 5));
		Sys.println(tuple({label: "on"}, 0));
		Sys.println(tuple({label: "on"}, 2));
		Sys.println(tuple(null, 0));
		Sys.println(tuple(null, 4));
		Sys.println(statement({label: "a"}, 1));
		Sys.println(statement({label: "b"}, 2));
		Sys.println(statement(null, 1));
	}
}
