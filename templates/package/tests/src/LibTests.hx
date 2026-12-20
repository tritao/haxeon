import std.test.Expect;

/** Checks `Lib.greet`. */
@:test function greetsCaller():Void
	Expect.equal(Lib.greet("world"), "Hello, world from {{package}}!");
