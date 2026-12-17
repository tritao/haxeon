// Closed-world monomorphic interface devirtualization:
// - Single-implementor interface calls through fields and parameters work identically when devirtualized.
// - Shared inherited method across base+subclass devirtualizes while overridden sibling method stays polymorphic.
// - Null receiver on a monomorphic interface still throws a null-access error.
// - Polymorphic interfaces with distinct implementations still dispatch to each concrete type.

interface ISolo {
	function add(x:Int):Int;
}

class SoloImpl implements ISolo {
	var acc:Int;

	public function new(start:Int) {
		this.acc = start;
	}

	public function add(x:Int):Int {
		acc += x;
		return acc;
	}
}

interface IHierarchy {
	function shared(x:Int):Int;
	function label():String;
}

class BaseImpl implements IHierarchy {
	var factor:Int;

	public function new(factor:Int) {
		this.factor = factor;
	}

	public function shared(x:Int):Int
		return x * factor;

	public function label():String
		return "base";
}

class SubImpl extends BaseImpl {
	public function new(factor:Int) {
		super(factor);
	}

	override public function label():String
		return "sub";
}

interface IPoly {
	function apply(x:Int):Int;
}

class PolyA implements IPoly {
	public function new() {}

	public function apply(x:Int):Int
		return x + 10;
}

class PolyB implements IPoly {
	public function new() {}

	public function apply(x:Int):Int
		return x * 3;
}

class Holder {
	public var solo:ISolo;

	public function new(solo:ISolo) {
		this.solo = solo;
	}

	public function bump(n:Int):Int
		return solo.add(n);
}

function callSolo(s:ISolo, n:Int):Int
	return s.add(n);

function callHierarchy(h:IHierarchy, x:Int):String
	return h.label() + ":" + h.shared(x);

function callPoly(p:IPoly, x:Int):Int
	return p.apply(x);

@:nullSafety(Off)
function callNullableSolo(s:ISolo):Int
	return s.add(1);

function main():Int {
	var impl = new SoloImpl(5);
	var holder = new Holder(impl);
	if (holder.bump(3) != 8)
		throw "holder.bump failed";
	if (callSolo(impl, 4) != 12)
		throw "callSolo failed";

	var base:IHierarchy = new BaseImpl(2);
	var sub:IHierarchy = new SubImpl(5);
	if (callHierarchy(base, 7) != "base:14")
		throw "base hierarchy failed";
	if (callHierarchy(sub, 7) != "sub:35")
		throw "sub hierarchy failed";

	var a:IPoly = new PolyA();
	var b:IPoly = new PolyB();
	if (callPoly(a, 4) != 14)
		throw "poly A failed";
	if (callPoly(b, 4) != 12)
		throw "poly B failed";

	var threw = false;
	try {
		@:nullSafety(Off) {
			callNullableSolo(null);
		}
	} catch (_:Dynamic) {
		threw = true;
	}
	if (!threw)
		throw "null monomorphic interface call did not throw";
	return 42;
}
