// A generic enum's constructor with nothing fixing its type parameter: the parameter is what a later statement fixes, or
// Dynamic, as in Haxe. The helpers a value of it needs (equality, reflection) are those of the type it ends with.
import runtime.ValueText;

enum Opt<T> {
	Some(v:T);
	None;
}

enum Eq<T:Equatable> implements Equatable {
	Has(v:T);
	Empty;
}

function show(value:Dynamic):String return ValueText.of(value);

function main():Int {
	var failures = 0;

	// Never fixed: Dynamic.
	if (ValueText.of(Opt.None) != "None") failures |= 1;
	var stored = Opt.None;
	if (ValueText.of(stored) != "None") failures |= 2;
	if (show(Opt.None) != "None") failures |= 4;
	if (!(Opt.None == Opt.None)) failures |= 8;
	if (!(stored == Opt.None)) failures |= 16;
	if (ValueText.of([Opt.None]) != "[None]") failures |= 32;
	if (!runtime.EnumOf.enumEq(Opt.None, Opt.None) || !runtime.EnumOf.enumEq(stored, Opt.None)) failures |= 64;

	// Fixed by a later statement, after the value already escaped to Dynamic.
	var later = Opt.None;
	if (ValueText.of(later) != "None") failures |= 128;
	if (!runtime.EnumOf.enumEq(later, Opt.None)) failures |= 256;
	later = Some(3);
	if (ValueText.of(later) != "Some(3)" || !runtime.EnumOf.enumEq(later, Some(3))) failures |= 512;

	// Declared equality: the operands of `==` meet, and the helper is the one of the type they end with.
	var left = Eq.Empty, right = Eq.Empty;
	if (!(left == right) || [left, right].indexOf(right) != 0) failures |= 1024;
	if (!runtime.EnumOf.enumEq(left, right)) failures |= 2048;
	left = Has(3);
	right = Has(3);
	// `equals` is an ordinary generic function (`haxe.EnumValueTools`), so its call needs the enum's type argument fixed.
	if (!(left == right) || !left.equals(right) || ValueText.of(left) != "Has(3)") failures |= 4096;
	var open = Eq.Empty, other = Eq.Empty;
	if (!(open == other) || [open].indexOf(other) != 0) failures |= 8192;

	return failures == 0 ? 42 : failures;
}
