// An array of a wider structure stands for an array of a narrower one, and function types convert their arguments
// contravariantly and their results covariantly (docs/design/STRUCTURE_VALUES.md, slice 4).
typedef Wide = {a:Int, b:Int};

typedef Narrow = {a:Int};

class Main {
	static function total(values:Array<Narrow>):Int {
		var sum = 0;
		for (value in values)
			sum += value.a;
		return sum;
	}

	static function readA(value:Narrow):Int
		return value.a;

	static function apply(f:Wide->Int, value:Wide):Int
		return f(value);

	static function make():Wide
		return {a: 4, b: 5};

	static function main() {
		var wides:Array<Wide> = [{a: 1, b: 10}, {a: 2, b: 20}];
		Sys.println(total(wides));
		var narrows:Array<Narrow> = wides;
		narrows[0].a = 7;
		Sys.println(wides[0].a + " " + wides[0].b);
		Sys.println(apply(readA, {a: 3, b: 6}));
		var produce:() -> Narrow = make;
		Sys.println(produce().a);
	}
}
