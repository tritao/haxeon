import std.memory.Collector;
import std.process.Environment;
import std.time.Clock;

// One workload per process, so peak RSS is the workload's own: `struct-arrays WORKLOAD LAYOUT ROUNDS`. The layouts run the
// same arithmetic and must print the same checksum; run.py checks it.

struct Vec3 {
	public var x:Float;
	public var y:Float;
	public var z:Float;
}

struct BBox {
	public var min:Vec3;
	public var max:Vec3;
}

struct Rect {
	public var x:Float32;
	public var y:Float32;
	public var width:Float32;
	public var height:Float32;

	public function new(x:Float32, y:Float32, width:Float32, height:Float32) {
		this.x = x;
		this.y = y;
		this.width = width;
		this.height = height;
	}
}

class Style {
	public final padding:Float;
	public final gap:Float;

	public function new(padding:Float, gap:Float) {
		this.padding = padding;
		this.gap = gap;
	}
}

struct UiNode {
	public var frame:Rect;
	public var grow:Float;
	public var parent:Int;
	public var visible:Bool;
	public var label:String;
	public var style:Style;

	public function new(frame:Rect, grow:Float, parent:Int, visible:Bool, label:String, style:Style) {
		this.frame = frame;
		this.grow = grow;
		this.parent = parent;
		this.visible = visible;
		this.label = label;
		this.style = style;
	}
}

/** The boxed twins: what the same data costs with a pointer per element. */
class Vec3Object {
	public var x:Float;
	public var y:Float;
	public var z:Float;

	public function new(x:Float, y:Float, z:Float) {
		this.x = x;
		this.y = y;
		this.z = z;
	}
}

class BBoxObject {
	public var min:Vec3Object;
	public var max:Vec3Object;

	public function new(min:Vec3Object, max:Vec3Object) {
		this.min = min;
		this.max = max;
	}
}

class RectObject {
	public var x:Float32;
	public var y:Float32;
	public var width:Float32;
	public var height:Float32;

	public function new(x:Float32, y:Float32, width:Float32, height:Float32) {
		this.x = x;
		this.y = y;
		this.width = width;
		this.height = height;
	}
}

class UiNodeObject {
	public var frame:RectObject;
	public var grow:Float;
	public var parent:Int;
	public var visible:Bool;
	public var label:String;
	public var style:Style;

	public function new(frame:RectObject, grow:Float, parent:Int, visible:Bool, label:String, style:Style) {
		this.frame = frame;
		this.grow = grow;
		this.parent = parent;
		this.visible = visible;
		this.label = label;
		this.style = style;
	}
}

inline function single(value:Float):Float32
	return cast value;

final POINTS = 1000000;
final BOXES = 200000;
final NODES = 100000;

/** A repeatable value in 0...1. */
class Random {
	var state:Int;

	public function new(seed:Int)
		state = seed;

	public inline function next():Float {
		state = (state * 1103515245 + 12345) & 0x7fffffff;
		return state / 2147483648.0;
	}
}

/** Times `rounds` calls of `body`, made after setup, and prints one line for run.py. */
function measure(rounds:Int, setupBytes:Int64, body:() -> Float):Void {
	var checksum = 0.0;
	final collections = Collector.collections(),
		allocations = Collector.allocations(),
		bytes = Collector.allocatedBytes(),
		start = Clock.unixTime();
	for (_ in 0...rounds)
		checksum += body();
	final elapsed = (Clock.unixTime() - start) * 1000.0 / rounds;
	println('ms=$elapsed setupBytes=$setupBytes allocations=${Collector.allocations() - allocations} '
		+ 'bytes=${Collector.allocatedBytes() - bytes} collections=${Collector.collections() - collections} checksum=$checksum');
}

// 1M points: rotate and translate each in place, then reduce their dot products with a direction.

@:noInline function transformStructs(points:Array<Vec3>, c:Float, s:Float):Void
	for (i in 0...points.length) {
		final p = points[i];
		points[i] = new Vec3(c * p.x - s * p.y + 0.5, s * p.x + c * p.y - 0.25, p.z * 0.999 + 0.125);
	}

@:noInline function dotStructs(points:Array<Vec3>, x:Float, y:Float, z:Float):Float {
	var sum = 0.0;
	for (i in 0...points.length) {
		final p = points[i];
		sum += p.x * x + p.y * y + p.z * z;
	}
	return sum;
}

