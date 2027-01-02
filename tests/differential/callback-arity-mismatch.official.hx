// Passing a callback with the wrong number of parameters is a compile error.
class Main {
	static function apply(f:Int->Int, value:Int):Int
		return f(value);

	static function add(a:Int, b:Int):Int
		return a + b;

	static function main():Void {
		apply(add, 5);
	}
}
