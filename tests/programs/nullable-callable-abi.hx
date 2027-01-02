import runtime.DynamicAccess;
#if hl
import std.memory.Collector;
#end

struct Vec2 {
	public var x:Int;
	public var y:Int;

	public function new(x:Int, y:Int) {
		this.x = x;
		this.y = y;
	}
}

struct Envelope {
	public var tag:Int;
	public var pos:Null<Vec2>;

	public function new(tag:Int, pos:Null<Vec2>) {
		this.tag = tag;
		this.pos = pos;
	}
}

class Shifter {
	public var delta:Int;

	public function new(delta:Int)
		this.delta = delta;

	public function shiftVec(v:Null<Vec2>):Null<Vec2>
		return v == null ? null : new Vec2(v.x + delta, v.y - delta);

	public function bumpInt(v:Null<Int>):Null<Int>
		return v == null ? null : v + delta;
}

class CallbackBox {
	public var vecFn:Null<Vec2>->Null<Vec2>;
	public var intFn:Null<Int>->Null<Int>;

	public function new(@:escaping vecFn:Null<Vec2>->Null<Vec2>, @:escaping intFn:Null<Int>->Null<Int>) {
		this.vecFn = vecFn;
		this.intFn = intFn;
	}
}

function stepVec(v:Null<Vec2>):Null<Vec2>
	return v == null ? null : new Vec2(v.x + 1, v.y + 2);

function stepEnvelope(e:Null<Envelope>):Null<Envelope>
	return e == null ? null : new Envelope(e.tag + 1, e.pos == null ? null : new Vec2(e.pos.x + 1, e.pos.y));

function stepInt(v:Null<Int>):Null<Int>
	return v == null ? null : v + 1;

function stepFloat(v:Null<Float>):Null<Float>
	return v == null ? null : v + 0.5;

function stepBool(v:Null<Bool>):Null<Bool>
	return v == null ? null : !v;

function stepInt64(v:Null<Int64>):Null<Int64>
	return v == null ? null : v + (1:Int64);

function mixedCall(base:Vec2, offset:Null<Int>, target:Null<Vec2>):Null<Vec2> {
	if (offset == null || target == null)
		return null;
	return new Vec2(base.x + offset + target.x, base.y + target.y);
}

function applyGeneric<T>(fn:T->T, value:T):T
	return fn(value);

function mapGeneric<A, B>(fn:A->B, value:A):B
	return fn(value);

function higherOrder(fn:(Null<Vec2> -> Null<Int>) -> Null<Int>, inner:Null<Vec2>->Null<Int>):Null<Int>
	return fn(inner);

function extractX(v:Null<Vec2>):Null<Int>
	return v == null ? null : v.x;

function invokeInner(cb:Null<Vec2>->Null<Int>):Null<Int>
	return cb(new Vec2(7, 3));

function dynamicIdentity(x:Dynamic):Dynamic
	return x;

class NullableCallableCensus {
	static var vecFns:Array<Null<Vec2>->Null<Vec2>> = [];
	static var envFns:Array<Null<Envelope>->Null<Envelope>> = [];
	static var intFns:Array<Null<Int>->Null<Int>> = [];
	static var floatFns:Array<Null<Float>->Null<Float>> = [];
	static var boolFns:Array<Null<Bool>->Null<Bool>> = [];
	static var int64Fns:Array<Null<Int64>->Null<Int64>> = [];
	static var mixedFns:Array<(Vec2, Null<Int>, Null<Vec2>) -> Null<Vec2>> = [];
	static var extractFns:Array<Null<Vec2>->Null<Int>> = [];
	static var capturedGetter:Void->Null<Int> = () -> null;
	static var capturedVecGetter:Void->Null<Vec2> = () -> null;
	static var shifter:Shifter = new Shifter(1);

	public static function prepare():Void {
		shifter = new Shifter(1);
		vecFns = [stepVec, shifter.shiftVec];
		envFns = [stepEnvelope];
		intFns = [stepInt, shifter.bumpInt];
		floatFns = [stepFloat];
		boolFns = [stepBool];
		int64Fns = [stepInt64];
		mixedFns = [mixedCall];
		extractFns = [extractX];
		var lastInt:Null<Int> = 5;
		capturedGetter = () -> lastInt;
		var lastVec:Null<Vec2> = new Vec2(3, 4);
		capturedVecGetter = () -> lastVec;
	}

	public static function performStructs(n:Int):Int {
		var total = 0;
		for (i in 0...n) {
			var fn = vecFns[i & 1];
			var input:Null<Vec2> = (i & 1) == 0 ? new Vec2(1, 2) : null;
			var res = applyGeneric(fn, input);
			if (res != null)
				total += res.x;
			var efn = envFns[0];
			var ein:Null<Envelope> = (i & 1) == 0 ? new Envelope(1, new Vec2(2, 3)) : null;
			var eout = applyGeneric(efn, ein);
			if (eout != null && eout.pos != null)
				total += eout.pos.x;
			var got = capturedVecGetter();
			if (got != null)
				total += got.x;
		}
		return total;
	}

	public static function performScalars(n:Int):Int {
		var total = 0;
		for (i in 0...n) {
			var ifn = intFns[i & 1];
			var iv = applyGeneric(ifn, (i & 1) == 0 ? 1 : null);
			if (iv != null)
				total += iv;
			var fv = applyGeneric(floatFns[0], (i & 1) == 0 ? 1.0 : null);
			if (fv != null && fv > 1.2)
				total += 1;
			var bv = applyGeneric(boolFns[0], (i & 1) == 0 ? false : null);
			if (bv != null && bv)
				total += 1;
			var lv = applyGeneric(int64Fns[0], (i & 1) == 0 ? (1:Int64) : null);
			if (lv != null && lv == (2:Int64))
				total += 1;
			// ADR 0023's captured Null<Int> returned by a closure: now 0 allocations.
			var c = capturedGetter();
			if (c != null)
				total += c;
		}
		return total;
	}

