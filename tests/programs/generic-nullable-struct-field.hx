// A nullable struct field of a generic class: its erased object holds the field as a reference, so a null test reads that,
// as for any reference, where a non-generic class tests the inline presence flag.
struct Style implements Equatable {
	public var x:Int;

	public function new()
		x = 0;
}

class Widget<T> {
	public final style:Null<Style>;
	final value:T;

	public function new(value:T, ?style:Style) {
		this.value = value;
		this.style = style;
	}

	public function styled():Bool
		return this.style != null;

	public function styledInLambda():Bool {
		var test = () -> this.style == null;
		return !test();
	}
}

class Plain {
	public final style:Null<Style>;

	public function new(?style:Style)
		this.style = style;

	public function styled():Bool
		return style != null;
}

function main():Int {
	var given = new Style();
	given.x = 5;
	var none = new Widget<String>("a"), some = new Widget<String>("b", given);
	if (none.styled() || !some.styled())
		return 1;
	if (none.styledInLambda() || !some.styledInLambda())
		return 2;
	var style = some.style;
	if (style == null || style.x != 5)
		return 3;
	if (new Plain().styled() || !new Plain(given).styled())
		return 4;
	return 42;
}
