class Base {
	public function new() {}
}

class Named extends Base {
	public var name:String;

	public function new(name:String) {
		super();
		this.name = name;
	}
}

class Holder {
	public var index:Int = 0;
	public var list:Array<Base>;

	public function new(list:Array<Base>)
		this.list = list;
}

var statics:Array<Base> = [new Named("static")];
var checks:Int = 0;
var failed:Int = 0;

/** Counts the check, and keeps the number of the first that fails, which is the program's exit code. */
function expect(actual:String, expected:String):Void {
	checks++;
	if (actual != expected && failed == 0)
		failed = checks;
}

function constantIndex(list:Array<Base>):String {
	if (list[0] is Named)
		return list[0].name;
	return "none";
}

function operand(list:Array<Base>):Bool
	return list[0] is Named && list[0].name == "x";

function guarded(list:Array<Base>):String {
	if (!(list[0] is Named))
		return "none";
	return list[0].name;
}

function localIndex(list:Array<Base>, index:Int):String {
	if (list[index] is Named) {
		var other = 0;
		other++;
		return list[index].name + other;
	}
	return "none";
}

function fieldIndex(holder:Holder):String
	return holder.list[holder.index] is Named ? holder.list[holder.index].name : "none";

function number(list:Array<Dynamic>):Int {
	if (list[1] is Int)
		return list[1] + 1;
	return -1;
}

function entry(map:Map<String, Base>, key:String):String {
	if (map[key] is Named)
		return map[key].name;
	return "none";
}

function present(list:Array<Null<Named>>, index:Int):String {
	if (list[index] != null)
		return list[index].name;
	return "null";
}

function nested(list:Array<Array<Base>>, row:Int, column:Int):String
	return list[row][column] is Named ? list[row][column].name : "none";

function loop(list:Array<Base>):String {
	var index = 0;
	while (index < list.length) {
		if (!(list[index] is Named)) {
			index++;
			continue;
		}
		return list[index].name;
	}
	return "none";
}

/** A store ends what the test proved, and a test of what was stored proves it again. */
function stored(list:Array<Base>):String {
	if (!(list[0] is Named))
		return "none";
	final before = list[0].name;
	list[0] = new Base();
	final after = list[0] is Named ? list[0].name : "none";
	list[0] = new Named("again");
	return before + after + (list[0] is Named ? list[0].name : "none");
}

function main():Int {
	final named:Array<Base> = [new Named("x"), new Base()], plain:Array<Base> = [new Base(), new Named("y")];
	expect(constantIndex(named) + constantIndex(plain), "xnone");
	expect('${operand(named)} ${operand(plain)}', "true false");
	expect(guarded(named) + guarded(plain), "xnone");
	expect(localIndex(named, 0) + localIndex(named, 1), "x1none");
	expect(fieldIndex(new Holder(named)), "x");
	expect('${number([1, 2])} ${number([1, "a"])}', "3 -1");
	expect(entry(["k" => new Named("m")], "k") + entry(["k" => new Base()], "k"), "mnone");
	expect(present([null, new Named("q")], 1) + present([null], 0), "qnull");
	expect(nested([named, plain], 1, 1), "y");
	expect(loop(plain), "y");
	expect(statics[0] is Named ? statics[0].name : "none", "static");
	expect(stored(named), "xnoneagain");
	return failed == 0 ? 42 : failed;
}
