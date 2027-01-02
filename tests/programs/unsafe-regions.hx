import runtime.memory.NativeArena;
import runtime.memory.NativeSpan;
import runtime.memory.RawPtr;

struct Sample {
	public var x:Int32;
	public var y:Int32;
}

unsafe function initSample(ptr:RawPtr<Sample>, x:Int32, y:Int32):Void {
	ptr.ref.x = x;
	ptr.ref.y = y;
}

unsafe function sumSamples(ptr:RawPtr<Sample>, count:Int):Int {
	var total = 0;
	for (i in 0...count) {
		var item = ptr.offset(i).load();
		total += item.x + item.y;
	}
	return total;
}

function main():Int {
	var arena = new NativeArena(128);
	var ptr:RawPtr<Sample> = arena.alloc(2);
	var none:RawPtr<Sample> = RawPtr.nullPtr();
	var unsafe = 10;
	if (ptr.isNull() || !none.isNull())
		return 1;
	var sum = unsafe {
		initSample(ptr, 5, 7);
		initSample(ptr.offset(1), 9, 11);
		sumSamples(ptr, 2);
	};
	var span = unsafe {
		new NativeSpan<Sample>(ptr, 2)
	};
	var checked = span.get(0).x + span.get(1).y;
	arena.dispose();
	return (sum == 32 && checked == 16 && unsafe == 10) ? 42 : 2;
}
