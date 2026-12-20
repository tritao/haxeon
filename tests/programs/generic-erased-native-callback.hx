struct CallbackAnchor {
	public final id:Int;
	public function new(id:Int) this.id = id;
}
class CallbackHolder<A, B> {
	public var anchor:A;
	public var value:B;
	public var storage:Null<Array<B>>;
	public function new(anchor:A, value:B) {
		this.anchor = anchor;
		this.value = value;
		storage = null;
	}
}
#if wasm
@:hlNative("haxeon_runtime",
	"nativeCallbackFromIndex") extern function callbackOf(index:Int):runtime.NativeHandle<"native_callback">;
@:hlNative("haxeon_runtime",
	"nativeCallbackIndex") extern function callbackIndex(value:runtime.NativeHandle<"native_callback">):Int;
#else
@:hlNative("haxeon_runtime", "native_callback_create") extern function createCallback(signature:std.bytes.Bytes,
		sizes:Null<std.bytes.Bytes>, nullable:Null<std.bytes.Bytes>,
		callback:Dynamic):runtime.NativeHandle<"native_callback">;
@:hlNative("haxeon_runtime",
	"native_callback_close") extern function closeCallback(callback:runtime.NativeHandle<"native_callback">):Bool;
#end
@:nullSafety(Off)
function nullCallback():runtime.NativeHandle<"native_callback"> return null;
class CallbackCensus {
	static var value:runtime.NativeHandle<"native_callback"> = nullCallback();
	public static function prepare(callback:runtime.NativeHandle<"native_callback">):Void value = callback;
	public static function perform(n:Int):Int {
		var count = 0;
		for (_ in 0...n) if (identity(value) == value) count++;
		return count;
	}
	static function identity(callback:runtime.NativeHandle<"native_callback">):runtime.NativeHandle<"native_callback"> return callback;
}
function checkCallback(value:runtime.NativeHandle<"native_callback">):Int {
	var holder = new CallbackHolder<CallbackAnchor, runtime.NativeHandle<"native_callback">>(new CallbackAnchor(1),
		value);
	var view:CallbackHolder<Dynamic, Dynamic> = holder;
	var rejected = false;
	try view.value = 12 catch (_:Dynamic) rejected = true;
	if (!rejected || holder.value != value) return 1;
	var saved:Dynamic = value;
	var savedAgain:Dynamic = value;
	var number:Dynamic = 123;
	if (saved != savedAgain || (value != null && saved == number)) return 7;
	view.value = saved;
	if (holder.value != value) return 2;
	var restored:runtime.NativeHandle<"native_callback"> = cast view.value;
	if (restored != value) return 3;
	view.value = null;
	if (holder.value != null) return 4;
	return 42;
}
function main():Int {
	if (checkCallback(nullCallback()) != 42) return 5;
	#if wasm
	var callback = callbackOf(123);
	if (checkCallback(callback) != 42 || callbackIndex(callback) != 123) return 6;
	var bad:Dynamic = 123;
	var castRejected = false;
	try {
		var invalid:runtime.NativeHandle<"native_callback"> = cast bad;
		if (invalid != null) return 8;
	}
		catch (_:Dynamic) castRejected = true;
	if (!castRejected) return 9;
	#else
	var callback = createCallback(std.bytes.Bytes.ofString(">0"), null, null, () -> {});
	if (checkCallback(callback) != 42) return 10;
	CallbackCensus.prepare(callback);
	var before = std.memory.Collector.allocatedBytes();
	if (CallbackCensus.perform(8) != 8 || CallbackCensus.perform(1024) != 1024
		|| std.memory.Collector.allocatedBytes() != before) return 11;
	if (!closeCallback(callback)) return 12;
	#end
	return 42;
}
