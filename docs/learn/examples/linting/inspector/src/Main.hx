/** Takes a value of any type, so this package turns `no-dynamic` off. */
function describe(value:Dynamic):String
	return '$value';

function main():Void
	println(describe(3));
