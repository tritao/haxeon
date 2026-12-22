/** Closure casts between signatures of one arity, each adapted through its target's one adapter (Wasm). */
class AdapterReceiver {
	public var base:Int;
	public function new(base:Int) this.base = base;
	public function plus(value:Int):Int return base + value;
}

function twice(value:Int):Int return value * 2;
function half(value:Float):Float return value / 2;
function shout(text:String):String return text + "!";
function apply(callback:Int->Int):Int return callback(20);
function pair(left:Int, right:String):String return right + left;

interface AdapterSized {
	function size():Int;
}

/** A value that Dynamic holds in a box when it came through its interface. */
struct AdapterSpan implements AdapterSized {
	public final length:Int;
	public final scale:Float;

	public function new(length:Int, scale:Float) {
		this.length = length;
		this.scale = scale;
	}

	public function size():Int return length;
}

enum AdapterColor {
	Red;
	Green;
	Blue;
}

// Each source shares one argument and its result with the target and differs in the first argument, so the shared
// values cross the adapter through Dynamic. Float32 is not yet a runtime value type, so no closure can take one.
@:nullSafety(Off)
function sharedBytes(first:Int, value:std.bytes.Bytes):std.bytes.Bytes return value.length == first ? value : null;
@:nullSafety(Off)
function sharedRaw(first:Int, value:runtime.RawBytes):runtime.RawBytes return first == 1 ? value : null;
@:nullSafety(Off)
function sharedAbstract(first:Int,
		value:runtime.NativeHandle<"adapter_handle">):runtime.NativeHandle<"adapter_handle"> return first == 1
	? value : null;
function sharedTag(first:Int, value:AdapterColor):AdapterColor return first == 1 ? value : Red;
function sharedInt64(first:Int, value:Int64):Int64 return value + first;
function sharedSpan(first:Int, value:AdapterSpan):AdapterSpan return new AdapterSpan(value.length + first, value.scale);
function sharedSized(first:Int, value:AdapterSized):AdapterSized return value.size() == first
	? value : new AdapterSpan(first, 0);
function sharedBool(first:Int, value:Bool):Bool return first == 1 ? value : !value;
function sharedNested(first:Int, @:escaping value:Int->Int):Int->Int return first == 1 ? value : twice;
function sharedNumbers(first:Int, value:Array<Int>):Array<Int> return first == value.length ? value : [first];
function sharedNullable(first:Int, value:Null<Float>):Null<Float> return first == 1 ? value : null;

function sharedValues():Int {
	var dynamicSpan:Dynamic = sharedSpan;
	var spanView:(Dynamic, AdapterSpan) -> AdapterSpan = cast dynamicSpan;
	var span = spanView(2, new AdapterSpan(3, 1.5));
	if (span.length != 5 || span.scale != 1.5) return 30;
	var dynamicSized:Dynamic = sharedSized;
	var sizedView:(Dynamic, AdapterSized) -> AdapterSized = cast dynamicSized;
	if (sizedView(4, new AdapterSpan(4, 1)).size() != 4 || sizedView(6, new AdapterSpan(4, 1)).size() != 6) return 31;
	var dynamicBool:Dynamic = sharedBool;
	var boolView:(Dynamic, Bool) -> Bool = cast dynamicBool;
	if (!boolView(1, true) || boolView(1, false) || boolView(2, true)) return 32;
	var dynamicNested:Dynamic = sharedNested;
	var nestedView:(Dynamic, Int -> Int) -> (Int -> Int) = cast dynamicNested;
	if (nestedView(1, value -> value + 1)(4) != 5 || nestedView(2, value -> value + 1)(4) != 8) return 33;
	var dynamicNumbers:Dynamic = sharedNumbers;
	var numbersView:(Dynamic, Array<Int>) -> Array<Int> = cast dynamicNumbers;
	var numbers = [5, 6];
	if (numbersView(2, numbers) != numbers || numbersView(9, numbers)[0] != 9) return 34;
	var dynamicNullable:Dynamic = sharedNullable;
	var nullableView:(Dynamic, Null<Float>) -> Null<Float> = cast dynamicNullable;
	if (nullableView(1, 2.5) != 2.5 || nullableView(1, null) != null || nullableView(2, 2.5) != null) return 35;
	// A result the target does not return.
	var dynamicTwice:Dynamic = twice;
	var silent:Dynamic->Void = cast dynamicTwice;
	silent(3);
	return 42;
}

