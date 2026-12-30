// Haxe's enum value tools apply to every enum value without a `using`: a type parameter's value bound by `EnumValue` takes
// them too, a null one throws as a call through it does, and a nullable one still satisfies the bound.
import runtime.DynamicAccess;

enum Shape {
	Circle(radius:Int);
	Rect(width:Int, height:Int);
	Empty;
}

class Holder {
	public final value:Dynamic;

	public function new(value:Dynamic)
		this.value = value;
}

function caseName<T:EnumValue>(value:T):String
	return value.getName();

function sameCase<T:EnumValue>(a:T, b:T):Bool
	return a.getIndex() == b.getIndex() && a.equals(b);

function nameOrNone<T:EnumValue>(value:Null<T>):String
	return value == null ? "none" : caseName(value);

function main():Int {
	if (caseName(Rect(2, 3)) != "Rect" || !sameCase(Circle(1), Circle(1)) || sameCase(Circle(1), Circle(2)))
		return 1;
	var none:Null<Shape> = null;
	if (nameOrNone(Empty) != "Empty" || nameOrNone(none) != "none")
		return 2;
	var threw = try {
		none.getName();
		false;
	} catch (_:Dynamic) true;
	if (!threw)
		return 3;
	// An enum value reaches `Dynamic` by a cast, a dynamic field and a field of `Dynamic` type; each one's arguments are read.
	var viaCast:Dynamic = cast Rect(2, 3),
		field = DynamicAccess.field({shape: Circle(7)}, "shape"),
		held = new Holder(Rect(4, 5)).value;
	var fromCast = runtime.EnumOf.enumParameters(viaCast);
	if (fromCast.length != 2 || fromCast[1] != 3 || runtime.EnumOf.enumParameters(field)[0] != 7
		|| runtime.EnumOf.enumIndex(held) != 1)
		return 4;
	if (runtime.EnumOf.enumParameters(Empty).length != 0 || !runtime.EnumOf.enumEq(held, Rect(4, 5)))
		return 5;
	return 42;
}
