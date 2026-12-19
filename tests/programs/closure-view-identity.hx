// A closure is one value through every cast of it, as on HashLink: a Wasm cast to another signature wraps it in an adapter,
// which equality and further casts see through (WasmClosureIdentity).
function dynamicIdentity(value:Dynamic):Dynamic
	return value;

function main():Int {
	var genuine:Dynamic = dynamicIdentity;
	var first:Int->Int = cast genuine;
	var second:Int->Int = cast genuine;
	if (first != second)
		return 1;
	var erased:Dynamic = first;
	if (erased != genuine)
		return 2;
	var other:Dynamic = second;
	if (erased != other)
		return 3;
	var again:Int->Int = cast erased;
	if (again != first)
		return 4;
	var text:String->String = cast genuine;
	var erasedText:Dynamic = text;
	// Reflect.compareMethods sees no cast through, as HashLink's does not.
	if (erasedText != erased || Reflect.compareMethods(erasedText, genuine))
		return 5;
	if (first(41) != 41 || text("a") != "a")
		return 6;
	return 42;
}
