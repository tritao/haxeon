// A constructor from a module in a package in a nested structure pattern can fail, so the cases after it still match.
import model.Direction;

class Main {
	static function kind(parameter:Option<{direction:Direction, name:String}>):String
		return switch parameter {
			case Some({direction: Out, name: name}): "out " + name;
			case Some(_): "other";
			case None: "none";
		}

	static function main() {
		println(kind(Some({direction: Out, name: "a"})));
		println(kind(Some({direction: In, name: "b"})));
		println(kind(None));
	}
}

enum Option<T> {
	Some(v:T);
	None;
}
