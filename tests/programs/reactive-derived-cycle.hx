import runtime.ValueText;
import std.reactive.Derived;
import std.reactive.Signal;

function main():Int {
	var self:Null<Derived<Int>> = null;
	var directCalls = 0;
	var directCycle = true;
	var s = new Derived<Int>(() -> {
		directCalls++;
		if (directCalls > 32) throw "unbounded direct recursion";
		var cur = self;
		return directCycle && cur != null ? cur.value : 7;
	});
	self = s;
	var error:Dynamic = null;
	try {
		var value = s.value;
	} catch (caught:Dynamic) error = caught;
	if (ValueText.of(error) != "Cyclic Derived computation" || directCalls != 1 || s.dependencyCount() != 0) return 1;
	directCycle = false;
	if (s.value != 7 || s.value != 7) return 2;
	s.dispose();

	var right:Null<Derived<Int>> = null;
	var input = new Signal<Int>(3);
	var indirectCalls = 0;
	var indirectCycle = true;
	var l = new Derived<Int>(() -> {
		indirectCalls++;
		if (indirectCalls > 32) throw "unbounded indirect recursion";
		var cur = right;
		return indirectCycle && cur != null ? cur.value : input.value;
	});
	var r = new Derived<Int>(() -> l.value + 1);
	right = r;
	error = null;
	try {
		var value = l.value;
	} catch (caught:Dynamic) error = caught;
	if (ValueText.of(error) != "Cyclic Derived computation" || indirectCalls != 1
		|| r.dependencyCount() != 0) return 3;
	indirectCycle = false;
	if (l.value != 3 || r.value != 4) return 4;
	input.value = 8;
	if (r.value != 9) return 5;
	l.dispose();
	r.dispose();

	var trigger = new Signal<Int>(0);
	var a:Null<Derived<Int>> = null;
	var b = new Derived<Int>(() -> {
		var flag = trigger.value;
		var cur = a;
		return flag == 0 || cur == null ? 1 : cur.value;
	});
	var derivedA = new Derived<Int>(() -> b.value + 1);
	a = derivedA;
	if (derivedA.value != 2) return 6;
	trigger.value = 1;
	error = null;
	try {
		var value = b.value;
	} catch (caught:Dynamic) error = caught;
	if (ValueText.of(error) != "Cyclic Derived computation" || b.dependencyCount() != 1) return 7;
	trigger.value = 0;
	if (b.value != 1 || derivedA.value != 2) return 8;
	derivedA.dispose();
	b.dispose();
	return 42;
}
