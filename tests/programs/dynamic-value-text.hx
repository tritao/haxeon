// The text of a Dynamic value of every kind: an object's comes from its own class, whichever of its superclasses declares
// `toString`, and a value that is no object is told from one first.
import runtime.ValueText;

class Plain {
	public function new() {}
}

class PlainChild extends Plain {}

class Named {
	final name:String;

	public function new(name:String)
		this.name = name;

	public function toString():String
		return 'named $name';
}

class Inherits extends Named {}

class Overrides extends Named {
	override public function toString():String
		return 'over ${super.toString()}';
}

class InheritsOverride extends Overrides {}

class Box<T> {
	public final value:T;

	public function new(value:T)
		this.value = value;

	public function toString():String
		return 'box $value';
}

enum Shape {
	Dot;
	Circle(radius:Float, label:Dynamic);
}

function text(value:Dynamic):String
	return ValueText.of(value);

function main():Int {
	var cases:Array<{value:Dynamic, text:String}> = [
		{value: null, text: "null"},
		{value: "words", text: "words"},
		{value: 7, text: "7"},
		{value: -2147483648, text: "-2147483648"},
		{value: 2.5, text: "2.5"},
		{value: true, text: "true"},
		{value: false, text: "false"},
		{value: new Plain(), text: "Plain"},
		{value: new PlainChild(), text: "PlainChild"},
		{value: new Named("a"), text: "named a"},
		{value: new Inherits("b"), text: "named b"},
		{value: new Overrides("c"), text: "over named c"},
		{value: new InheritsOverride("d"), text: "over named d"},
		{value: new Box<Int>(3), text: "box 3"},
		{value: new Box<Dynamic>(new Inherits("e")), text: "box named e"},
		{value: Dot, text: "Dot"},
		{value: Circle(1.5, new Overrides("f")), text: "Circle(1.5,over named f)"}
	];
	for (index in 0...cases.length)
		if (text(cases[index].value) != cases[index].text) {
			println('case $index: ${text(cases[index].value)}, expected ${cases[index].text}');
			return index + 1;
		}
	return 42;
}
