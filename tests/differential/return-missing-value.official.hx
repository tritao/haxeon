// A function with a non-Void return type must return a value on every control-flow path.
class Main {
	static function pick(flag:Bool):Int {
		if (flag)
			return 1;
	}

	static function main():Void {
		pick(true);
	}
}