	public static function performMixed(n:Int):Int {
		var total = 0;
		var mfn = mixedFns[0];
		var xfn = extractFns[0];
		for (i in 0...n) {
			var res = mfn(new Vec2(1, 0), (i & 1) == 0 ? 2 : null, (i & 1) == 0 ? new Vec2(3, 4) : null);
			var mapped = mapGeneric(xfn, res);
			if (mapped != null)
				total += mapped;
		}
		return total;
	}
}

function checkBoundaries():Int {
	// 1. Dynamic round-trip & identity for Null<Struct> closure
	var origVec:Null<Vec2>->Null<Vec2> = stepVec;
	var dynVec:Dynamic = origVec;
	var restoredVec:Null<Vec2>->Null<Vec2> = cast dynVec;
	if (restoredVec != origVec)
		return 1;
	if (restoredVec(null) != null)
		return 2;
	var r1 = restoredVec(new Vec2(10, 20));
	if (r1 == null || r1.x != 11 || r1.y != 22)
		return 3;
	var dynNullRes:Dynamic = dynVec(null);
	if (dynNullRes != null)
		return 4;
	var dynValRes:Dynamic = dynVec(new Vec2(5, 6));
	var typedRes:Null<Vec2> = cast dynValRes;
	if (typedRes == null || typedRes.x != 6 || typedRes.y != 8)
		return 5;

	// 2. Dynamic wrong-type argument must throw checked cast error
	var threw = false;
	try {
		dynVec("not-a-vec");
	} catch (_:std.Exception) {
		threw = true;
	}
	if (!threw)
		return 6;

	// 3. Restored genuine Dynamic closure to Null<Struct> -> Null<Struct>
	var genuine:Dynamic = dynamicIdentity;
	var typedFromDyn:Null<Vec2>->Null<Vec2> = cast genuine;
	var backDyn:Dynamic = typedFromDyn;
	if (backDyn != genuine)
		return 7;
	if (typedFromDyn(null) != null)
		return 8;
	var r2 = typedFromDyn(new Vec2(9, 4));
	if (r2 == null || r2.x != 9 || r2.y != 4)
		return 9;

	// 4. Dynamic round-trip & identity for Null<Int> closure
	var origInt:Null<Int>->Null<Int> = stepInt;
	var dynInt:Dynamic = origInt;
	var restoredInt:Null<Int>->Null<Int> = cast dynInt;
	if (restoredInt != origInt)
		return 10;
	if (restoredInt(null) != null || restoredInt(41) != 42)
		return 11;
	if (dynInt(null) != null || dynInt(41) != 42)
		return 12;
	var threwInt = false;
	try {
		dynInt("not-an-int");
	} catch (_:std.Exception) {
		threwInt = true;
	}
	if (!threwInt)
		return 13;

	// 5. Restored genuine Dynamic closure to Null<Int> -> Null<Int>
	var intFromDyn:Null<Int>->Null<Int> = cast genuine;
	if (intFromDyn(null) != null || intFromDyn(19) != 19)
		return 14;

	// 6. Reflection field read/write of nullable closure fields
	var box = new CallbackBox(stepVec, stepInt);
	var reflectedVec:Dynamic = DynamicAccess.field(box, "vecFn");
	var reflectedInt:Dynamic = DynamicAccess.field(box, "intFn");
	if (reflectedVec(null) != null || reflectedInt(null) != null || reflectedInt(7) != 8)
		return 15;
	var shifter = new Shifter(10);
	var dynShiftedVec:Dynamic = shifter.shiftVec;
	var dynShiftedInt:Dynamic = shifter.bumpInt;
	DynamicAccess.setField(box, "vecFn", dynShiftedVec);
	DynamicAccess.setField(box, "intFn", dynShiftedInt);
	var rv = box.vecFn(new Vec2(2, 15));
	if (rv == null || rv.x != 12 || rv.y != 5)
		return 16;
	if (box.intFn(null) != null || box.intFn(32) != 42)
		return 17;

	// 7. Higher-order closure carrying nullable closure
	var ho = higherOrder(invokeInner, extractX);
	if (ho == null || ho != 7)
		return 18;

	return 0;
}

function main():Int {
	var err = checkBoundaries();
	if (err != 0)
		return err;
	NullableCallableCensus.prepare();
	if (NullableCallableCensus.performStructs(8) != 44)
		return 20;
	if (NullableCallableCensus.performScalars(8) != 60)
		return 21;
	if (NullableCallableCensus.performMixed(8) != 24)
		return 22;
	#if hl
	var before = Collector.allocations();
	var s1 = NullableCallableCensus.performStructs(1024);
	var a1 = Collector.allocations() - before;
	if (s1 != 5632 || a1 != 0)
		return 30;
	before = Collector.allocations();
	var s2 = NullableCallableCensus.performScalars(1024);
	var a2 = Collector.allocations() - before;
	if (s2 != 7680 || a2 != 0)
		return 31;
	before = Collector.allocations();
	var s3 = NullableCallableCensus.performMixed(1024);
	var a3 = Collector.allocations() - before;
	if (s3 != 3072 || a3 != 0)
		return 32;
	#end
	return 42;
}