function vec3Structs(rounds:Int):Void {
	final random = new Random(7), before = Collector.allocatedBytes(), points:Array<Vec3> = [];
	for (_ in 0...POINTS)
		points.push(new Vec3(random.next(), random.next(), random.next()));
	measure(rounds, Collector.allocatedBytes() - before, () -> {
		transformStructs(points, 0.8, 0.6);
		dotStructs(points, 0.3, 0.5, 0.7);
	});
}

@:noInline function transformObjects(points:Array<Vec3Object>, c:Float, s:Float):Void
	for (i in 0...points.length) {
		final p = points[i], x = p.x, y = p.y;
		p.x = c * x - s * y + 0.5;
		p.y = s * x + c * y - 0.25;
		p.z = p.z * 0.999 + 0.125;
	}

@:noInline function dotObjects(points:Array<Vec3Object>, x:Float, y:Float, z:Float):Float {
	var sum = 0.0;
	for (i in 0...points.length) {
		final p = points[i];
		sum += p.x * x + p.y * y + p.z * z;
	}
	return sum;
}

function vec3Objects(rounds:Int):Void {
	final random = new Random(7), before = Collector.allocatedBytes(), points:Array<Vec3Object> = [];
	for (_ in 0...POINTS)
		points.push(new Vec3Object(random.next(), random.next(), random.next()));
	measure(rounds, Collector.allocatedBytes() - before, () -> {
		transformObjects(points, 0.8, 0.6);
		dotObjects(points, 0.3, 0.5, 0.7);
	});
}

@:noInline function transformFloats(points:Array<Float>, c:Float, s:Float):Void {
	var i = 0;
	while (i < points.length) {
		final x = points[i], y = points[i + 1];
		points[i] = c * x - s * y + 0.5;
		points[i + 1] = s * x + c * y - 0.25;
		points[i + 2] = points[i + 2] * 0.999 + 0.125;
		i += 3;
	}
}

@:noInline function dotFloats(points:Array<Float>, x:Float, y:Float, z:Float):Float {
	var sum = 0.0, i = 0;
	while (i < points.length) {
		sum += points[i] * x + points[i + 1] * y + points[i + 2] * z;
		i += 3;
	}
	return sum;
}

/** The hand-flattened array a program would write to avoid the struct: the time structs should reach. */
function vec3Floats(rounds:Int):Void {
	final random = new Random(7), before = Collector.allocatedBytes(), points:Array<Float> = [];
	for (_ in 0...POINTS * 3)
		points.push(random.next());
	measure(rounds, Collector.allocatedBytes() - before, () -> {
		transformFloats(points, 0.8, 0.6);
		dotFloats(points, 0.3, 0.5, 0.7);
	});
}

// 200k boxes in order of min.x: move them, then sweep along x and count the pairs that overlap.

@:noInline function sweepStructs(boxes:Array<BBox>, drift:Float):Float {
	for (i in 0...boxes.length) {
		boxes[i].min.y += drift;
		boxes[i].max.y += drift;
	}
	var hits = 0;
	for (i in 0...boxes.length) {
		final a = boxes[i];
		var j = i + 1;
		while (j < boxes.length && boxes[j].min.x <= a.max.x) {
			if (boxes[j].min.y <= a.max.y && boxes[j].max.y >= a.min.y && boxes[j].min.z <= a.max.z
				&& boxes[j].max.z >= a.min.z)
				hits++;
			j++;
		}
	}
	return hits;
}

function bboxStructs(rounds:Int):Void {
	final random = new Random(11), before = Collector.allocatedBytes(), boxes:Array<BBox> = [];
	for (i in 0...BOXES) {
		final x = i * 0.01, y = random.next() * 100.0, z = random.next() * 100.0;
		boxes.push(new BBox(new Vec3(x, y, z), new Vec3(x + random.next() * 0.4, y + 2.0, z + 2.0)));
	}
	measure(rounds, Collector.allocatedBytes() - before, () -> sweepStructs(boxes, 0.125));
}

@:noInline function sweepObjects(boxes:Array<BBoxObject>, drift:Float):Float {
	for (i in 0...boxes.length) {
		boxes[i].min.y += drift;
		boxes[i].max.y += drift;
	}
	var hits = 0;
	for (i in 0...boxes.length) {
		final a = boxes[i];
		var j = i + 1;
		while (j < boxes.length && boxes[j].min.x <= a.max.x) {
			if (boxes[j].min.y <= a.max.y && boxes[j].max.y >= a.min.y && boxes[j].min.z <= a.max.z
				&& boxes[j].max.z >= a.min.z)
				hits++;
			j++;
		}
	}
	return hits;
}

