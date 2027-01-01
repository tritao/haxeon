// A sized scalar keeps its value where it leaves through a slot to a box: a function's result called through Dynamic or
// as a closure, and an anonymous structure's field read through Dynamic or reflection (ADR 0024 step 6).
import runtime.DynamicAccess;

class Source {
	public function new() {}

	public function big():UInt32
		return 4000000000;

	public function small():Int8
		return -5;

	public function short(value:Int16):Int16
		return value;
}

class Derived extends Source {
	override public function big():UInt32
		return 4000000002;
}

interface Measure {
	function size():UInt32;
}

struct Span implements Measure {
	final value:UInt32;

	public function new(value:UInt32)
		this.value = value;

	public function size():UInt32
		return value;
}

class Holder<T> {
	public function new() {}

	public function get():UInt32
		return 4000000003;
}

class WideHolder extends Holder<String> {
	override public function get():UInt32
		return 4000000004;
}

// A struct's methods are called through a forwarder to a clone that takes its fields: the forwarder's result is held in the
// compute type too, which shows where nothing inlines it away (`--no-inline`, an AOT build).
struct Totals {
	final first:Int;
	final second:Int;

	public function new(first:Int, second:Int) {
		this.first = first;
		this.second = second;
	}

	public function byte():UInt8
		return cast(first + second);

	public function difference():Int16
		return cast(first - second);

	public function wide():UInt64
		return 5000000000;

	public function single():Float32
		return 1.5;

	public function word(present:Bool):Null<UInt32>
		return present ? 4000000006 : null;

	public function tiny(present:Bool):Null<Int8>
		return present ? -7 : null;
}

function main():Int {
	var source = new Source(), dynamic:Dynamic = source;
	if ('${[dynamic.big(), dynamic.small(), dynamic.short(-300)]}' != "[4000000000,-5,-300]")
		return 1;
	var read:Void->UInt32 = source.big, closure:Dynamic = read;
	if ('${closure()}' != "4000000000" || read() != 4000000000)
		return 2;
	var structure:{big:UInt32, small:Int8, word:UInt16} = {big: 4000000000, small: -5, word: 65000},
		view:Dynamic = structure;
	if ('${[view.big, view.small, view.word, DynamicAccess.field(structure, "big")]}'
		!= "[4000000000,-5,65000,4000000000]")
		return 3;
	structure.big = 4000000001;
	if (structure.big != 4000000001 || '${view.big}' != "4000000001")
		return 4;
	// Calls no inlining reaches: an override through a method reference, an interface a struct implements, a generic owner
	// erased to Dynamic, and a structure's printed form.
	var source:Source = new Derived(), reference:Void->UInt32 = source.big, referenced:Dynamic = reference;
	if (reference() != 4000000002 || '${referenced()}' != "4000000002")
		return 5;
	var measure:Measure = new Span(4000000005), measured:Dynamic = measure;
	if (measure.size() != 4000000005 || '${measured.size()}' != "4000000005")
		return 6;
	var holder:Holder<Dynamic> = cast new WideHolder();
	if (holder.get() != 4000000004)
		return 7;
	if ('$structure'.utf8Bytes().indexOf("4000000001") < 0)
		return 8;
	var totals = new Totals(200, 100);
	if (totals.byte() != 44 || totals.difference() != 100 || totals.wide() != 5000000000 || totals.single() != 1.5)
		return 9;
	var word = totals.word(true), tiny = totals.tiny(true);
	if (word != 4000000006 || totals.word(false) != null || tiny != -7 || totals.tiny(false) != null)
		return 10;
	return 42;
}
