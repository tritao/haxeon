// Writing a structure field with `(get, null)` access is rejected ("This expression cannot be accessed for writing").
typedef ReadNull = {
	var x(get, null):Int;
};

class Main {
	static function write(s:ReadNull):Void
		s.x = 1;

	static function main() {}
}
