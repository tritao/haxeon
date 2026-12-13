/** Checks `Lib.greet`. */
@:test function greetsCaller():Void {
	if (Lib.greet("world") != "Hello, world from {{package}}!")
		throw "unexpected greeting";
}
