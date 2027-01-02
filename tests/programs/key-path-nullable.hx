#if hl
import std.memory.Collector;
#end

struct Point {
	public var x:Int;
	public var y:Int;

	public function new(x:Int, y:Int = 0) {
		this.x = x;
		this.y = y;
	}
}

struct Rect {
	public var origin:Null<Point>;

	public function new(origin:Null<Point>)
		this.origin = origin;
}

class Root {
	public var point:Null<Point>;
	public var other:Null<Point>;
	public var count:Null<Int>;
	public var ratio:Null<Float>;
	public var flag:Null<Bool>;
	public var stamp:Null<Int64>;

	public function new() {
		point = new Point(1, 2);
		other = null;
		count = 1;
		ratio = 0.5;
		flag = true;
		stamp = 1;
	}
}

class Holder {
	public var root:Root;

	public function new()
		root = new Root();
}

function composePoint(p:WritableKeyPath<Holder, Root>,
		q:WritableKeyPath<Root, Null<Point>>):WritableKeyPath<Holder, Null<Point>>
	return p.then(q);

function composeInt(p:WritableKeyPath<Holder, Root>,
		q:WritableKeyPath<Root, Null<Int>>):WritableKeyPath<Holder, Null<Int>>
	return p.then(q);

function genericRead<R, V>(path:KeyPath<R, V>, root:R):V
	return path.get(root);

function genericWrite<R, V>(path:WritableKeyPath<R, V>, root:R, value:V):Void
	path.set(root, value);

class NullableKeyPath {
	static var root:Root = new Root();
	static var holder:Holder = new Holder();
	static var path:WritableKeyPath<Root, Null<Point>> = \Root.point;
	static var pointPaths:Array<WritableKeyPath<Root, Null<Point>>> = [];
	static var rectPaths:Array<WritableKeyPath<Rect, Null<Point>>> = [];
	static var composedPoint:WritableKeyPath<Holder, Null<Point>> = \Holder.root.point;
	static var intPath:WritableKeyPath<Root, Null<Int>> = \Root.count;
	static var floatPath:WritableKeyPath<Root, Null<Float>> = \Root.ratio;
	static var boolPath:WritableKeyPath<Root, Null<Bool>> = \Root.flag;
	static var int64Path:WritableKeyPath<Root, Null<Int64>> = \Root.stamp;
	static var composedInt:WritableKeyPath<Holder, Null<Int>> = \Holder.root.count;

	public static function prepare():Void {
		root = new Root();
		holder = new Holder();
		pointPaths = [\Root.point, \Root.other];
		path = pointPaths[0];
		rectPaths = [\Rect.origin];
		composedPoint = composePoint(\Holder.root, pointPaths[0]);
		var intPaths:Array<WritableKeyPath<Root, Null<Int>>> = [\Root.count];
		intPath = intPaths[0];
		var floatPaths:Array<WritableKeyPath<Root, Null<Float>>> = [\Root.ratio];
		floatPath = floatPaths[0];
		var boolPaths:Array<WritableKeyPath<Root, Null<Bool>>> = [\Root.flag];
		boolPath = boolPaths[0];
		var int64Paths:Array<WritableKeyPath<Root, Null<Int64>>> = [\Root.stamp];
		int64Path = int64Paths[0];
		composedInt = composeInt(\Holder.root, intPath);
	}

	public static function perform(n:Int):Int {
		var total = 0;
		for (i in 0...n) {
			var next:Null<Point> = (i & 1) == 0 ? new Point(1, i) : null;
			path.set(root, next);
			var value = path.get(root);
			if (value != null)
				total += value.x;
		}
		return total;
	}

	public static function performStructRoot(n:Int):Int {
		var rect = new Rect(null), total = 0;
		var p = rectPaths[0];
		for (i in 0...n) {
			var next:Null<Point> = (i & 1) == 0 ? new Point(1, i) : null;
			p.set(rect, next);
			var value = p.get(rect);
			if (value != null)
				total += value.x;
		}
		return total;
	}

	public static function performComposed(n:Int):Int {
		var total = 0;
		for (i in 0...n) {
			var next:Null<Point> = (i & 1) == 0 ? new Point(1, i) : null;
			genericWrite(composedPoint, holder, next);
			var value = genericRead(composedPoint, holder);
			if (value != null)
				total += value.x;
		}
		return total;
	}

	public static function performScalars(n:Int):Int {
		var total = 0;
		for (i in 0...n) {
			var nextInt:Null<Int> = (i & 1) == 0 ? 1 : null;
			var nextFloat:Null<Float> = (i & 1) == 0 ? 1.0 : null;
			var nextBool:Null<Bool> = (i & 1) == 0 ? true : null;
			var nextInt64:Null<Int64> = (i & 1) == 0 ? (1:Int64) : null;
			genericWrite(intPath, root, nextInt);
			floatPath.set(root, nextFloat);
			boolPath.set(root, nextBool);
			int64Path.set(root, nextInt64);
			var iv = genericRead(intPath, root);
			var fv = floatPath.get(root);
			var bv = boolPath.get(root);
			var lv = int64Path.get(root);
			composedInt.set(holder, nextInt);
			var cv = composedInt.get(holder);
			if (iv != null)
				total += iv;
			if (fv != null && fv > 0.5)
				total += 1;
			if (bv != null && bv)
				total += 1;
			if (lv != null && lv == (1:Int64))
				total += 1;
			if (cv != null)
				total += cv;
		}
		return total;
	}
}

function main():Int {
	NullableKeyPath.prepare();
	if (NullableKeyPath.perform(8) != 4)
		return 1;
	if (NullableKeyPath.performStructRoot(8) != 4)
		return 2;
	if (NullableKeyPath.performComposed(8) != 4)
		return 3;
	if (NullableKeyPath.performScalars(8) != 20)
		return 4;
	#if hl
	var before = Collector.allocations();
	var r1 = NullableKeyPath.perform(1024);
	var a1 = Collector.allocations() - before;
	if (r1 != 512 || a1 != 0)
		return 10;
	before = Collector.allocations();
	var r2 = NullableKeyPath.performStructRoot(1024);
	var a2 = Collector.allocations() - before;
	if (r2 != 512 || a2 != 0)
		return 11;
	before = Collector.allocations();
	var r3 = NullableKeyPath.performComposed(1024);
	var a3 = Collector.allocations() - before;
	if (r3 != 512 || a3 != 0)
		return 12;
	before = Collector.allocations();
	var r4 = NullableKeyPath.performScalars(1024);
	var a4 = Collector.allocations() - before;
	if (r4 != 2560 || a4 != 0)
		return 13;
	#end
	return 42;
}
