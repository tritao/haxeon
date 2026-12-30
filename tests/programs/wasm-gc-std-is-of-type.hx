import runtime.DynamicAccess;

interface HasValue {
	function getValue():Int;
}

class BaseValue {}

class Value extends BaseValue implements HasValue {
	public function new() {}

	public function getValue():Int
		return 42;
}

enum State {
	Ready;
}

function stringLength(value:Dynamic):Int {
	if ((value is String))
		return value.byteLength();
	return 0;
}

function functionValue():Int
	return 42;

function main():Int {
	var text:Dynamic = "value",
		number:Dynamic = 42,
		fraction:Dynamic = 42.9,
		flag:Dynamic = true,
		wide:std.Int64 = 42,
		dynamicWide:Dynamic = wide,
		values:Dynamic = [1, 2],
		objectValue = new Value(),
		object:Dynamic = objectValue,
		callable:Dynamic = functionValue,
		boundMethod:Dynamic = objectValue.getValue,
		state:Dynamic = State.Ready;
	return (text is String)
		&& !(text is Int)
		&& (number is Int)
		&& (values is Array)
		&& (object is Value)
		&& (object is BaseValue)
		&& (object is HasValue)
		&& (state is State)
		&& !(null is Value)
		&& stringLength(text) == 5
		&& stringLength(number) == 0
		&& Math.trunc(fraction) == 42
		&& Math.trunc(flag) == 1
		&& Math.trunc(dynamicWide) == 42
		&& DynamicAccess.isObject(values)
		&& DynamicAccess.isObject(object)
		&& !DynamicAccess.isObject(text)
		&& !DynamicAccess.isObject(callable)
		&& !DynamicAccess.isObject(boundMethod) ? 42 : 1;
}
