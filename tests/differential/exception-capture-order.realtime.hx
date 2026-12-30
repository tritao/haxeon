class Main {
	static function nested():Void {
		var value = 1;
		var read = () -> value;
		var bump = () -> {
			value++;
			return value;
		};
		try {
			try {
				println("inner:" + bump());
				throw "inner";
			} catch (error:Exception) {
				println("caught:" + error.message + ":" + read());
				bump();
				throw "outer";
			}
		} catch (error:Dynamic) {
			println("outer:" + read());
			if (true) {
				var value = 90;
				var local = () -> {
					value++;
					return value;
				};
				println("shadow:" + local());
			}
		}
		println("after:" + read() + ":" + bump());
	}

	static function closureThrow():Void {
		var value = 10;
		var fail = () -> {
			value += 2;
			throw "closure";
		};
		try {
			fail();
		} catch (error:Exception) {
			println("closure:" + value);
		}
		var read = () -> value;
		value++;
		println("shared:" + read());
	}

	static function iterations():Void {
		var callbacks:Array<() -> Int> = [];
		for (i in 0...3) {
			var local = i * 10;
			callbacks.push(() -> {
				local++;
				return local;
			});
		}
		for (callback in callbacks)
			println("iteration:" + callback());
		for (callback in callbacks)
			println("again:" + callback());
	}

	static function main():Void {
		nested();
		closureThrow();
		iterations();
	}
}
