// A default argument expression whose type does not match its parameter type is a compile error.
class Main {
	static function scale(value:Int, factor:Int = "two"):Int
		return value * factor;

	static function main():Void {
		scale(3);
	}
}
