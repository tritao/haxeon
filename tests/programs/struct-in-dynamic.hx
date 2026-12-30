// A struct held by a Dynamic keeps its value wherever the Dynamic is: in an object literal, a field set by name, an array or
// a map. On HashLink a field store once wrote the struct's box where the struct belonged, so its fields read as addresses.
// Boxing and unboxing copy, so neither side sees the other's later writes.
import compiler.core.DynamicJson;
import runtime.DynamicAccess;

struct Point {
	public final x:Float;
	public final y:Float;
}

struct Quat {
	public final x:Float;
	public final y:Float;
	public final z:Float;
	public final w:Float;
}

struct Frame {
	public final origin:Point;
	public final rotation:Quat;
}

struct Counter {
	public var count:Int;
	public var scale:Float;
}

interface Measured {
	function measure():Float;
}

interface Named {
	function name():String;
}

interface Titled extends Named {
	function title():String;
}

struct Span implements Measured {
	public var from:Float;
	public var to:Float;
	public function measure():Float return to - from;
}

struct Badge implements Titled {
	public var text:String;
	public var span:Span;
	public function name():String return text;
	public function title():String return "Badge " + text;
}

struct Labelled {
	public var label:String;
	public var at:Null<Point>;
	public var extra:Dynamic;
}

class Holder {
	public static var shared:Counter = new Counter(1, 2.5);
	public var any:Dynamic = null;
	public var point:Point = new Point(0.0, 0.0);
	public var maybe:Null<Point> = null;
	public var counter:Counter = new Counter(1, 2.5);
	public var frame:Frame = makeFrame();
	public var points:Array<Point> = [];
	public function new() {}
}

function makeFrame():Frame
	return new Frame(new Point(1.5, -2.5), new Quat(0.1, 0.2, 0.3, 1e300));

function isPoint(value:Dynamic, x:Float, y:Float):Bool
	return value != null && value.x == x && value.y == y && DynamicAccess.field(value, "x") == x
		&& DynamicAccess.field(value, "y") == y;

function isFrame(value:Dynamic):Bool
	return isPoint(value.origin, 1.5, -2.5) && value.rotation.x == 0.1 && value.rotation.y == 0.2
		&& value.rotation.z == 0.3 && value.rotation.w == 1e300;

function isTypedFrame(value:Frame):Bool
	return value.origin.x == 1.5 && value.origin.y == -2.5 && value.rotation.x == 0.1 && value.rotation.y == 0.2
		&& value.rotation.z == 0.3 && value.rotation.w == 1e300;

function pointOf(value:Dynamic):Dynamic
	return value.p;

function box<T>(value:T):Dynamic {
	var boxed:Dynamic = {value: value};
	return boxed;
}

function literals():Int {
	var d:Dynamic = {p: new Point(1.5, 2.5)};
	if (!isPoint(d.p, 1.5, 2.5) || !isPoint(DynamicAccess.field(d, "p"), 1.5, 2.5)
		|| !isPoint(pointOf(d), 1.5, 2.5)) return 1;
	if (!isPoint(pointOf({p: new Point(3.5, 4.5)}), 3.5, 4.5)) return 2;
	if (DynamicAccess.fields(d.p).join(",") != "x,y" || !(d.p is Point)) return 3;
	if (DynamicJson.stringify(d) != '{"p":{"x":1.5,"y":2.5}}') return 4;
	var implicit:Point = d.p, unchecked:Point = cast d.p, checked = cast(d.p, Point), maybe:Null<Point> = d.p;
	if (implicit.x != 1.5 || implicit.y != 2.5 || unchecked.y != 2.5 || checked.x != 1.5) return 5;
	if (maybe == null || maybe.y != 2.5) return 6;
	var refused = false;
	try {
		var wrong = cast(d.p, Quat);
		refused = wrong.x != wrong.x;
	} catch (_:Exception) {
		refused = true;
	}
	if (!refused) return 7;
	var deep:Dynamic = {a: {b: [{p: new Point(5.5, 6.5)}]}};
	return isPoint(deep.a.b[0].p, 5.5, 6.5) ? 0 : 8;
}

