// Map with object identity keys (class, interface, anonymous structure) and enum keys (payload-free and payload-carrying).
interface Tag {
	function name():String;
}

class KeyObj implements Tag {
	public final label:String;

	public function new(label:String)
		this.label = label;

	public function name():String
		return label;
}

enum Color {
	Red;
	Green;
	Blue;
}

enum Token {
	Empty;
	Word(text:String);
	Pair(a:Int, b:String);
}

class Main {
	static function compareStrings(a:String, b:String):Int
		return a < b ? -1 : (a > b ? 1 : 0);

	static function main():Void {
		// Class instances compare by identity in Map (ObjectMap).
		var k1 = new KeyObj("same");
		var k2 = new KeyObj("same");
		var objMap:Map<KeyObj, Int> = [k1 => 10];
		objMap.set(k2, 20);
		Sys.println(objMap.exists(k1) + " " + objMap.exists(k2) + " " + objMap.get(k1) + " " + objMap.get(k2));
		objMap.set(k1, 15);
		Sys.println(objMap.get(k1) + " " + objMap.remove(k1) + " " + objMap.exists(k1) + " " + objMap.exists(k2));

		// Interface keys compare by identity.
		var t1:Tag = k1;
		var t2:Tag = k2;
		var ifaceMap:Map<Tag, String> = [];
		ifaceMap.set(t1, "first");
		ifaceMap.set(t2, "second");
		Sys.println(ifaceMap.get(t1) + " " + ifaceMap.get(t2) + " " + ifaceMap.remove(t1) + " " + ifaceMap.exists(t1));

		// Anonymous structure keys compare by identity.
		var s1 = {id: 1};
		var s2 = {id: 1};
		var structMap:Map<{id:Int}, String> = [s1 => "one"];
		Sys.println(structMap.exists(s1) + " " + structMap.exists(s2) + " " + structMap.get(s1));

		// Payload-free enum keys.
		var colors:Map<Color, String> = [Red => "r", Blue => "b"];
		colors.set(Red, "R");
		Sys.println(colors.exists(Red) + " " + colors.exists(Green) + " " + colors.get(Red) + " " + colors.remove(Blue)
			+ " " + colors.exists(Blue));

		// Payload-carrying enum keys compare structurally (EnumValueMap).
		var tokens:Map<Token, Int> = [];
		tokens.set(Empty, 0);
		tokens.set(Word("hi"), 1);
		tokens.set(Pair(2, "x"), 2);
		Sys.println(tokens.exists(Empty) + " " + tokens.get(Word("hi")) + " " + tokens.get(Pair(2, "x")) + " "
			+ tokens.exists(Pair(2, "y")));
		tokens.set(Pair(2, "x"), 99);
		Sys.println(tokens.get(Pair(2, "x")) + " " + tokens.remove(Word("hi")) + " " + tokens.exists(Word("hi")));

		var labels = [for (k => v in tokens) Std.string(k) + "=" + v];
		labels.sort(compareStrings);
		Sys.println(labels.join(","));
	}
}
