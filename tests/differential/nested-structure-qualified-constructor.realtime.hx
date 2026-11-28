// A constructor from a module in a package in a nested structure pattern can fail, so the cases after it still match.
import haxe.ds.Option;
import model.Direction;

class Main {
	static function kind(parameter:Option<{direction:Direction, name:String}>):String
		return switch parameter {
			case Some({direction: Out, name: name}): "out " + name;
			case Some(_): "other";
			case None: "none";
		}

	static function main() {
		Sys.println(kind(Some({direction: Out, name: "a"})));
		Sys.println(kind(Some({direction: In, name: "b"})));
		Sys.println(kind(None));
	}
}
