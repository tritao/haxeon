// Reading a structure field with `null` read access is rejected ("This expression cannot be accessed for reading").
typedef ReadNull = {
	var x(null, set):Int;
};

class Main {
	static function read(s:ReadNull):Int
		return s.x;

	static function main() {}
}
