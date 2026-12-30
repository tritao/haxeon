import runtime.DynamicAccess;

function options(arguments:Array<Dynamic>):Dynamic
	return arguments.length == 0 || arguments[0] == null ? {} : arguments[0];

function main():Int {
	var empty = options([]), given = options([{answer: 40}]);
	DynamicAccess.setField(empty, "extra", 2);
	return Math.trunc(DynamicAccess.field(given, "answer")) + Math.trunc(DynamicAccess.field(empty, "extra"));
}
