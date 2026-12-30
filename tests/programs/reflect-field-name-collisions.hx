// Names the runtime hashes alike stay separate fields, before and after its table of names has grown.
import runtime.DynamicAccess;

function check(object:Dynamic, names:Array<String>):Bool {
	for (index in 0...names.length)
		if (DynamicAccess.field(object, names[index]) != index)
			return false;
	var fields = DynamicAccess.fields(object);
	for (name in names)
		if (fields.indexOf(name) < 0)
			return false;
	return fields.length == names.length;
}

function main():Int {
	var names = ["vneakcs", "nfhiwon", "uuvnuaq", "kiwcrdd", "xtnjkzu", "qozaotb"], object:Dynamic = {};
	for (index in 0...names.length)
		DynamicAccess.setField(object, names[index], index);
	if (!check(object, names))
		return 1;
	var many:Dynamic = {}, manyNames = [for (index in 0...3000) "field" + index];
	for (index in 0...manyNames.length)
		DynamicAccess.setField(many, manyNames[index], index);
	if (!check(many, manyNames))
		return 2;
	return check(object, names) ? 42 : 3;
}
