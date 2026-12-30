// Only the last argument may be a rest parameter.
class Main {
	static function f(...values:Int, last:Int):Int
		return last;

	static function main():Void {
		println(f(1));
	}
}
