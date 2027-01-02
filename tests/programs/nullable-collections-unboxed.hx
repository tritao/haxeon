// Nullable scalars and structs across Array, Map, HashMap, ObjectMap, Deque and RingBuffer stay unboxed
// (presence + payload, zero boxing allocations on get/set/push/pop/shift/unshift/iteration) across all 4 targets
// while preserving Map.exists for stored null, Array bounds/resize semantics, and Dynamic/generic boundaries.
import runtime.ObjectMap;
import std.RuntimeError;
import std.RuntimeErrorKind;
import std.collections.Deque;
import std.collections.HashMap;
import std.collections.RingBuffer;
import std.collections.SmallArray;
import std.collections.SortedMap;
#if hl
import std.memory.Collector;
#end

struct Entry {
	public final x:Int;
	public final y:Float;
}

class KeyObj {
	public final id:Int;

	public function new(id:Int)
		this.id = id;
}

function failsKind(action:() -> Void, kind:RuntimeErrorKind):Bool {
	try
		action()
	catch (error:RuntimeError)
		return error.kind == kind;
	return false;
}

function countPresentArray<T>(values:Array<Null<T>>):Int {
	var count = 0;
	for (value in values)
		if (value != null)
			count++;
	return count;
}

function countPresentMap<K, V>(map:Map<K, Null<V>>):Int {
	var count = 0;
	for (value in map)
		if (value != null)
			count++;
	return count;
}

