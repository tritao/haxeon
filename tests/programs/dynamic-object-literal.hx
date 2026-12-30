import runtime.DynamicAccess;

function main():Int {
	var empty:Dynamic = {};
	DynamicAccess.setField(empty, "answer", 42);
	if (!DynamicAccess.hasField(empty, "answer") || Math.trunc(DynamicAccess.field(empty, "answer")) != 42)
		return 1;
	var seeded:Dynamic = {answer: 41};
	DynamicAccess.setField(seeded, "extra", 1);
	var total = Math.trunc(DynamicAccess.field(seeded, "answer")) + Math.trunc(DynamicAccess.field(seeded, "extra"));
	var choose = true;
	var nested:Dynamic = {ui: choose ? {
		answer: total
	} : null};
	var nestedValue:Dynamic = DynamicAccess.field(DynamicAccess.field(nested, "ui"), "answer");
	return total == 42 && Math.trunc(nestedValue) == 42 ? 42 : 2;
}
