import runtime.memory.NativeArena;
import runtime.memory.RawPtr;

// An address computed when its base, its index and its result all live in the frame. The x86-64 JIT has one temporary for
// the three, and once loaded the index over the base, so the store went through twice the index. The base and the index
// are stack arguments. The result lives across the call a pointer store makes while the collector marks, and the other
// values hold every register that survives a call.

/** Stores `value` `offset` bytes into `slots`. */
function store(a:Int, b:Int, c:Int, d:Int, e:Int, value:RawPtr<Int32>, call:Int->Int, slots:RawPtr<RawPtr<Int32>>,
		offset:Int):Int {
	var f = a + b, g = b + c, h = c + d;
	unsafe {
		slots.byteOffset(offset).store(value);
	}
	var result = call(a);
	result += a * b + c * d + e * f + g * h;
	result += a * d + b * e + f * h + g * c;
	result += call(result);
	return result + a + b + c + d + e + f + g + h;
}

function main():Int {
	var arena = new NativeArena(256);
	var values:RawPtr<Int32> = arena.alloc(8);
	var slots:RawPtr<RawPtr<Int32>> = arena.alloc(8);
	unsafe {
		for (index in 0...8)
			slots.offset(index).store(RawPtr.nullPtr());
	}
	// Chosen at run time, so the call is not inlined and the arguments stay on the stack.
	var stores = [store, store];
	var correct = true;
	for (index in 0...8)
		if (stores[index & 1](1, 2, 3, 4, 5, unsafe {
			values.offset(index)
		}, value -> value & 1, slots,
			index * 8) != 146)
			correct = false;
	unsafe {
		for (index in 0...8)
			if (slots.offset(index).load() != values.offset(index))
				correct = false;
	}
	arena.dispose();
	return correct ? 42 : 1;
}
