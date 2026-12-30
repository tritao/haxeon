enum Failure {
	Negative;
	TooLarge(by:Int);
}

class Holder {
	public var last:Null<Result<Int, Failure>>;

	public function new() {}
}

interface Limit {
	function check(value:Int):Result<Int, Failure>;
}

class Low implements Limit {
	public function new() {}

	public function check(value:Int):Result<Int, Failure>
		return value < 0 ? Err(Negative) : Ok(value);
}

class High implements Limit {
	public function new() {}

	public function check(value:Int):Result<Int, Failure>
		return value > 100 ? Err(TooLarge(value - 100)) : Ok(value + 1);
}

class Counter {
	public function new() {}

	public function step(value:Int):Result<Int, Failure>
		return Ok(value + 1);

	public function last(value:Int):Result<Int, Failure>
		return value < 0 ? Err(Negative) : Ok(value);
}

class LaterCounter extends Counter {
	override public function step(value:Int):Result<Int, Failure>
		return value > 100 ? Err(TooLarge(value)) : Ok(value + 2);
}

class ResultCensus {
	static final text = "ok";
	static final limits:Array<Limit> = [new Low(), new High()];
	static final counters:Array<Counter> = [new Counter(), new LaterCounter()];
	static final holder = new Holder();
	static var saved:Null<Result<String, Failure>>;
	static final values:Array<Result<Int, Failure>> = [Ok(40), Err(Negative), Err(TooLarge(2))];

	static function checked(value:Int):Result<Int, Failure> {
		if (value < 0)
			return Err(Negative);
		if (value > 100)
			return Err(TooLarge(value - 100));
		return Ok(value);
	}

	static function named(flag:Bool):Result<String, Failure>
		return flag ? Ok(text) : Err(Negative);

	static function done(value:Int):Result<Void, Failure>
		return value < 0 ? Err(Negative) : Ok();

	static function score(value:Result<Int, Failure>):Int
		return switch value {
			case Ok(number): number;
			case Err(Negative): -1;
			case Err(TooLarge(by)): -by;
		};

	static function half(value:Int):Int
		return value >> 1;

	static function next(value:Int):Result<Int, Failure>
		return checked(value + 1);

	static function code(failure:Failure):Int
		return switch failure {
			case Negative: -1;
			case TooLarge(by): -by;
		};

	static function doubled(value:Int):Result<Int, Failure> {
		var number = try checked(value);
		return Ok(number * 2);
	}

	static function orElse<T>(value:Result<T, Failure>, fallback:T):T
		return switch value {
			case Ok(found): found;
			case Err(_): fallback;
		};

	/** Each line is 0 when right: `try`, the methods with static functions as callbacks, and a generic function over an instance. */
	static function operations(index:Int):Int {
		if (!checked(1).isOk() || checked(-1).isOk())
			return -100;
		return doubled(20).unwrapOr(0) + doubled(-5).unwrapOr(1) - 41
			+ checked(4).map(half).unwrapOr(0) - 2
			+ checked(4).andThen(next).unwrapOr(0) - 5
			+ switch checked(103).mapErr(code) {
				case Ok(_): -100;
				case Err(by): by + 3;
			}
				+orElse(checked(index % 100), -1) - index % 100 + orElse(named(false), "x").byteLength() - 1;
	}

	/** 0 when right: a Result through an interface, an overridden class method and a class method no subclass overrides. */
	static function calls(index:Int):Int {
		var odd = index & 1;
		return limits[odd].check(20).unwrapOr(0) - 20 - odd
			+ counters[odd].step(20).unwrapOr(0) - 21 - odd
			+ counters[odd].last(-1).unwrapOr(7) - 7;
	}

	/** Text of a Result and of its error, and a value `unwrap` takes: printing one keeps neither out of the inline values. */
	public static function described():String {
		var failed = checked(103), failure = switch failed {
			case Ok(_): Negative;
			case Err(failure): failure;
		};
		return '$failed $failure ${checked(7).unwrap()}';
	}

	@:expose public static function perform(count:Int):Int {
		var sum = 0;
		for (index in 0...count) {
			var first = checked(40);
			var copy = first;
			first = checked(-1);
			holder.last = copy;
			saved = named(true);
			var label = switch saved {
				case null: -100;
				case Ok(value): value.byteLength();
				case Err(_): -100;
			};
			var finished = switch done(index) {
				case Ok(): 0;
				case Err(_): -100;
			};
			var kept = holder.last;
			sum += (kept == null ? -100 : score(kept)) + label + finished;
			if (score(first) != -1 || score(checked(103)) != -3 || operations(index) != 0 || calls(index) != 0)
				return -1;
		}
		return sum;
	}

	public static function arrays():Bool {
		var created = new Array<Result<Int, Failure>>();
		created.push(checked(2));
		created.push(checked(-5));
		if (score(created[0]) != 2 || score(created[1]) != -1)
			return false;
		var copy = values[0];
		values[0] = Err(TooLarge(9));
		if (score(copy) != 40)
			return false;
		values[0] = copy;
		var sum = 0;
		for (value in values)
			sum += score(value);
		return sum == 37;
	}
}

function main():Int {
	if (!ResultCensus.arrays() || ResultCensus.perform(8) != 336
		|| ResultCensus.described() != "Err(TooLarge(3)) TooLarge(3) 7")
		return 1;
	#if !wasm
	for (count in [8, 1024]) {
		std.memory.Collector.startCensus(0);
		var before = std.memory.Collector.allocatedBytes();
		var result = ResultCensus.perform(count);
		var allocated = std.memory.Collector.allocatedBytes() - before;
		std.memory.Collector.stopCensus();
		if (result != 42 * count || allocated != 0)
			return 2;
	}
	#end
	return 42;
}