function bboxObjects(rounds:Int):Void {
	final random = new Random(11), before = Collector.allocatedBytes(), boxes:Array<BBoxObject> = [];
	for (i in 0...BOXES) {
		final x = i * 0.01, y = random.next() * 100.0, z = random.next() * 100.0;
		boxes.push(new BBoxObject(new Vec3Object(x, y, z), new Vec3Object(x + random.next() * 0.4, y + 2.0, z + 2.0)));
	}
	measure(rounds, Collector.allocatedBytes() - before, () -> sweepObjects(boxes, 0.125));
}

// 100k nodes, parents before children: place each visible node in its parent, reading its style and label.

@:noInline function layoutStructs(nodes:Array<UiNode>, width:Float):Float {
	nodes[0].frame.width = single(width);
	var total = 0.0;
	for (i in 1...nodes.length) {
		if (!nodes[i].visible)
			continue;
		final style = nodes[i].style, parent = nodes[i].parent;
		nodes[i].frame.x = single(nodes[parent].frame.x + style.padding);
		nodes[i].frame.y = single(nodes[parent].frame.y + style.gap);
		nodes[i].frame.width = single((nodes[parent].frame.width - 2.0 * style.padding) * nodes[i].grow);
		nodes[i].frame.height = single(16.0 + nodes[i].label.byteLength());
		total += nodes[i].frame.width + nodes[i].frame.height;
	}
	return total;
}

function uiStructs(rounds:Int):Void {
	final random = new Random(13),
		styles = [for (i in 0...16) new Style(i * 0.25, i * 0.5)],
		before = Collector.allocatedBytes(),
		nodes:Array<UiNode> = [];
	for (i in 0...NODES)
		nodes.push(new UiNode(new Rect(0.0, 0.0, 0.0, 0.0), 0.5 + random.next() * 0.5, i == 0 ? 0 : (i - 1) >> 2,
			i == 0 || random.next() > 0.1, "node" + i, styles[i & 15]));
	measure(rounds, Collector.allocatedBytes() - before, () -> layoutStructs(nodes, 1920.0));
}

@:noInline function layoutObjects(nodes:Array<UiNodeObject>, width:Float):Float {
	nodes[0].frame.width = single(width);
	var total = 0.0;
	for (i in 1...nodes.length) {
		if (!nodes[i].visible)
			continue;
		final style = nodes[i].style, parent = nodes[i].parent;
		nodes[i].frame.x = single(nodes[parent].frame.x + style.padding);
		nodes[i].frame.y = single(nodes[parent].frame.y + style.gap);
		nodes[i].frame.width = single((nodes[parent].frame.width - 2.0 * style.padding) * nodes[i].grow);
		nodes[i].frame.height = single(16.0 + nodes[i].label.byteLength());
		total += nodes[i].frame.width + nodes[i].frame.height;
	}
	return total;
}

function uiObjects(rounds:Int):Void {
	final random = new Random(13),
		styles = [for (i in 0...16) new Style(i * 0.25, i * 0.5)],
		before = Collector.allocatedBytes(),
		nodes:Array<UiNodeObject> = [];
	for (i in 0...NODES)
		nodes.push(new UiNodeObject(new RectObject(0.0, 0.0, 0.0, 0.0), 0.5 + random.next() * 0.5,
			i == 0 ? 0 : (i - 1) >> 2, i == 0 || random.next() > 0.1, "node" + i, styles[i & 15]));
	measure(rounds, Collector.allocatedBytes() - before, () -> layoutObjects(nodes, 1920.0));
}

// The 1M points and the 100k nodes read by `for (p in points)`, `for (i => p in points)`, and in a function with a `try`.

@:noInline function iterateStructs(points:Array<Vec3>):Float {
	var sum = 0.0;
	for (p in points)
		sum += p.x * 0.3 + p.y * 0.5 + p.z * 0.7;
	return sum;
}

@:noInline function iterateObjects(points:Array<Vec3Object>):Float {
	var sum = 0.0;
	for (p in points)
		sum += p.x * 0.3 + p.y * 0.5 + p.z * 0.7;
	return sum;
}

@:noInline function pairStructs(points:Array<Vec3>):Float {
	var sum = 0.0;
	for (i => p in points)
		sum += (p.x + p.z) * (i & 7);
	return sum;
}

@:noInline function pairObjects(points:Array<Vec3Object>):Float {
	var sum = 0.0;
	for (i => p in points)
		sum += (p.x + p.z) * (i & 7);
	return sum;
}

@:noInline function guardedStructs(points:Array<Vec3>):Float {
	var sum = 0.0;
	try {
		for (p in points)
			sum += p.x * 0.3 + p.y * 0.5 + p.z * 0.7;
	} catch (_:Exception) {
		return -1.0;
	}
	return sum;
}

