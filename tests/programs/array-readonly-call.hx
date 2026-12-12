@:noInline function read(values:Array<Int>, useLast:Bool):Int {
	return useLast ? values[15] + values[0] : values.length;
}

@:noInline function forward(values:Array<Int>):Int {
	return read(values, true) + values[0];
}

function main():Int {
	var values = new Array<Int>(16);
	values[15] = 17;
	var first = forward(values);
	values[0] = 3;
	// Reading element 15 of the shorter array would throw if lifted before the call.
	return first + forward(values) + read(new Array<Int>(2), false);
}