function sharedTypes():Int {
	var bytes = std.bytes.Bytes.alloc(3);
	bytes.set(1, 7);
	var dynamicBytes:Dynamic = sharedBytes;
	var bytesView:(Dynamic, std.bytes.Bytes) -> std.bytes.Bytes = cast dynamicBytes;
	var bytesResult = bytesView(3, bytes);
	if (bytesResult != bytes || bytesResult.get(1) != 7) return 20;
	// Wasm GC has no raw view of Bytes yet.
	#if !wasmgc
	var raw:runtime.RawBytes = bytes.getData();
	var dynamicRaw:Dynamic = sharedRaw;
	var rawView:(Dynamic, runtime.RawBytes) -> runtime.RawBytes = cast dynamicRaw;
	var rawResult = rawView(1, raw);
	if (rawResult != raw || rawView(2, raw) != null) return 21;
	#end
	var dynamicAbstract:Dynamic = sharedAbstract;
	var abstractView:(Dynamic,
		runtime.NativeHandle<"adapter_handle">) -> runtime.NativeHandle<"adapter_handle"> = cast dynamicAbstract;
	if (@:nullSafety(Off) abstractView(1, null) != null) return 22;
	var dynamicTag:Dynamic = sharedTag;
	var tagView:(Dynamic, AdapterColor) -> AdapterColor = cast dynamicTag;
	if (tagView(1, Blue) != Blue || tagView(2, Green) != Red) return 23;
	var dynamicInt64:Dynamic = sharedInt64;
	var int64View:(Dynamic, Int64) -> Int64 = cast dynamicInt64;
	var big = std.Int64.make(1, 5);
	var int64Result = int64View(2, big);
	if (int64Result.high != 1 || int64Result.low != 7) return 24;
	return 42;
}

function main():Int {
	var shared = sharedTypes();
	if (shared != 42) return shared;
	var values = sharedValues();
	if (values != 42) return values;
	// Int result read as Float.
	var source:Dynamic = twice;
	var asFloat:Int->Float = cast source;
	if (asFloat(3) != 6.0) return 1;
	// A Dynamic call boxes an Int argument for a Float parameter.
	var dynamicHalf:Dynamic = half;
	if (dynamicHalf(5) != 2.5) return 2;
	// String through Dynamic and back.
	var shoutDynamic:Dynamic = shout;
	var erased:Dynamic->Dynamic = cast shoutDynamic;
	if (erased("hi") != "hi!") return 3;
	// A function argument converted on the way in.
	var applyDynamic:Dynamic = apply;
	var applyErased:Dynamic->Dynamic = cast applyDynamic;
	if (applyErased(twice) != 40) return 4;
	// A bound closure, adapted, then cast again to a third signature.
	var bound:Dynamic = new AdapterReceiver(40).plus;
	var boundFloat:Int->Float = cast bound;
	if (boundFloat(2) != 42.0) return 5;
	#if wasm
	// HashLink cannot call an adapter cast again; the Wasm adapter is a closure of its target signature.
	var again:Dynamic = boundFloat;
	var boundDynamic:Dynamic->Dynamic = cast again;
	if (boundDynamic(1) != 41) return 6;
	#end
	// Two arguments of different types.
	var pairDynamic:Dynamic = pair;
	var pairErased:(Dynamic, Dynamic) -> Dynamic = cast pairDynamic;
	if (pairErased(2, "x") != "x2") return 7;
	// The matching signature is the same closure, not an adapter.
	var same:Int->Int = cast source;
	if (same(21) != 42) return 8;
	return 42;
}
