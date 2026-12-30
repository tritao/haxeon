import std.Exception;
// What a host reports for an exception that escapes the guest (runtime.wasm.Uncaught): the harness calls each export,
// catches what escapes, and checks the text haxeon-host.js's uncaughtText gives for it.
function main():Int
	return 42;

function throwException():Void
	throw new Exception("the message, λ");

function throwString():Void
	throw "a thrown string";

function throwInt():Void
	throw 7;
