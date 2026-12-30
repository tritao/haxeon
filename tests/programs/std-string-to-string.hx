import runtime.ValueText;

class Label {
	public var renders = 0;

	final text:String;

	public function new(text:String)
		this.text = text;

	public function toString():String {
		renders++;
		return "label:" + text;
	}
}

class Loud extends Label {
	public function new(text:String)
		super(text);

	override public function toString():String
		return super.toString().toUpperCase();
}

class Plain {
	public function new() {}
}

abstract Cents(Int) from Int {
	public function toString():String
		return "$" + this;
}

enum Shape:Int {
	Circle = 1;
	Square = 2;
}

enum abstract Access(Int) implements Flags {
	var Read = 1;
	var Write = 2;
}

// Std.string, concatenation, and interpolation of objects use their toString. Std.string is an ordinary function of a
// Dynamic: an abstract, a raw-value enum or a Flags enum abstract has no run-time type, so it prints its underlying
// value, where concatenation and interpolation, which know the static type, print its toString or names.
function main():Int {
	var label = new Label("a");
	var described:Dynamic = new Loud("b");
	if (ValueText.of(label) != "label:a" || "[" + label + "]" != "[label:a]" || '${label}' != "label:a")
		return 1;
	if (ValueText.of(described) != "LABEL:B" || label.renders != 3)
		return 2;
	if (ValueText.of(new Plain()) != "Plain")
		return 3;
	if (ValueText.of(12.7) != "12.7" || ValueText.of(40.0) != "40"
		|| ValueText.of(Math.round((0.1 + 0.2) * 1000) / 1000) != "0.3")
		return 4;
	var cents:Cents = 5, shape = Shape.Square, access = Access.Read | Access.Write;
	if (ValueText.of(cents) != "5" || '$cents' != "$5" || "" + cents != "$5")
		return 5;
	if (ValueText.of(shape) != "2" || '$shape' != "Square" || ValueText.of(access) != "3"
		|| '$access' != "Access[Read | Write]")
		return 6;
	return 42;
}
