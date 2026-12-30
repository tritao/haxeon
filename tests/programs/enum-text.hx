// An enum value converts to the text the runtime gives it through Dynamic, whichever conversion asks: interpolation,
// concatenation, a type parameter, a nullable value, a case with enum, abstract or `Void` arguments.
import runtime.ValueText;

enum Color {
	Red;
	Green;
}

abstract Meters(Int) from Int {
	public function toString():String
		return "not printed inside an enum";
}

enum Shape {
	Circle(radius:Float);
	Rect(width:Int, height:Int);
	Named(name:String, color:Color);
	Nested(inner:Shape);
	Maybe(color:Null<Color>);
	Length(value:Meters);
	Both(left:Null<String>, right:Bool);
}

enum Failure {
	Negative;
	TooLarge(by:Int);
}

function show<T>(value:T):String
	return '$value';

function same(typed:String, value:Dynamic, expected:String):Bool
	return typed == expected && ValueText.of(value) == expected;

function main():Int {
	var shapes = [
		Circle(1.5), Rect(1, 2), Named("x", Red), Nested(Nested(Rect(3, 4))), Maybe(null), Maybe(Green), Length(7),
		Both(null, true)
	];
	var expected = [
		"Circle(1.5)", "Rect(1,2)", "Named(x,Red)", "Nested(Nested(Rect(3,4)))", "Maybe(null)", "Maybe(Green)",
		"Length(7)", "Both(null,true)"
	];
	for (index in 0...shapes.length) {
		var shape = shapes[index];
		if (!same('$shape', shape, expected[index]) || !same("" + shape, shape, expected[index])
			|| show(shape) != expected[index])
			return index + 1;
	}
	var color:Null<Color> = null;
	if ('$color' != "null" || '${Red}' != "Red")
		return 20;
	color = Green;
	if ('$color' != "Green")
		return 21;
	var done:Result<Void, Failure> = Ok(), failed:Result<Void, Failure> = Err(TooLarge(3));
	if (!same('$done', done, "Ok") || !same('$failed', failed, "Err(TooLarge(3))"))
		return 22;
	var number:Result<Int, String> = Ok(5), text:Result<Int, String> = Err("no");
	if (!same('$number', number, "Ok(5)") || !same('$text', text, "Err(no)") || show(number) != "Ok(5)")
		return 23;
	return 42;
}
