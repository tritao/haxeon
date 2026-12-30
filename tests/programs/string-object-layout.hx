// Strings cross every runtime boundary as HashLink String objects carrying their length.
import runtime.DynamicAccess;
import runtime.NumberText;
import runtime.ValueText;

class Box {
	public var name:String;

	public function new(name:String) {
		this.name = name;
	}
}

function main():Int {
	var text = "alpha,beta";
	if (text.byteLength() != 10 || text.utf8Bytes().get(9) != "a".code)
		return 1;
	var joined = text.split(",").join("+");
	if (joined != "alpha+beta" || joined.byteLength() != 10)
		return 2;
	var dynamicText:Dynamic = "alp" + "ha";
	if (dynamicText != "alpha" || !(dynamicText is String))
		return 3;
	var typed:String = dynamicText;
	if (typed.byteLength() != 5)
		return 4;
	var names:Array<Dynamic> = ["x", "y"];
	var typedNames:Array<String> = cast names;
	if (typedNames.indexOf("y") != 1)
		return 5;
	var counts = new Map<String, Int>();
	counts.set("one", 1);
	counts.set("two", 2);
	var keys = [for (key in counts.keys()) key];
	std.Comparison.sort(keys);
	if (keys.join(",") != "one,two" || keys[1].byteLength() != 3)
		return 6;
	var labels = new Map<Int, String>();
	labels.set(7, "seven");
	if (labels.get(7) != "seven" || labels.get(7).byteLength() != 5)
		return 7;
	var record:Dynamic = {};
	DynamicAccess.setField(record, "field", "value");
	if (DynamicAccess.field(record, "field") != "value" || DynamicAccess.fields(record)[0].byteLength() != 5)
		return 8;
	if (ValueText.of(new Box("boxed")).utf8Bytes().indexOf("Box") < 0 || ValueText.of(["a", "b"]) != "[a,b]")
		return 9;
	try {
		throw "thrown";
	} catch (message:Exception) {
		if (message.message.byteLength() != 6)
			return 10;
	}
	if (NumberText.parseIntPrefix("42") != 42 || "  padded ".trim() != "padded")
		return 11;
	return 42;
}
