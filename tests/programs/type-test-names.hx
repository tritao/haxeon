// A type test names a runtime type (RuntimeTypes): `Int32` and `Float64` are `Int` and `Float` there too, a typedef names
// what it stands for, and a core type, a class, an interface and an enum all test as they do by their own names. A number
// that passes a test is still the number it was: an Int that `is Float` is still an Int. A class held as a value
// tests its exact type.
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
	var baseClass = Base, childClass = Child;
	if (!(child is Shape) || !(number is Count) || !(number is Float64))
		return 7;
	if (baseClass.isExactInstance(child) || !childClass.isExactInstance(child))
		return 8;
	var named:Null<Named> = (child as? Named), base:Null<Base> = (object as? Shape);
	if (named == null || base == null || (kind as? Base) != null)
		return 9;
	var whole:Dynamic = 7;
	if (!(whole is Float))
		return 5;
	if (!(whole is Int))
		return 6;
	return 42;
}
