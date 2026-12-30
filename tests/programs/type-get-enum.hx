// runtime.EnumOf reads a value's enum at run time: one enum for every specialization of a generic
// one, null for a value of no enum.
enum Color {
	Red;
	Green(v:Int);
}

enum Tree<T> {
	Leaf(v:T);
	Node(l:Tree<T>, r:Tree<T>);
}

class Thing {
	public function new() {}
}

function classOf(value:Dynamic):Null<Class<Dynamic>>
	return cast runtime.ClassOf.classOf(value);

function enumOf(value:Dynamic):Null<Enum<Dynamic>>
	return cast runtime.EnumOf.enumOf(value);

function main():Int {
	var c:Dynamic = Green(1);
	if (enumOf(c) != (Color:Enum<Dynamic>) || enumOf(Color.Red) != (Color:Enum<Dynamic>))
		return 1;
	var t:Dynamic = Leaf(1), u:Dynamic = Leaf("s");
	var tEnum = enumOf(t);
	if (tEnum == null || tEnum != enumOf(u) || tEnum.name != "Tree")
		return 2;
	var n:Dynamic = 3;
	if (enumOf(n) != null || enumOf(new Thing()) != null)
		return 3;
	if (classOf(new Thing()) != (Thing:Class<Dynamic>))
		return 5;
	return 42;
}
