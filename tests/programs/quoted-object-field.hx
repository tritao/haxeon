import runtime.DynamicAccess;

function main():Int {
	var value:Dynamic = {version: 1, "package": {name: "a"}, "x-y": 40};
	var quoted:Dynamic = {"first": 1};
	var name:String = DynamicAccess.field(DynamicAccess.field(value, "package"), "name");
	return name == "a"
		? Math.trunc(DynamicAccess.field(value, "x-y")) + Math.trunc(DynamicAccess.field(value, "version"))
		+ Math.trunc(DynamicAccess.field(quoted, "first")) : 1;
}
