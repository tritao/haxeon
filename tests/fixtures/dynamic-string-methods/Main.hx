import runtime.DynamicAccess;
import runtime.ValueText;

class DynamicStringPeer {
	public function new() {}

	public function bar(value:Int):Int
		return value + 1;

	public function indexOf(value:String):Int
		return value.byteLength() + 99;
}

class DynamicStringDerived extends DynamicStringPeer {
	public function new() {
		super();
	}

	public override function indexOf(value:String):Int
		return value.byteLength() + 199;
}

function main():Int {
	var peer:Dynamic = new DynamicStringPeer();
	if (peer.bar(1) != 2 || peer.indexOf("ab") != 101)
		return 1;
	var derived:Dynamic = new DynamicStringDerived();
	if (derived.bar(1) != 2 || derived.indexOf("ab") != 201)
		return 24;
	var callbackValue:Dynamic = (value:Float) -> value + 0.5;
	if (callbackValue(1.5) != 2.0)
		return 25;
	var text:Dynamic = "ababc";
	var method:Dynamic = DynamicAccess.field(text, "split");
	if (method == null || !DynamicAccess.isFunction(method))
		return 3;
	var split:String->Array<String> = method;
	text = "other";
	if (split("b").length != 3 || split("b")[2] != "c")
		return 13;
	text = "ababc";
	if (text.toUpperCase() != "ABABC" || text.toLowerCase() != "ababc" || text.toString() != "ababc")
		return 6;
	// A string has no `length` and none of the UTF-16 members: dynamic access finds none.
	for (name in ["length", "charAt", "charCodeAt", "substr", "substring", "indexOf", "lastIndexOf"])
		if (DynamicAccess.field(text, name) != null)
			return 2;
	var missingArgument = false;
	try {
		text.split();
	} catch (error:Dynamic) {
		missingArgument = ValueText.of(error).contains("Missing argument");
	}
	if (!missingArgument)
		return 26;
	var parts:Array<String> = text.split("b");
	if (parts.length != 3 || parts[2] != "c")
		return 8;
	var record:Dynamic = {rule: "fabrication.insert.drawing.test"};
	var rule:String = record.rule;
	if (!rule.startsWith("fabrication.insert.drawing."))
		return 9;
	if (DynamicAccess.field(text, "missing") != null)
		return 10;
	var caught = false;
	var evaluated = 0;
	var argument = () -> {
		evaluated++;
		return 1;
	};
	try {
		text.missing(argument());
	} catch (error:Dynamic) {
		caught = ValueText.of(error).contains("Null");
	}
	if (!caught || evaluated != 1)
		return 11;
	var callback:() -> Int = null;
	caught = false;
	try {
		callback();
	} catch (error:Dynamic) {
		caught = ValueText.of(error).contains("Null");
	}
	if (!caught)
		return 12;
	var absent:Dynamic = null;
	caught = false;
	try {
		absent.split("");
	} catch (error:Dynamic) {
		caught = ValueText.of(error).contains("Null");
	}
	if (!caught)
		return 17;
	var nonFunction:Dynamic = 1;
	caught = false;
	try {
		nonFunction();
	} catch (error:Dynamic) {
		caught = ValueText.of(error).contains("non-function");
	}
	if (!caught)
		return 19;
	var invalid:Dynamic = {method: 1};
	caught = false;
	try {
		invalid.method();
	} catch (error:Dynamic) {
		caught = ValueText.of(error).contains("non-function");
	}
	if (!caught)
		return 20;
	return 42;
}
