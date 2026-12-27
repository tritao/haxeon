// Writing a structure field with `(get, never)` access is rejected ("This expression cannot be accessed for writing").
typedef Readable = {
	var x(get, never):Int;
};

class Main {
	static function write(s:Readable):Void
		s.x = 1;

	static function main() {}
}
