enum Color {
	Red;
	Green;
	Blue;
}

enum Shape implements Equatable {
	Dot;
	Circle(radius:Int);
}

// Equality where the compiler only knows a value as Dynamic, as Haxe defines it.
function main():Int {
	var green:Dynamic = Green, otherGreen:Dynamic = Green, red:Dynamic = Red;
	var circle:Dynamic = Circle(1), otherCircle:Dynamic = Circle(1);
	var two:Dynamic = 2,
		twoFloat:Dynamic = 2.0,
		threeFloat:Dynamic = 3.0,
		half:Dynamic = 0.5;
	var mixed:Array<Dynamic> = [Red, Green, Blue];
	var absent:Dynamic = null, yes:Dynamic = true, text:Dynamic = "x", object:Dynamic = {};
	var checks = [
		// Dynamic enum equality follows declared value equality.
		green == otherGreen
			&& green != red,
		circle == otherCircle
			&& circle == circle,
		mixed.indexOf(Green) == 1
			&& mixed.contains(Blue)
			&& mixed.indexOf(Dot) == -1,
		mixed.remove(Red)
			&& mixed.length == 2
			&& !mixed.contains(Red),
		// A Dynamic Int equals a Dynamic Float of the same value.
		two == twoFloat
			&& twoFloat == two
			&& two != threeFloat
			&& threeFloat != two
			&& half != two,
		// A Dynamic meets a typed value as a Dynamic: the typed side is boxed, so null or another type is unequal.
		!(absent == true)
			&& !(true == absent)
			&& absent != true
			&& !(absent == 3)
			&& !(absent == 1.5)
			&& !(object.missing == true),
		!(text == true)
			&& !(text == 1)
			&& yes == true
			&& yes != false
			&& two == 2
			&& two != 3
			&& half == 0.5
	];
	for (index in 0...checks.length)
		if (!checks[index])
			return index + 1;
	return 42;
}
