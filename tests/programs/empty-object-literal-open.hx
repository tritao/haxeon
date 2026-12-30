// An empty object literal with no structure expected is an open dynamic object: it has no field to lay out, and it gains
// its fields through reflection, as a manifest or JSON writer builds one.
import runtime.DynamicAccess;

function rows(names:Array<String>):Dynamic {
	var value = {};
	for (index in 0...names.length)
		DynamicAccess.setField(value, names[index], index);
	return value;
}

function main():Int {
	var table = rows(["default", "preview"]);
	if (DynamicAccess.fields(table).length != 2 || DynamicAccess.field(table, "preview") != 1
		|| !DynamicAccess.hasField(table, "default"))
		return 1;
	// Nested inside a literal passed as Dynamic, the empty literal is open too.
	var raw:Dynamic = {version: 1, packages: {}};
	DynamicAccess.setField(raw.packages, "core", table);
	if (DynamicAccess.field(DynamicAccess.field(raw.packages, "core"), "default") != 0)
		return 2;
	// A literal with fields keeps its layout, and one written against a structure stays that structure.
	var point = {x: 1, y: 2};
	var empty:{?name:String} = {};
	if (point.x + point.y != 3 || empty.name != null)
		return 3;
	return 42;
}
