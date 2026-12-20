struct PointerAnchor {
	public final id:Int;
	public function new(id:Int) this.id = id;
}
class PointerHolder<A, B> {
	public var anchor:A;
	public var value:B;
	public function new(anchor:A, value:B) {
		this.anchor = anchor;
		this.value = value;
	}
}
#if !wasm
@:hlNative("haxeon_runtime", "__bytes_get_data") extern function pointerData(bytes:std.bytes.Bytes):runtime.RawBytes;
#end
class PointerOnlyHolder<T> {
	public var value:T;
	public function new(value:T) this.value = value;
}
interface PointerSourceView<T> {
	function get():T;
	function put(value:T):Void;
}
class PointerSource implements PointerSourceView<runtime.RawBytes> {
	public var pointer:runtime.RawBytes;
	public function new(value:runtime.RawBytes) pointer = value;
	public function get():runtime.RawBytes return pointer;
	public function put(value:runtime.RawBytes):Void pointer = value;
}
function pointerIdentity<T>(value:T):T return value;
class PointerBoundaryCensus {
	static var holder:Null<PointerHolder<PointerAnchor, runtime.RawBytes>> = null;
	static var single:Null<PointerOnlyHolder<runtime.RawBytes>> = null;
	static var pointer:Null<runtime.RawBytes> = null;
	public static function prepare(value:runtime.RawBytes):Int {
		pointer = value;
		var h = new PointerHolder<PointerAnchor, runtime.RawBytes>(new PointerAnchor(1), value);
		var s = new PointerOnlyHolder<runtime.RawBytes>(value);
		holder = h;
		single = s;
		var view:PointerHolder<Dynamic, Dynamic> = h;
		var saved:Dynamic = value;
		var again:Dynamic = value;
		if (saved != again) return 15;
		var bad:Dynamic = 12;
		if (saved == bad) return 16;
		var singleView:PointerOnlyHolder<Dynamic> = s;
		var singleRejected = false;
		try singleView.value = bad catch (_:Dynamic) singleRejected = true;
		if (!singleRejected || s.value != value) return 17;
		singleView.value = saved;
		var castRejected = false;
		try {
			var invalid:runtime.RawBytes = cast bad;
			if (invalid != null) return 9;
		} catch (_:Dynamic) castRejected = true;
		if (!castRejected) return 10;
		var absent:Dynamic = null;
		var nullPointer:runtime.RawBytes = cast absent;
		if (nullPointer != null) return 11;
		var source = new PointerSource(value);
		var sourceView:PointerSourceView<Dynamic> = source;
		var interfaceValue:Dynamic = sourceView.get();
		sourceView.put(interfaceValue);
		if (source.pointer != value) return 12;
		var interfaceRejected = false;
		try sourceView.put(bad) catch (_:Dynamic) interfaceRejected = true;
		if (!interfaceRejected || source.pointer != value) return 13;
		sourceView.put(null);
		if (source.pointer != null) return 14;
		sourceView.put(interfaceValue);
		var rejected = false;
		try view.value = 12 catch (_:Dynamic) rejected = true;
		if (!rejected || h.value != value) return 1;
		view.value = saved;
		if (h.value != value) return 2;
		var read:Dynamic = view.value;
		var restored:runtime.RawBytes = cast read;
		if (restored != value) return 3;
		return 42;
	}
	public static function perform(n:Int):Int {
		var h = holder, s = single;
		if (h == null || s == null) return -1;
		var count = 0;
		for (_ in 0...n) if (pointerIdentity(h.value) == pointer && s.value == pointer) count++;
		return count;
	}
	public static function clear():Int {
		var h = holder;
		if (h == null) return 4;
		var view:PointerHolder<Dynamic, Dynamic> = h;
		view.value = null;
		return h.value == null ? 42 : 4;
	}
}
function main():Int {
	#if !wasm
	var owner = std.bytes.Bytes.alloc(4);
	var value = pointerData(owner);
	if (PointerBoundaryCensus.prepare(value) != 42) return 5;
	var before = std.memory.Collector.allocatedBytes();
	if (PointerBoundaryCensus.perform(8) != 8 || PointerBoundaryCensus.perform(1024) != 1024) return 6;
	if (std.memory.Collector.allocatedBytes() != before) return 7;
	if (PointerBoundaryCensus.clear() != 42) return 8;
	#end
	return 42;
}
