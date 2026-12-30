import ctorscope.OwnStep;
import ctorscope.Slot;
import ctorscope.Step;

enum Node {
	/** Also a class of the standard library. */
	SourceLocation(day:Int);

	/** Also a constructor of the imported `OwnStep`. */
	Kept(a:Int, b:Int);
}

enum abstract Mode(Int) to Int {
	var Lambda = 4;
}

/** A module's own constructor comes before a type or an imported constructor of its name; the type keeps it in type positions. */
class Main {
	static function value(node:Node):Int
		return switch node {
			case SourceLocation(day): day;
			case Kept(a, b): a * b;
		};

	static function year(location:SourceLocation):Int
		return location.lineNumber - 2020;

	static function main():Int {
		var day = SourceLocation(6), kept = Kept(2, 5), mode = Lambda;
		var imported:OwnStep = Kept(1, 1);
		// 6 + 10 + 4 + 1 + 16 + 2 + 3 + 8
		return value(day) + value(kept) + (mode:Int) + year({
			fileName: "",
			lineNumber: 2021,
			className: "",
			methodName: ""
		}) + OwnSteps.total()
			+ ctorscope.Bare.SIZE + (imported.match(Kept(1, 1)) ? 3 : 0) + Slots.total();
	}
}
