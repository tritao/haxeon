#if !wasm
import std.memory.Collector;
import std.process.Environment;
import std.time.Instant;
#end

class Planet {
	public var x:Float;
	public var y:Float;
	public var z:Float;
	public var vx:Float;
	public var vy:Float;
	public var vz:Float;
	public var mass:Float;

	public function new(x:Float, y:Float, z:Float, vx:Float, vy:Float, vz:Float, mass:Float) {
		this.x = x;
		this.y = y;
		this.z = z;
		this.vx = vx;
		this.vy = vy;
		this.vz = vz;
		this.mass = mass;
	}
}

class Main {
	static final SOLAR_MASS = 4.0 * Math.PI * Math.PI;
	static final DAYS_PER_YEAR = 365.24;
	static final DT = 1e-2;

	static function makePlanets():Array<Planet> {
		var bodies = [
			new Planet(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, SOLAR_MASS),
			new Planet(4.84143144246472090e+00, -1.16032004402742839e+00, -1.03622044471123109e-01,
				1.66007664274403694e-03 * DAYS_PER_YEAR, 7.69901118419740425e-03 * DAYS_PER_YEAR,
				-6.90460016972063023e-05 * DAYS_PER_YEAR, 9.54791938424326609e-04 * SOLAR_MASS),
			new Planet(8.34336671824457987e+00, 4.12479856412430479e+00, -4.03523417114321381e-01,
				-2.76742510726862411e-03 * DAYS_PER_YEAR, 4.99852801234917238e-03 * DAYS_PER_YEAR,
				2.30417297573763929e-05 * DAYS_PER_YEAR, 2.85885980666130812e-04 * SOLAR_MASS),
			new Planet(1.28943695621391310e+01, -1.51111514016986312e+01, -2.23307578892655734e-01,
				2.96460137564761618e-03 * DAYS_PER_YEAR, 2.37847173959480950e-03 * DAYS_PER_YEAR,
				-2.96589568540237556e-05 * DAYS_PER_YEAR, 4.36624404335156298e-05 * SOLAR_MASS),
			new Planet(1.53796971148509165e+01, -2.59193146099879641e+01, 1.79258772950371181e-01,
				2.68067772490389322e-03 * DAYS_PER_YEAR, 1.62824170038242295e-03 * DAYS_PER_YEAR,
				-9.51592254519715870e-05 * DAYS_PER_YEAR, 5.15138902046611451e-05 * SOLAR_MASS)
		];
		var px = 0.0, py = 0.0, pz = 0.0;
		for (b in bodies) {
			px += b.vx * b.mass;
			py += b.vy * b.mass;
			pz += b.vz * b.mass;
		}
		bodies[0].vx = -px / SOLAR_MASS;
		bodies[0].vy = -py / SOLAR_MASS;
		bodies[0].vz = -pz / SOLAR_MASS;
		return bodies;
	}

	static function advance(bodies:Array<Planet>, dt:Float):Void {
		var count = bodies.length;
		for (i in 0...count) {
			var b = bodies[i], vx = b.vx, vy = b.vy, vz = b.vz;
			for (j in (i + 1)...count) {
				var b2 = bodies[j], dx = b.x - b2.x, dy = b.y - b2.y, dz = b.z - b2.z;
				var dist2 = dx * dx + dy * dy + dz * dz;
				var mag = dt / (dist2 * Math.sqrt(dist2));
				vx -= dx * b2.mass * mag;
				vy -= dy * b2.mass * mag;
				vz -= dz * b2.mass * mag;
				b2.vx += dx * b.mass * mag;
				b2.vy += dy * b.mass * mag;
				b2.vz += dz * b.mass * mag;
			}
			b.vx = vx;
			b.vy = vy;
			b.vz = vz;
			b.x += vx * dt;
			b.y += vy * dt;
			b.z += vz * dt;
		}
	}

	static function energy(bodies:Array<Planet>):Float {
		var e = 0.0, count = bodies.length;
		for (i in 0...count) {
			var b = bodies[i];
			e += 0.5 * b.mass * (b.vx * b.vx + b.vy * b.vy + b.vz * b.vz);
			for (j in (i + 1)...count) {
				var b2 = bodies[j], dx = b.x - b2.x, dy = b.y - b2.y, dz = b.z - b2.z;
				e -= (b.mass * b2.mass) / Math.sqrt(dx * dx + dy * dy + dz * dz);
			}
		}
		return e;
	}

	static inline function evalA(i:Int, j:Int):Float
		return 1.0 / ((i + j) * (i + j + 1) / 2.0 + i + 1);

	static function evalATimesU(n:Int, u:Array<Float>, out:Array<Float>):Void {
		for (i in 0...n) {
			var sum = 0.0;
			for (j in 0...n)
				sum += evalA(i, j) * u[j];
			out[i] = sum;
		}
	}

	static function evalAtTimesU(n:Int, u:Array<Float>, out:Array<Float>):Void {
		for (i in 0...n) {
			var sum = 0.0;
			for (j in 0...n)
				sum += evalA(j, i) * u[j];
			out[i] = sum;
		}
	}

	static function spectralNorm(n:Int, rounds:Int):Float {
		var u = [for (_ in 0...n) 1.0], v = [for (_ in 0...n) 0.0], tmp = [for (_ in 0...n) 0.0];
		for (_ in 0...rounds) {
			evalATimesU(n, u, tmp);
			evalAtTimesU(n, tmp, v);
			evalATimesU(n, v, tmp);
			evalAtTimesU(n, tmp, u);
		}
		var vBv = 0.0, vv = 0.0;
		for (i in 0...n) {
			vBv += u[i] * v[i];
			vv += v[i] * v[i];
		}
		return Math.sqrt(vBv / vv);
	}

	@:noInline static function runWorkload(scale:Int):Int {
		var bodies = makePlanets(), steps = 400000 * scale;
		for (_ in 0...steps)
			advance(bodies, DT);
		var e = energy(bodies), sn = spectralNorm(300, 12 * scale);
		return Math.round(e * 1e6) * 31 + Math.round(sn * 1e6);
	}

	#if wasm
	public static function main():Int
		return runWorkload(1);
	#else
	static function medianOf(values:Array<Float>):Float {
		for (i in 1...values.length) {
			var v = values[i], j = i - 1;
			while (j >= 0 && values[j] > v) {
				values[j + 1] = values[j];
				j--;
			}
			values[j + 1] = v;
		}
		return values[values.length >> 1];
	}

	public static function main():Void {
		var args = Environment.arguments(), scale = args.length > 0 && args[0] == "2" ? 2 : 1;
		var allocsBefore = Collector.allocations(),
			bytesBefore = Collector.allocatedBytes(),
			checksum = runWorkload(scale),
			allocs = Collector.allocations() - allocsBefore,
			allocBytes = Collector.allocatedBytes() - bytesBefore;
		var times:Array<Float> = [];
		for (_ in 0...5) {
			var t0 = Instant.now(), check = runWorkload(scale), elapsed = t0.elapsed() * 1000.0;
			if (check != checksum)
				throw 'checksum mismatch: $check != $checksum';
			times.push(elapsed);
		}
		var medianMs = Math.round(medianOf(times) * 100.0) / 100.0;
		println('BENCH numeric checksum=$checksum allocs=$allocs alloc_bytes=$allocBytes median_ms=$medianMs');
	}
	#end
}
