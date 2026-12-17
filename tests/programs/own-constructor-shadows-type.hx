import ctorscope.OwnStep;
import ctorscope.Slot;
import ctorscope.Step;

enum Node {
	/** Also a class of the standard library. */
	Date(day:Int);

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
			case Date(day): day;
			case Kept(a, b): a * b;
		};

	static function year(date:Date):Int
		return date.getFullYear() - 2020;

	static function main():Int {
		var day = Date(6), kept = Kept(2, 5), mode = Lambda;
		var imported:OwnStep = Kept(1, 1);
		// 6 + 10 + 4 + 1 + 16 + 2 + 3 + 8
		return value(day) + value(kept) + (mode:Int) + year(new Date(2021, 0, 1, 0, 0, 0)) + OwnSteps.total()
			+ ctorscope.Bare.SIZE + (imported.match(Kept(1, 1)) ? 3 : 0) + Slots.total();
	}
}
