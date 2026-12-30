// Enum, array and object patterns nest in any order inside a constructor pattern, binding and comparing at any depth.
enum Shape {
	Dot;
	Circle(radius:Int);
	Group(items:Array<Shape>);
	Tagged(info:{name:String, shape:Shape});
}

function describe(shape:Shape):Int
	return switch shape {
		case Group([Circle(1), Dot]): 1;
		case Group([Group([Circle(r)]), _]): 10 + r;
		case Group([]): 2;
		case Tagged({name: "t", shape: Group([Circle(r), _])}): 20 + r;
		case Tagged({name: n, shape: Circle(r)}): n.byteLength() + r * 100;
		case Group(_): 3;
		case _: 4;
	};

function main():Int
	return describe(Group([Circle(1), Dot])) == 1 && describe(Group([Circle(2), Dot])) == 3
		&& describe(Group([Group([Circle(5)]), Dot])) == 15 && describe(Group([Group([Dot]), Dot])) == 3
		&& describe(Group([])) == 2 && describe(Group([Dot])) == 3 && describe(Dot) == 4
		&& describe(Tagged({name: "t", shape: Group([Circle(7), Dot])})) == 27
		&& describe(Tagged({name: "ab", shape: Circle(3)})) == 302
		&& describe(Tagged({name: "t", shape: Dot})) == 4 ? 42 : 1;