function testArraySemantics():Int {
	// 1. Default null initialization via new Array<Null<S>>(n) and resize(n) (ADR 0030/0031).
	var ints = new Array<Null<Int>>(4);
	if (ints.length != 4 || ints[0] != null || ints[3] != null)
		return 1;
	ints[1] = 10;
	ints[3] = -7;
	ints.resize(6);
	if (ints.length != 6 || ints[1] != 10 || ints[3] != -7 || ints[4] != null || ints[5] != null)
		return 2;
	ints.resize(2);
	if (ints.length != 2 || ints[0] != null || ints[1] != 10)
		return 3;
	if (!failsKind(() -> {
		var _ = ints[2];
	}, IndexOutOfBounds))
		return 4;
	if (!failsKind(() -> {
		ints[-1] = 5;
	}, IndexOutOfBounds))
		return 5;

	// 2. Push, pop, shift, unshift, insert, copy, slice, splice, concat, reverse, indexOf, remove.
	var floats:Array<Null<Float>> = [1.5, null, 2.5];
	if (floats.push(null) != 4 || floats.push(3.5) != 5)
		return 6;
	if (floats.pop() != 3.5 || floats.pop() != null || floats.length != 3)
		return 7;
	if (floats.unshift(0.5) != 4 || floats.shift() != 0.5 || floats.length != 3)
		return 8;
	floats.insert(1, 1.75);
	if (floats.length != 4 || floats[1] != 1.75 || floats[2] != null)
		return 9;
	var copied = floats.copy();
	copied[0] = null;
	if (floats[0] != 1.5 || copied[0] != null || copied[3] != 2.5)
		return 10;
	var sliced = floats.slice(1, 3);
	if (sliced.length != 2 || sliced[0] != 1.75 || sliced[1] != null)
		return 11;
	var joined = sliced.concat([null, 9.0]);
	if (joined.length != 4 || joined[2] != null || joined[3] != 9.0)
		return 12;
	var removed = floats.splice(1, 2);
	if (removed.length != 2 || removed[0] != 1.75 || removed[1] != null || floats.length != 2)
		return 13;
	floats.reverse();
	if (floats[0] != 2.5 || floats[1] != 1.5)
		return 14;
	if (joined.indexOf(null) != 1 || !joined.remove(null) || joined.length != 3 || joined[1] != null)
		return 15;

	// 3. Bool, Int64, Float32, and all sized integer widths.
	var bools:Array<Null<Bool>> = [true, null, false];
	if (bools[0] != true || bools[1] != null || bools[2] != false)
		return 16;
	var bigs:Array<Null<Int64>> = [(100000000000:Int64), null, (-50000000000:Int64)];
	if (bigs[0] != (100000000000:Int64) || bigs[1] != null || bigs[2] != (-50000000000:Int64))
		return 17;
	var f32s:Array<Null<Float32>> = [1.25, null, -2.5];
	if (f32s[0] != (1.25:Float32) || f32s[1] != null || f32s[2] != (-2.5:Float32))
		return 18;
	var i8s:Array<Null<Int8>> = [-128, null, 127];
	var u8s:Array<Null<UInt8>> = [0, null, 255];
	var i16s:Array<Null<Int16>> = [-32768, null, 32767];
	var u16s:Array<Null<UInt16>> = [0, null, 65535];
	var u32s:Array<Null<UInt32>> = [0, null, 4000000001];
	var u64s:Array<Null<UInt64>> = [0, null, (100000000000:UInt64)];
	if (i8s[0] != -128 || i8s[1] != null || i8s[2] != 127)
		return 19;
	if (u8s[0] != 0 || u8s[1] != null || u8s[2] != 255)
		return 20;
	if (i16s[0] != -32768 || i16s[1] != null || i16s[2] != 32767)
		return 21;
	if (u16s[0] != 0 || u16s[1] != null || u16s[2] != 65535)
		return 22;
	if (u32s[0] != 0 || u32s[1] != null || u32s[2] != 4000000001)
		return 23;
	if (u64s[0] != 0 || u64s[1] != null || u64s[2] != (100000000000:UInt64))
		return 24;

	// 4. Generic boundary & iteration (for-in and key=>value).
	if (countPresentArray(ints) != 1 || countPresentArray(bools) != 2 || countPresentArray(bigs) != 2)
		return 25;
	var sum = 0, indexSum = 0;
	for (i => v in ints) {
		indexSum += i;
		if (v != null)
			sum += v;
	}
	if (sum != 10 || indexSum != 1)
		return 26;

	// 5. Dynamic escape, retype, aliasing, and cast rejections.
	var dynView:Array<Dynamic> = cast ints;
	if (dynView[0] != null || dynView[1] != 10)
		return 27;
	dynView[0] = 77;
	dynView[1] = null;
	if (ints[0] != 77 || ints[1] != null)
		return 28;
	dynView.push(88);
	if (ints.length != 3 || ints[2] != 88)
		return 29;
	if (!failsKind(() -> {
		dynView[0] = "not-an-int";
	}, InvalidCast))
		return 30;
	var rawDyn:Array<Dynamic> = [5, null, 9];
	var retyped:Array<Null<Int>> = cast rawDyn;
	if (retyped.length != 3 || retyped[0] != 5 || retyped[1] != null || retyped[2] != 9)
		return 31;
	retyped[1] = 12;
	if (rawDyn[1] != 12)
		return 32;
	var roundTripDyn:Dynamic = retyped;
	var roundTrip:Array<Null<Int>> = cast roundTripDyn;
	if (roundTrip[1] != 12)
		return 33;
	if (!failsKind(() -> {
		var badFlat:Array<Int> = cast roundTripDyn;
		if (badFlat.length < 0)
			throw "unreachable";
	}, InvalidCast))
		return 34;
	var flatInts:Array<Int> = [1, 2];
	var flatDyn:Dynamic = flatInts;
	if (!failsKind(() -> {
		var badNull:Array<Null<Int>> = cast flatDyn;
		if (badNull.length < 0)
			throw "unreachable";
	}, InvalidCast))
		return 35;
	if (!failsKind(() -> {
		var badFloat:Array<Null<Float>> = cast roundTripDyn;
		if (badFloat.length < 0)
			throw "unreachable";
	}, InvalidCast))
		return 36;
	var rawFloats:Array<Dynamic> = [1, null, 2.5];
	var retypedFloats:Array<Null<Float>> = cast rawFloats;
	if (retypedFloats[0] != 1.0 || retypedFloats[1] != null || retypedFloats[2] != 2.5)
		return 37;
	var badRaw:Array<Dynamic> = [1, "oops"];
	if (!failsKind(() -> {
		var bad:Array<Null<Int>> = cast badRaw;
		if (bad.length < 0)
			throw "unreachable";
	}, InvalidCast))
		return 38;

	// 6. Array<Null<Struct>> semantics.
	var structs:Array<Null<Entry>> = [new Entry(3, 1.5), null];
	structs.push(new Entry(4, 2.5));
	if (structs[0]?.x != 3 || structs[1] != null || structs[2]?.y != 2.5)
		return 39;

	return 0;
}