@:noInline function guardedObjects(points:Array<Vec3Object>):Float {
	var sum = 0.0;
	try {
		for (p in points)
			sum += p.x * 0.3 + p.y * 0.5 + p.z * 0.7;
	} catch (_:Exception) {
		return -1.0;
	}
	return sum;
}

function structPoints():Array<Vec3> {
	final random = new Random(7), points:Array<Vec3> = [];
	for (_ in 0...POINTS)
		points.push(new Vec3(random.next(), random.next(), random.next()));
	return points;
}

function objectPoints():Array<Vec3Object> {
	final random = new Random(7), points:Array<Vec3Object> = [];
	for (_ in 0...POINTS)
		points.push(new Vec3Object(random.next(), random.next(), random.next()));
	return points;
}

function iterationStructs(rounds:Int, body:(Array<Vec3>) -> Float):Void {
	final before = Collector.allocatedBytes(), points = structPoints();
	measure(rounds, Collector.allocatedBytes() - before, () -> body(points));
}

function iterationObjects(rounds:Int, body:(Array<Vec3Object>) -> Float):Void {
	final before = Collector.allocatedBytes(), points = objectPoints();
	measure(rounds, Collector.allocatedBytes() - before, () -> body(points));
}

// 100k nodes: give each another label and style, two references written in place.

@:noInline function relabelStructs(nodes:Array<UiNode>, labels:Array<String>, styles:Array<Style>, turn:Int):Float {
	for (i in 0...nodes.length) {
		nodes[i].label = labels[(i + turn) & 15];
		nodes[i].style = styles[(i + turn) & 15];
	}
	return nodes[turn & 15].label.byteLength() + nodes[turn & 15].style.gap;
}

@:noInline function relabelObjects(nodes:Array<UiNodeObject>, labels:Array<String>, styles:Array<Style>,
		turn:Int):Float {
	for (i in 0...nodes.length) {
		nodes[i].label = labels[(i + turn) & 15];
		nodes[i].style = styles[(i + turn) & 15];
	}
	return nodes[turn & 15].label.byteLength() + nodes[turn & 15].style.gap;
}

function refsStructs(rounds:Int):Void {
	final styles = [for (i in 0...16) new Style(i * 0.25, i * 0.5)],
		labels = [for (i in 0...16) "label" + i],
		before = Collector.allocatedBytes(),
		nodes:Array<UiNode> = [];
	for (i in 0...NODES)
		nodes.push(new UiNode(new Rect(0.0, 0.0, 0.0, 0.0), 1.0, 0, true, labels[i & 15], styles[i & 15]));
	var turn = 0;
	measure(rounds, Collector.allocatedBytes() - before, () -> relabelStructs(nodes, labels, styles, turn++));
}

function refsObjects(rounds:Int):Void {
	final styles = [for (i in 0...16) new Style(i * 0.25, i * 0.5)],
		labels = [for (i in 0...16) "label" + i],
		before = Collector.allocatedBytes(),
		nodes:Array<UiNodeObject> = [];
	for (i in 0...NODES)
		nodes.push(new UiNodeObject(new RectObject(0.0, 0.0, 0.0, 0.0), 1.0, 0, true, labels[i & 15],
			styles[i & 15]));
	var turn = 0;
	measure(rounds, Collector.allocatedBytes() - before, () -> relabelObjects(nodes, labels, styles, turn++));
}

function main():Void {
	final arguments = Environment.arguments(), rounds = Int.parse(arguments[2]).unwrap();
	switch arguments[0] + "/" + arguments[1] {
		case "vec3/struct": vec3Structs(rounds);
		case "vec3/class": vec3Objects(rounds);
		case "vec3/float": vec3Floats(rounds);
		case "bbox/struct": bboxStructs(rounds);
		case "bbox/class": bboxObjects(rounds);
		case "ui/struct": uiStructs(rounds);
		case "ui/class": uiObjects(rounds);
		case "forin/struct": iterationStructs(rounds, iterateStructs);
		case "forin/class": iterationObjects(rounds, iterateObjects);
		case "pairs/struct": iterationStructs(rounds, pairStructs);
		case "pairs/class": iterationObjects(rounds, pairObjects);
		case "guarded/struct": iterationStructs(rounds, guardedStructs);
		case "guarded/class": iterationObjects(rounds, guardedObjects);
		case "refs/struct": refsStructs(rounds);
		case "refs/class": refsObjects(rounds);
		case unknown: throw new Exception('Unknown workload $unknown');
	}
}