function records():Int {
	var record = {p: new Point(1.5, 2.5)}, d:Dynamic = record;
	if (!isPoint(d.p, 1.5, 2.5)) return 1;
	d.p = new Point(3.5, 4.5);
	if (record.p.x != 3.5 || !isPoint(d.p, 3.5, 4.5)) return 2;
	DynamicAccess.setField(record, "p", new Point(5.5, 6.5));
	if (record.p.y != 6.5) return 3;
	var object:Dynamic = {p: new Point(1.5, 2.5)}, view:{p:Point} = object;
	if (view.p.x != 1.5 || view.p.y != 2.5) return 4;
	view.p = new Point(7.5, 8.5);
	return view.p.y == 8.5 && isPoint(object.p, 7.5, 8.5) ? 0 : 5;
}

function stores():Int {
	var d:Dynamic = {};
	d.p = new Point(1.5, 2.5);
	DynamicAccess.setField(d, "q", new Point(3.5, 4.5));
	if (!isPoint(d.p, 1.5, 2.5) || !isPoint(d.q, 3.5, 4.5)) return 1;
	// A field changes what it holds: a number, a struct, a string, another struct, null.
	d.v = 1;
	d.v = new Point(1.5, 2.5);
	if (!isPoint(d.v, 1.5, 2.5)) return 2;
	d.v = "text";
	if (d.v != "text") return 3;
	d.v = new Counter(4, 5.5);
	if (d.v.count != 4 || d.v.scale != 5.5) return 4;
	d.v.count = 7;
	if (d.v.count != 7) return 5;
	d.v = null;
	if (d.v != null) return 6;
	var copy:Dynamic = DynamicAccess.copy(d);
	d.p = new Point(9.5, 9.5);
	if (!isPoint(copy.p, 1.5, 2.5)) return 7;
	// The structs stay readable as the field table grows.
	var many:Dynamic = {}, sum = 0.0;
	for (index in 0...500) DynamicAccess.setField(many, "p" + index, new Point(index, index * 2));
	for (index in 0...500) {
		var point:Point = cast DynamicAccess.field(many, "p" + index);
		sum += point.y - point.x;
	}
	return sum == 124750.0 ? 0 : 8;
}

function classFields():Int {
	var holder = new Holder(), d:Dynamic = holder;
	DynamicAccess.setField(holder, "any", new Point(1.5, 2.5));
	if (!isPoint(holder.any, 1.5, 2.5)) return 1;
	d.any = new Counter(3, 4.5);
	if (holder.any.count != 3 || holder.any.scale != 4.5) return 2;
	d.point = new Point(5.5, 6.5);
	d.maybe = new Point(7.5, 8.5);
	if (holder.point.y != 6.5 || !isPoint(d.point, 5.5, 6.5) || !isPoint(d.maybe, 7.5, 8.5)) return 3;
	var labelled:Dynamic = new Labelled("a", null, null);
	labelled.at = new Point(1.5, 2.5);
	labelled.extra = new Point(3.5, 4.5);
	var outer:Dynamic = {labelled: labelled}, typed:Labelled = outer.labelled, at = typed.at;
	return at != null && at.y == 2.5 && typed.label == "a" && isPoint(typed.extra, 3.5, 4.5)
		&& isPoint(outer.labelled.extra, 3.5, 4.5) ? 0 : 4;
}

function nested():Int {
	var frame = makeFrame(), d:Dynamic = {frame: frame, origin: frame.origin, rotation: frame.rotation};
	if (!isFrame(d.frame) || !isPoint(d.origin, 1.5, -2.5) || d.rotation.w != 1e300) return 1;
	var typed:Frame = d.frame;
	if (!isTypedFrame(typed) || !isTypedFrame(cast(d.frame, Frame)) || !isTypedFrame(frame)) return 2;
	var set:Dynamic = {};
	set.frame = frame;
	return isFrame(set.frame) ? 0 : 3;
}

function nullables():Int {
	var present:Null<Point> = new Point(1.5, 2.5), absent:Null<Point> = null;
	var d:Dynamic = {present: present, absent: absent};
	var read:Null<Point> = d.present, missing:Null<Point> = d.absent;
	if (!isPoint(d.present, 1.5, 2.5) || d.absent != null || read == null || read.x != 1.5 || missing != null) return 1;
	d.absent = present;
	d.present = absent;
	return isPoint(d.absent, 1.5, 2.5) && d.present == null ? 0 : 2;
}

