// A type test names a runtime type (RuntimeTypes): `Int32` and `Float64` are `Int` and `Float` there too, a typedef names
// what it stands for, and a core type, a class, an interface and an enum all test as they do by their own names. A number
// that passes a test is still the number it was: an Int that `is Float` is still an Int. Std.isOfType, isExactType and
// downcast take the type as a value and test as `is` does.
typedef Count = Int;
typedef Shape = Base;

interface Named {}

class Base implements Named {
	public function new() {}
}

class Child extends Base {}

enum Kind {
	One;
}

function main():Int {
	var number:Dynamic = 5, fraction:Dynamic = 1.5, object:Dynamic = new Base(), kind:Dynamic = One;
	if (!(number is Int32) || !(number is Float64) || (fraction is Int32) || !(fraction is Float64))
		return 1;
	if (!(number is Count) || (fraction is Count))
		return 2;
	if (!(object is Shape) || !(object is Named) || (number is Shape))
		return 3;
	if (!(kind is Kind) || (object is Kind))
		return 4;
	var child:Dynamic = new Child();
	if (!Std.isOfType(child, Shape) || !Std.isOfType(number, Count) || !Std.isOfType(number, Float64))
		return 7;
	if (Std.isExactType(child, Base) || !Std.isExactType(child, Child))
		return 8;
	var named:Null<Named> = Std.downcast(child, Named), base:Null<Base> = Std.downcast(object, Shape);
	if (named == null || base == null || Std.downcast(kind, Base) != null)
		return 9;
	var whole:Dynamic = 7;
	if (!(whole is Float))
		return 5;
	if (!(whole is Int))
		return 6;
	return 42;
}