function testMapSemantics():Int {
	// Critical invariant: m.set("a", null); m.exists("a") == true; m.get("a") == null;
	var sm:Map<String, Null<Int>> = [];
	sm.set("a", null);
	sm.set("b", 42);
	if (!sm.exists("a") || sm.get("a") != null)
		return 50;
	if (sm.exists("missing") || sm.get("missing") != null)
		return 51;
	if (!sm.exists("b") || sm.get("b") != 42)
		return 52;
	if (countPresentMap(sm) != 1)
		return 53;
	var copy = sm.copy();
	if (!copy.exists("a") || copy.get("a") != null || copy.get("b") != 42)
		return 54;
	if (!sm.remove("a") || sm.exists("a") || sm.remove("a"))
		return 55;
	sm.set("c", null);
	sm.set("d", 7);
	sm.set("e", 8);
	sm.set("f", null);
	sm.set("g", 9);
	if (!sm.exists("c") || !sm.exists("f") || sm.get("c") != null || sm.get("g") != 9)
		return 56;
	var seenKeys = 0, nonNullSum = 0;
	for (_ => v in sm) {
		seenKeys++;
		if (v != null)
			nonNullSum += v;
	}
	if (seenKeys != 6 || nonNullSum != 66)
		return 57;

	// Int-keyed maps with Float, Bool, Int64, Float32, UInt32, Struct.
	var imf:Map<Int, Null<Float>> = [1 => null, 2 => 3.5];
	if (!imf.exists(1) || imf.get(1) != null || imf.get(2) != 3.5 || imf.exists(3))
		return 58;
	var imb:Map<String, Null<Bool>> = ["no" => false, "nil" => null, "yes" => true];
	if (!imb.exists("nil") || imb.get("nil") != null || imb.get("no") != false || imb.get("yes") != true)
		return 59;
	var im64:Map<Int, Null<Int64>> = [1 => null, 2 => (90000000000:Int64)];
	if (!im64.exists(1) || im64.get(1) != null || im64.get(2) != (90000000000:Int64))
		return 60;
	var im32:Map<Int, Null<UInt32>> = [1 => null, 2 => 4000000001];
	if (!im32.exists(1) || im32.get(1) != null || im32.get(2) != 4000000001)
		return 61;
	var imf32:Map<String, Null<Float32>> = ["nil" => null, "v" => 1.5];
	if (!imf32.exists("nil") || imf32.get("nil") != null || imf32.get("v") != (1.5:Float32))
		return 62;
	var ims:Map<Int, Null<Entry>> = [1 => null, 2 => new Entry(9, 4.5)];
	if (!ims.exists(1) || ims.get(1) != null || ims.get(2)?.x != 9)
		return 63;

	// Direct HashMap & ObjectMap with Null<Scalar>.
	var hm = new HashMap<String, Null<Int>>();
	hm.set("nil", null);
	hm.set("val", 123);
	if (!hm.exists("nil") || hm.get("nil") != null || hm.get("val") != 123)
		return 64;
	var k1 = new KeyObj(1), k2 = new KeyObj(2);
	var om = new ObjectMap<KeyObj, Null<Int>>();
	om.set(k1, null);
	om.set(k2, 55);
	if (!om.exists(k1) || om.get(k1) != null || om.get(k2) != 55)
		return 65;

	var sorted = new SortedMap<String, Null<Int>>();
	sorted.set("a", null);
	sorted.set("b", 19);
	if (!sorted.exists("a") || sorted.get("a") != null || sorted.get("b") != 19)
		return 66;
	var small = new SmallArray<Null<Int>>();
	small.push(null);
	small.push(7);
	if (small.get(0) != null || small.get(1) != 7)
		return 67;

	return 0;
}

