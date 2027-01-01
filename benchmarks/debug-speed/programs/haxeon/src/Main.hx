// The debug-speed workload. Every language's program has these functions, locals and statements, line for line in meaning:
// main -> simulate -> advance -> weigh -> clampValue, a loop of ITERATIONS, and a frame with a struct, an array and scalars.
// The markers BP_LOOP and BP_FRAME are where run.py sets its breakpoints.

// A class, so that advance writes through it as the other languages' pointers do; the copies are written out.
class Particle {
	public var id:Int;
	public var x:Float;
	public var y:Float;
	public var label:String;

	public function new(id:Int, x:Float, y:Float, label:String) {
		this.id = id;
		this.x = x;
		this.y = y;
		this.label = label;
	}
}

final ITERATIONS = 200;

function clampValue(value:Float):Float {
	var limit = 1000.0;
	if (value > limit)
		return limit;
	return value;
}

function weigh(p:Particle, samples:Array<Int>, i:Int):Float {
	var snapshot = new Particle(p.id, p.x, p.y, p.label);
	var window = [samples[0], samples[1], samples[2], samples[3]];
	var index = i % 4;
	var tag = "weigh";
	var raw = snapshot.x * 0.5 + window[index];
	return clampValue(raw); // BP_FRAME
}

function advance(p:Particle, samples:Array<Int>, i:Int):Float {
	var moved = new Particle(p.id, p.x, p.y, p.label);
	moved.x = moved.x + 0.25;
	moved.y = moved.y + 0.5;
	var gain = weigh(moved, samples, i);
	p.x = moved.x;
	p.y = moved.y;
	return gain;
}

function simulate(p:Particle, samples:Array<Int>, i:Int):Float {
	var gain = advance(p, samples, i);
	var bonus = gain * 0.5;
	return bonus;
}

function main():Void {
	var particle = new Particle(7, 1.0, 2.0, "probe");
	var samples = [3, 1, 4, 1, 5, 9, 2, 6];
	var name = "debug-speed";
	var total = 0.0;
	var count = 0;
	for (step in 0...ITERATIONS) {
		var delta = simulate(particle, samples, step); // BP_LOOP
		total = total + delta;
		count = count + 1;
		var squared = count * count;
		var odd = squared % 2 == 1;
	}
	trace(name + " " + count + " " + total);
}
