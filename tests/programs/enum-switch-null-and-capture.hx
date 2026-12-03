// A switch on a nullable enum whose only arms are `null` and a catch-all dispatches on nothing but null.
enum Shape {
	Dot;
	Line(length:Int);
}

function captured(value:Null<Shape>):Int {
	return switch value {
		case null: -1;
		case shape: shape == Dot ? 0 : 1;
	}
}

function guarded(value:Null<Shape>):Int {
	return switch value {
		case null: -1;
		case shape if (shape == Dot): 0;
		case _: 1;
	}
}

function main():Int {
	if (captured(null) != -1 || captured(Dot) != 0 || captured(Line(2)) != 1)
		return 1;
	if (guarded(null) != -1 || guarded(Dot) != 0 || guarded(Line(2)) != 1)
		return 2;
	return 42;
}