/** Zero-allocation census shared between HashLink/C (in main) and Wasm32/Wasm-GC parity. */
class NullableCollectionCensus {
	static var intArr:Null<Array<Null<Int>>> = null;
	static var floatArr:Null<Array<Null<Float>>> = null;
	static var boolArr:Null<Array<Null<Bool>>> = null;
	static var i64Arr:Null<Array<Null<Int64>>> = null;
	static var f32Arr:Null<Array<Null<Float32>>> = null;
	static var i8Arr:Null<Array<Null<Int8>>> = null;
	static var u8Arr:Null<Array<Null<UInt8>>> = null;
	static var i16Arr:Null<Array<Null<Int16>>> = null;
	static var u16Arr:Null<Array<Null<UInt16>>> = null;
	static var u32Arr:Null<Array<Null<UInt32>>> = null;
	static var u64Arr:Null<Array<Null<UInt64>>> = null;
	static var structArr:Null<Array<Null<Entry>>> = null;
	static var stackArr:Null<Array<Null<Int>>> = null;
	static var queueArr:Null<Array<Null<Float>>> = null;
	static var strMap:Null<Map<String, Null<Int>>> = null;
	static var intMap:Null<Map<Int, Null<Float>>> = null;
	static var i64Map:Null<Map<Int, Null<Int64>>> = null;
	static var hashMap:Null<HashMap<Int, Null<Int>>> = null;
	static var objMap:Null<ObjectMap<KeyObj, Null<Int>>> = null;
	static var objKey0:Null<KeyObj> = null;
	static var objKey1:Null<KeyObj> = null;
	static var deque:Null<Deque<Int>> = null;
	static var ring:Null<RingBuffer<Float>> = null;
	static var sortedMap:Null<SortedMap<Int, Null<Int>>> = null;

	public static function prepare():Void {
		intArr = new Array<Null<Int>>(8);
		floatArr = new Array<Null<Float>>(8);
		boolArr = new Array<Null<Bool>>(8);
		i64Arr = new Array<Null<Int64>>(8);
		f32Arr = new Array<Null<Float32>>(8);
		i8Arr = new Array<Null<Int8>>(8);
		u8Arr = new Array<Null<UInt8>>(8);
		i16Arr = new Array<Null<Int16>>(8);
		u16Arr = new Array<Null<UInt16>>(8);
		u32Arr = new Array<Null<UInt32>>(8);
		u64Arr = new Array<Null<UInt64>>(8);
		structArr = new Array<Null<Entry>>(8);
		stackArr = [];
		stackArr.push(0);
		stackArr.pop();
		queueArr = [];
		queueArr.push(0.0);
		queueArr.pop();
		var sm:Map<String, Null<Int>> = ["k0" => null, "k1" => 1];
		for (_ in sm) {}
		strMap = sm;
		var im:Map<Int, Null<Float>> = [0 => null, 1 => 1.5];
		for (_ in im) {}
		intMap = im;
		var im64:Map<Int, Null<Int64>> = [0 => null, 1 => (10:Int64)];
		i64Map = im64;
		var hm = new HashMap<Int, Null<Int>>();
		hm.set(0, null);
		hm.set(1, 5);
		hashMap = hm;
		var k0 = new KeyObj(0), k1 = new KeyObj(1);
		objKey0 = k0;
		objKey1 = k1;
		var om = new ObjectMap<KeyObj, Null<Int>>();
		om.set(k0, null);
		om.set(k1, 9);
		objMap = om;
		var d = new Deque<Int>();
		d.pushBack(1);
		d.popFront();
		deque = d;
		var r = new RingBuffer<Float>(4);
		ring = r;
		var sorted = new SortedMap<Int, Null<Int>>();
		sorted.set(0, null);
		sorted.set(1, 3);
		sortedMap = sorted;
	}

