// Reflect reads and writes compiled class and anonymous record fields by name on every target.
import runtime.DynamicAccess;

class Base {
	public var id:Int;

	public function new()
		id = 7;
}

class Derived extends Base {
	public var label:String;

	public function new() {
		super();
		label = "derived";
	}
}

function main():Int {
	var record:Dynamic = true ? {
		answer: 42, name: "record"
	} : null;
	if (!DynamicAccess.hasField(record, "answer") || Math.trunc(DynamicAccess.field(record, "answer")) != 42
		|| DynamicAccess.hasField(record, "missing"))
		return 1;
	var derived:Dynamic = new Derived();
	if (Math.trunc(DynamicAccess.field(derived, "id")) != 7 || DynamicAccess.field(derived, "label") != "derived")
		return 2;
	var fields = DynamicAccess.fields(derived);
	std.Comparison.sort(fields);
	if (fields.join(",") != "id,label")
		return 3;
	DynamicAccess.setField(derived, "id", 9);
	DynamicAccess.setField(record, "name", "renamed");
	if (Math.trunc(DynamicAccess.field(derived, "id")) != 9 || DynamicAccess.field(record, "name") != "renamed")
		return 4;
	return DynamicAccess.field(derived, "missing") == null ? 42 : 5;
}
