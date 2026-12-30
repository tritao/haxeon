// A release build passes a payload-free enum as its Int tag. Unchecked code checks what it hands to strict code for null: the
// check of a constant case, as a defaulted argument is, has to build in release, and an enum nothing assigned has to fail in every
// build mode as a null access.
enum Color {
	Red;
	Green;
}

enum Shade {
	Light;
	Dark;
}

@:nullSafety(Strict)
class Strict {
	public static function code(color:Color):Int
		return color == Green ? 10 : 1;

	public static function pick(shade:Shade = Dark):Int
		return shade == Dark ? 2 : 1;
}

@:nullSafety(Off)
class Holder {
	public var color:Color;

	public function new() {}
}

@:nullSafety(Off)
function main():Int {
	// `Color` is checked on a value that may be null, `Shade` only on the constant the caller fills the default argument with.
	var holder = new Holder();
	var caught = 0;
	try {
		if (Strict.code(holder.color) == 1)
			return 1;
	} catch (error:haxe.Exception) {
		caught = 30;
	}
	holder.color = Green;
	return caught + Strict.code(holder.color) + Strict.pick();
}