	public static function perform(n:Int):Int {
		var ia = intArr, fa = floatArr, ba = boolArr, la = i64Arr, f32a = f32Arr, sa = structArr;
		var i8a = i8Arr, u8a = u8Arr, i16a = i16Arr, u16a = u16Arr, u32a = u32Arr, u64a = u64Arr;
		var st = stackArr, qu = queueArr;
		var sm = strMap, im = intMap, im64 = i64Map, hm = hashMap, om = objMap;
		var k0 = objKey0, k1 = objKey1, d = deque, r = ring, sorted = sortedMap;
		if (ia == null || fa == null || ba == null || la == null || f32a == null || sa == null
			|| i8a == null || u8a == null || i16a == null || u16a == null || u32a == null || u64a == null
			|| st == null || qu == null || sm == null || im == null || im64 == null || hm == null || om == null
			|| k0 == null || k1 == null || d == null || r == null || sorted == null)
			return -1;
		var checks = 0;
		for (i in 0...n) {
			var slot = i & 7;
			var nonNull = (i & 1) == 0;
			ia[slot] = nonNull ? i : null;
			fa[slot] = nonNull ? i * 0.5 : null;
			ba[slot] = nonNull ? (i & 2) == 0 : null;
			la[slot] = nonNull ? (i:Int64) : null;
			f32a[slot] = nonNull ? (cast(i * 0.25):Float32) : null;
			i8a[slot] = nonNull ? (cast(i & 0x7f):Int8) : null;
			u8a[slot] = nonNull ? (cast(i & 0xff):UInt8) : null;
			i16a[slot] = nonNull ? (cast(i & 0x7fff):Int16) : null;
			u16a[slot] = nonNull ? (cast(i & 0xffff):UInt16) : null;
			u32a[slot] = nonNull ? (cast i:UInt32) : null;
			u64a[slot] = nonNull ? (cast i:UInt64) : null;
			sa[slot] = nonNull ? new Entry(i, i * 0.5) : null;
			var iv = ia[slot];
			var fv = fa[slot];
			var bv = ba[slot];
			var lv = la[slot];
			var f32v = f32a[slot];
			var i8v = i8a[slot];
			var u8v = u8a[slot];
			var i16v = i16a[slot];
			var u16v = u16a[slot];
			var u32v = u32a[slot];
			var u64v = u64a[slot];
			var sv = sa[slot];
			if ((iv != null) == nonNull && (fv != null) == nonNull && (bv != null) == nonNull
				&& (lv != null) == nonNull && (f32v != null) == nonNull && (i8v != null) == nonNull
				&& (u8v != null) == nonNull && (i16v != null) == nonNull && (u16v != null) == nonNull
				&& (u32v != null) == nonNull && (u64v != null) == nonNull && (sv != null) == nonNull)
				checks++;

			// Push/pop & unshift/shift on pre-reserved arrays.
			st.push(nonNull ? i : null);
			var popped = st.pop();
			qu.unshift(nonNull ? i * 0.5 : null);
			var shifted = qu.shift();
			if ((popped != null) == nonNull && (shifted != null) == nonNull)
				checks++;

			// Iteration over Array<Null<Int>>.
			var seen = 0;
			for (elem in ia)
				if (elem != null)
					seen++;
			if (seen >= 0)
				checks++;

			// Map<String, Null<Int>>, Map<Int, Null<Float>>, Map<Int, Null<Int64>>, HashMap, ObjectMap set/get/iter.
			sm.set("k0", nonNull ? i : null);
			im.set(0, nonNull ? i * 0.5 : null);
			im64.set(0, nonNull ? (i:Int64) : null);
			hm.set(0, nonNull ? i : null);
			om.set(k0, nonNull ? i : null);
			if ((sm.get("k0") != null) == nonNull && (im.get(0) != null) == nonNull
				&& (im64.get(0) != null) == nonNull && (hm.get(0) != null) == nonNull
				&& (om.get(k0) != null) == nonNull)
				checks++;

			var mapSeen = 0;
			for (mv in sm)
				if (mv != null)
					mapSeen++;
			for (mv in im)
				if (mv != null)
					mapSeen++;
			if (mapSeen >= 0)
				checks++;

			// Deque<Int>, RingBuffer<Float> & SortedMap<Int, Null<Int>> (backed by Array<Null<T>>).
			d.pushBack(i);
			var dv = d.popFront();
			r.push(i * 0.5);
			var rv = r.get(r.length - 1);
			sorted.set(0, nonNull ? i : null);
			if (dv == i && rv == i * 0.5 && (sorted.get(0) != null) == nonNull)
				checks++;
		}
		return checks;
	}
}

function main():Int {
	var arrErr = testArraySemantics();
	if (arrErr != 0)
		return arrErr;
	var mapErr = testMapSemantics();
	if (mapErr != 0)
		return mapErr;

	NullableCollectionCensus.prepare();
	// Warm up any one-time table/walk-record allocations once before measuring.
	if (NullableCollectionCensus.perform(4) != 24)
		return 70;
	#if hl
	var before = Collector.allocations();
	#end
	if (NullableCollectionCensus.perform(1000) != 6000)
		return 71;
	#if hl
	if (Collector.allocations() != before)
		return 72;
	#end
	return 42;
}
