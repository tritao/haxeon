// Reflect.deleteField removes a dynamic object's field and reports whether it was present.
import compiler.core.DynamicJson;
import runtime.DynamicAccess;

function main():Int {
	var record:Dynamic = {};
	DynamicAccess.setField(record, "first", 1);
	DynamicAccess.setField(record, "second", 2);
	DynamicAccess.setField(record, "third", 3);
	if (!DynamicAccess.deleteField(record, "second"))
		return 1;
	if (DynamicAccess.hasField(record, "second") || DynamicAccess.field(record, "second") != null)
		return 2;
	if (DynamicAccess.deleteField(record, "second") || DynamicAccess.deleteField(record, "missing"))
		return 3;
	var fields = DynamicAccess.fields(record);
	std.Comparison.sort(fields);
	if (fields.join(",") != "first,third" || Math.trunc(DynamicAccess.field(record, "third")) != 3)
		return 4;
	var decoded:Dynamic = DynamicJson.parse('{"keep":true,"drop":false}');
	if (!DynamicAccess.deleteField(decoded, "drop") || DynamicAccess.hasField(decoded, "drop")
		|| DynamicAccess.field(decoded, "keep") != true)
		return 5;
	return 42;
}
