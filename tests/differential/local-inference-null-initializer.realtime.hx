// `var x = null` takes the nullable of the type of the value first assigned to it, as in Haxe.
import std.process.Environment;

class Box {
	public final label:String;

	public function new(label:String)
		this.label = label;
}

class Main {
	static function make(label:String):Box
		return new Box(label);

	static function main():Void {
		var box = null;
		println(box == null);
		box = make("abcd");
		println(box.label.byteLength());

		var found = null;
		for (i in 0...10)
			if (i * i > 20 && found == null)
				found = i;
		println(found);

		var missing = null;
		if (Environment.arguments().length > 100)
			missing = 1;
		println(missing == null);

		var text = null;
		text = "t";
		println(text + "!");
	}
}
