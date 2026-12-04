// Float32 arithmetic at its own width (ADR 0024 step 3): a Float32 operation rounds to 32 bits, a literal takes the
// other operand's type, a Float32 widens to a Float implicitly, and a Float32 with any other number is a Float.
struct Particle {
	public var x:Float32 = 1.0;
	public var speed:Float32 = 0.25;

	public function new() {}
}

function widened(value:Float):Float
	return value;

struct Constants {
	public static inline final TENTH:Float32 = cast 0.1;
	public static inline final LIMIT:Float32 = 16777216;
}

function main():Int {
	var big:Float32 = 16777216;
	var stepped = big + 1;
	// 2^24 + 1 is not a Float32: the sum rounds back to 2^24, where a Float would keep it.
	if (widened(stepped) != 16777216.0)
		return 1;
	var wide:Float = big;
	if (wide + 1 != 16777217.0)
		return 2;
	var half:Float32 = 0.5;
	var third:Float32 = cast(1.0 / 3.0);
	var product = half * 3 - third / 2.0;
	if (!(product > 1.3 && product < 1.4))
		return 3;
	var negative:Float32 = -2.5;
	if (-negative != 2.5 || negative >= 0)
		return 4;
	var remainder:Float32 = 7.5;
	if (remainder % 2 != 1.5)
		return 5;
	var mixed = half + 0.25 * wide;
	if (mixed != 4194304.5)
		return 6;
	var particle = new Particle();
	particle.x = particle.x + particle.speed * 2;
	if (particle.x != 1.5)
		return 7;
	var whole:Int = cast(particle.x * 4);
	if (whole != 6)
		return 8;
	var count = 3;
	var fromInt:Float32 = cast count;
	if (fromInt * half != 1.5)
		return 9;
	var boxed:Dynamic = half;
	if (!(boxed is Float) || boxed != 0.5)
		return 10;
	var counter:Float32 = 1.5;
	counter += 1;
	counter *= 2;
	counter -= 0.5;
	counter++;
	--counter;
	++counter;
	if (counter != 5.5 || 'value $counter' != "value 5.5" || Math.sqrt(counter * counter) != 5.5)
		return 11;
	var picked:Float32 = counter > 3 ? counter : 0;
	if (picked != counter)
		return 12;
	// An inline constant folds as the program computes it: rounded to Float32 at each step.
	var tenth:Float = Constants.TENTH;
	if (tenth == 0.1 || widened(Constants.LIMIT + 1) != 16777216.0)
		return 13;
	return 42;
}