function collections():Int {
	var items:Array<Dynamic> = [new Point(1.5, 2.5)];
	items.push(new Counter(3, 4.5));
	items.push({p: new Point(5.5, 6.5)});
	items[0] = new Point(7.5, 8.5);
	var first:Point = items[0];
	if (first.y != 8.5 || items[1].count != 3 || !isPoint(items[2].p, 5.5, 6.5)) return 1;
	var map:Map<String, Dynamic> = ["point" => new Point(1.5, 2.5)];
	map["object"] = {frame: makeFrame()};
	var point:Dynamic = map["point"], object:Dynamic = map["object"];
	if (!isPoint(point, 1.5, 2.5) || !isFrame(object.frame)) return 2;
	var points = [new Point(1.5, 2.5), new Point(3.5, 4.5)], d:Dynamic = {points: points, second: points[1]};
	points[1] = new Point(0.0, 0.0);
	return isPoint(d.points[0], 1.5, 2.5) && isPoint(d.second, 3.5, 4.5) ? 0 : 3;
}

function boxingCopies():Int {
	var local = new Counter(1, 2.5), holder = new Holder();
	Holder.shared = new Counter(1, 2.5);
	var d:Dynamic = {
		local: local,
		field: holder.counter,
		point: holder.point,
		inner: holder.frame.origin,
		shared: Holder.shared
	};
	var record = {local: local}, generic = box(local);
	local.count = 9;
	holder.counter.count = 9;
	holder.point = new Point(9.0, 9.0);
	holder.frame = new Frame(new Point(9.0, 9.0), new Quat(0.0, 0.0, 0.0, 0.0));
	Holder.shared.count = 9;
	if (local.count != 9 || d.local.count != 1 || d.field.count != 1 || d.shared.count != 1) return 1;
	if (!isPoint(d.point, 0.0, 0.0) || !isPoint(d.inner, 1.5, -2.5)) return 2;
	return record.local.count == 1 && generic.value.count == 1 ? 0 : 3;
}

function unboxingCopies():Int {
	var d:Dynamic = {counter: new Counter(1, 2.5)}, items:Array<Dynamic> = [new Counter(1, 2.5)];
	var fromField:Counter = d.counter, fromItem:Counter = items[0];
	fromField.count = 9;
	fromItem.count = 9;
	if (fromField.count != 9 || fromItem.count != 9 || d.counter.count != 1 || items[0].count != 1) return 1;
	d.counter.scale = 7.5;
	return fromField.scale == 2.5 && d.counter.scale == 7.5 ? 0 : 2;
}

/** `DynamicAccess.copy` of a boxed struct is a new box of a copy: its numbers and nested structs its own, its references shared. */
function reflectCopies():Int {
	var d:Dynamic = {point: new Point(1.5, 2.5), counter: new Counter(1, 2.5), frame: makeFrame()};
	if (!isPoint(DynamicAccess.copy(d.point), 1.5, 2.5) || !isFrame(DynamicAccess.copy(d.frame))) return 1;
	var counter:Dynamic = DynamicAccess.copy(d.counter);
	if (counter == null || !(counter is Counter) || counter.scale != 2.5) return 2;
	counter.count = 9;
	if (counter.count != 9 || d.counter.count != 1) return 3;
	d.counter.scale = 7.5;
	if (counter.scale != 2.5) return 4;
	var shared:Dynamic = {n: 1}, labelled:Dynamic = new Labelled("a", new Point(3.5, 4.5), shared);
	var copy:Dynamic = DynamicAccess.copy(labelled);
	copy.label = "b";
	if (labelled.label != "a" || copy.label != "b" || !isPoint(copy.at, 3.5, 4.5)) return 5;
	copy.extra.n = 2;
	if (shared.n != 2 || labelled.extra.n != 2) return 6;
	var badge:Dynamic = DynamicAccess.copy((new Badge("x", new Span(1.0, 4.0)):Dynamic));
	if (badge.text != "x" || badge.span.from != 1.0 || badge.span.to != 4.0) return 7;
	var typed:Badge = badge;
	return typed.title() == "Badge x" && typed.span.measure() == 3.0 ? 0 : 8;
}

