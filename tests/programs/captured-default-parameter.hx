// A parameter's default fill is not a write a closure shares: a parameter only it writes is captured by value, and the reads
// typed before the capture agree with that storage. One the body writes after the closure is made still shares a cell.

/** Reads the parameter before a recursive local function inside a try captures it. */
function scaled(values:Array<Float>, ?tolerance:Float = 0.5):Array<Float> {
	if (values.length == 0 || !Math.isFinite(tolerance) || tolerance <= 0.0)
		throw "bad";
	var out:Array<Float> = [];
	for (value in values) {
		try {
			function split(a:Float, b:Float, depth:Int):Void {
				if (b - a > tolerance && depth < 4) {
					split(a, (a + b) * 0.5, depth + 1);
					split((a + b) * 0.5, b, depth + 1);
				} else
					out.push(b * value);
			}
			split(0.0, 1.0, 0);
		} catch (error:Dynamic) {
			throw error;
		}
	}
	return out;
}

/** Reads the parameter before a closure that writes it captures it. */
function bumped(?step:Float = 0.5):Float {
	var before = step * 2.0;
	var bump = () -> step += 1.0;
	try {
		bump();
	} catch (error:Dynamic) {
		throw error;
	}
	var after:Float = step ?? 0.0;
	return before + after;
}

function main():Int {
	if (scaled([1.0, 2.0]).length != 4 || scaled([1.0], 0.1).length != 16)
		return 1;
	if (bumped() != 2.5 || bumped(2.0) != 7.0)
		return 2;
	// A lambda's own defaulted parameter, read before a closure inside it captures it.
	var lambda = (?scale:Float = 3.0) -> {
		var first = scale + 1.0;
		var read = () -> scale * first;
		return read();
	};
	if (lambda() != 12.0 || lambda(1.0) != 2.0)
		return 3;
	return 42;
}
