// Reading a structure field with `never` read access is rejected ("This expression cannot be accessed for reading").
typedef WriteOnly = {
	var x(never, set):Int;
};

class Main {
	static function read(s:WriteOnly):Int
		return s.x;

	static function main() {}
}
