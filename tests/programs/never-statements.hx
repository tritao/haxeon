// A statement whose every branch throws makes no value: a conditional, one nested in another, a switch, and each inside a block
// or a loop. A function that returns a value may end in one, since nothing runs after it.
enum Step {
	First;
	Second(code:Int);
}

function either(first:Bool):Int {
	first ? throw "a" : throw "b";
}

function nested(first:Bool, second:Bool):Int {
	first ? throw "a" : (second ? throw "b" : throw "c");
}

function guarded(value:Int):Int {
	if (value > 1) {
		value == 2 ? throw "a" : (value == 3 ? throw "b" : throw "c");
	}
	return value;
}

function inVoid(first:Bool):Void {
	first ? throw "a" : throw "b";
}

function blocks(first:Bool):Int {
	first ? {
		var text = "a";
		throw text;
	} : {first ? throw "x" : throw "b";
	};
}

function numbers(value:Int):Int {
	switch value {
		case 1: throw "a";
		case 2: value > 5 ? throw "x" : throw "b";
		default: throw "c";
	}
}

function numbersExpression(value:Int):Int {
	(switch value {
		case 1: throw "a";
		case 2: throw "b";
		default: value > 5 ? throw "c" : throw "d";
	});
}

function steps(step:Step):Int {
	(switch step {
		case First: throw "a";
		case Second(code): code == 1 ? throw "b" : throw "c";
	});
}

function text(value:String):Int {
	value == "" ? throw "a" : (switch value {
		case "b": throw "b";
		default: throw "c";
	});
}

/** Branches that never make a value take the type of the one that does. */
function mixed(value:Int):Int {
	var result:Int = value > 2 ? (value > 3 ? throw "a" : throw "b") : value;
	return value == 0 ? result : (switch value {
		case 1: throw "c";
		default: throw "d";
	});
}

/** The conditional is the last statement of the loop's body, and leaves the iteration on both paths. */
function loops(stop:Bool):Int {
	var count = 0;
	for (index in 0...4) {
		count++;
		if (index < 2)
			continue;
		stop ? break : throw "a";
	}
	return count;
}

function caught(run:() -> Int):String {
	try {
		return "returned " + run();
	} catch (error:Exception) {
		return error.message;
	}
}

function main():Int {
	var results = [caught(() -> either(true)),
		caught(() -> either(false)),
		caught(() -> nested(true, false)),
		caught(() -> nested(false, true)),
		caught(() -> nested(false, false)),
		caught(() -> guarded(1)),
		caught(() -> guarded(2)),
		caught(() -> guarded(3)),
		caught(() -> guarded(4)),
		caught(() -> {
			inVoid(false);
			return 0;
		}),
			caught(() -> blocks(true)),
			caught(() -> blocks(false)),
			caught(() -> numbers(1)),
			caught(() -> numbers(2)),
			caught(() -> numbers(3)),
			caught(() -> numbersExpression(1)),
			caught(() -> numbersExpression(2)),
			caught(() -> numbersExpression(3)),
			caught(() -> numbersExpression(6)),
			caught(() -> steps(First)),
			caught(() -> steps(Second(1))),
			caught(() -> steps(Second(2))),
			caught(() -> text("")),
			caught(() -> text("b")),
			caught(() -> text("z")),
			caught(() -> mixed(4)),
			caught(() -> mixed(3)),
			caught(() -> mixed(1)),
			caught(() -> mixed(2)),
			caught(() -> mixed(0)),
			caught(() -> loops(true)),
			caught(() -> loops(false))];
	return results.join(",")
		== "a,b,a,b,c,returned 1,a,b,c,b,a,b,a,b,c,a,b,d,c,a,b,c,a,b,c,a,b,c,d,returned 0,returned 3,a" ? 42 : 1;
}
