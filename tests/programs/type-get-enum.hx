// Type.getEnum and Type.typeof read a value's enum or kind at run time: one enum for every specialization of a generic
// one, null for a value of no enum, TObject for a structure and for a class value, as in Haxe.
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

function main():Int {
	var c:Dynamic = Green(1);
	if (Type.getEnum(c) != (Color:Enum<Dynamic>) || Type.getEnum(Color.Red) != (Color:Enum<Dynamic>))
		return 1;
	var t:Dynamic = Leaf(1), u:Dynamic = Leaf("s");
	var tEnum = Type.getEnum(t);
	if (tEnum == null || tEnum != Type.getEnum(u) || Type.getEnumName(tEnum) != "Tree")
		return 2;
	var n:Dynamic = 3;
	if (Type.getEnum(n) != null || Type.getEnum(new Thing()) != null)
		return 3;
	switch Type.typeof(c) {
		case TEnum(e) if (e == (Color:Enum<Dynamic>)):
		default: return 4;
	}
	switch Type.typeof(new Thing()) {
		case TClass(k) if (k == (Thing:Class<Dynamic>)):
		default: return 5;
	}
	var f:Dynamic = 1.5, s:Dynamic = "s", b:Dynamic = true, fn:Dynamic = () -> 1, o:Dynamic = {a: 1};
	if (Type.typeof(n) != TInt || Type.typeof(f) != TFloat || Type.typeof(b) != TBool || Type.typeof(null) != TNull)
		return 6;
	if (Type.typeof(fn) != TFunction || Type.typeof(o) != TObject)
		return 7;
	var classValue:Dynamic = Thing;
	if (Type.typeof(classValue) != TObject || Type.getClass(classValue) != null)
		return 9;
	switch Type.typeof(s) {
		case TClass(k) if (k == (String:Class<Dynamic>)):
		default: return 8;
	}
	return 42;
}