/** A boxed struct is each interface it implements, inherited ones too, and no other. */
function interfaces():Int {
	var d:Dynamic = {span: new Span(1.0, 4.0), badge: new Badge("x", new Span(0.0, 1.0)), point: new Point(1.5, 2.5)};
	if (!(d.span is Measured) || !(d.span is Measured)) return 1;
	if (d.span is Named || (d.span is Titled)) return 2;
	if (!(d.badge is Titled) || !(d.badge is Named) || !(d.badge is Named)) return 3;
	if (d.badge is Measured || d.point is Measured || (d.point is Named)) return 4;
	if (!(d.badge.span is Measured) || !(DynamicAccess.copy(d.span) is Measured)) return 5;
	var measured:Measured = cast d.span, named:Named = cast d.badge;
	if (measured.measure() != 3.0 || named.name() != "x") return 6;
	var values:Array<Dynamic> = [d.span, d.point, d.badge, 1, "text", null, {span: 1}], found = 0;
	for (value in values) if (value is Measured) found++;
	if (found != 1) return 7;
	var refused = false;
	try {
		var wrong = cast(d.point, Measured);
		refused = wrong == null;
	} catch (_:Exception) {
		refused = true;
	}
	return refused ? 0 : 8;
}

/** Whether `store` throws an exception a `catch` receives. */
function refuses(store:() -> Void):Bool {
	try {
		store();
	} catch (_:Any) {
		return true;
	}
	return false;
}

/** A field of a struct type refuses another struct, a boxed value and null with an exception, and keeps what it held. */
function wrongStores():Int {
	var holder = new Holder(), d:Dynamic = holder, quat:Dynamic = new Quat(1.0, 2.0, 3.0, 4.0);
	holder.point = new Point(1.5, 2.5);
	if (!refuses(() -> d.point = quat) || !refuses(() -> d.point = new Counter(1, 2.5))) return 1;
	if (!refuses(() -> DynamicAccess.setField(holder, "point", quat))) return 2;
	if (!refuses(() -> d.point = "text") || !refuses(() -> d.point = 3) || !refuses(() -> {
		d.point = null;
	})) return 3;
	if (!refuses(() -> d.maybe = quat) || holder.maybe != null) return 4;
	if (!refuses(() -> d.frame = new Point(1.5, 2.5)) || !isTypedFrame(holder.frame)) return 5;
	if (holder.point.x != 1.5 || holder.point.y != 2.5) return 6;
	var labelled:Dynamic = new Labelled("a", new Point(3.5, 4.5), null),
		badge:Dynamic = new Badge("x", new Span(1.0, 4.0));
	if (!refuses(() -> labelled.at = quat) || !isPoint(labelled.at, 3.5, 4.5)) return 7;
	if (!refuses(() -> badge.span = quat) || badge.span.to != 4.0) return 8;
	var record = {p: new Point(1.5, 2.5)}, view:Dynamic = record;
	if (!refuses(() -> view.p = quat) || record.p.y != 2.5) return 9;
	d.point = new Point(5.5, 6.5);
	return holder.point.y == 6.5 ? 0 : 10;
}

/** A boxed struct is no array and no function: storing or converting it to one throws too, where Wasm GC once trapped. */
function wrongReferences():Int {
	var holder = new Holder(), d:Dynamic = holder, quat:Dynamic = new Quat(1.0, 2.0, 3.0, 4.0), used = 0;
	holder.points = [new Point(1.5, 2.5)];
	if (!refuses(() -> d.points = quat) || holder.points.length != 1 || holder.points[0].y != 2.5) return 1;
	if (!refuses(() -> {
		var numbers:Array<Int> = quat;
		used += numbers.length;
	})) return 2;
	if (!refuses(() -> {
		var points:Array<Point> = quat;
		used += points.length;
	})) return 3;
	if (!refuses(() -> {
		var call:Int->Int = quat;
		used += call(1);
	})) return 4;
	return used;
}

function main():Int {
	var groups = [
		literals,
		records,
		stores,
		classFields,
		nested,
		nullables,
		collections,
		boxingCopies,
		unboxingCopies,
		reflectCopies,
		interfaces,
		wrongStores,
		wrongReferences
	];
	for (index in 0...groups.length) {
		var failed = groups[index]();
		if (failed != 0) return 100 + index * 10 + failed;
	}
	return 42;
}
