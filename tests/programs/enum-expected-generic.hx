// Deliberate Haxeon improvement over stock Haxe: expected type propagates through generic
// constructor/call arguments (`take(new Box(Set(1)))`), resolving bare enum constructors
// against the expected enum even when another enum in scope shares the same case name.

enum Ins {
	Set(v:Int);
	Clear;
}

enum OtherOp {
	Set(label:String);
}

class Box<T> {
	public var value:T;

	public function new(value:T) {
		this.value = value;
	}
}

function take(b:Box<Ins>):Int {
	return switch b.value {
		case Set(v): v;
		case Clear: 0;
	};
}

function takeOther(b:Box<OtherOp>):String {
	return switch b.value {
		case Set(label): label;
	};
}

function main():Int {
	if (take(new Box(Set(42))) != 42)
		throw "expected Ins.Set(42)";
	if (take(new Box(Clear)) != 0)
		throw "expected Ins.Clear";
	if (takeOther(new Box(Set("ok"))) != "ok")
		throw "expected OtherOp.Set";
	return 42;
}
