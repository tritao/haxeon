// A struct-taking function value called through Dynamic boxes its sized result by width, in a program where nothing
// else boxes a sized value (the adapter's box functions are declared by the stage that makes it).

struct Point {
	public var x:Int;
	public var y:Int;

	public function new(x:Int, y:Int) {
		this.x = x;
		this.y = y;
	}
}

function low(value:Point):UInt8 {
	var result:UInt8 = 200;
	return result;
}

function wide(value:Point):UInt32 {
	var result:UInt32 = 4000000003;
	return result;
}

function callDynamic(f:Dynamic, argument:Dynamic):Dynamic
	return f(argument);

function main():Int {
	var lowValue:Point->UInt8 = low, wideValue:Point->UInt32 = wide;
	var point = new Point(1, 2);
	if ('${callDynamic(lowValue, point)}' != "200" || '${callDynamic(wideValue, point)}' != "4000000003")
		return 1;
	return 42;
}
