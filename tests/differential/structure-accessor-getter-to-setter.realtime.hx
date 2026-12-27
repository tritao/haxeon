// A `(get, never)` structure does not satisfy a `(get, set)` structure ("Inconsistent access").
typedef Readable = {
	var x(get, never):Int;
};

typedef ReadWrite = {
	var x(get, set):Int;
};

class Main {
	static function widen(r:Readable):ReadWrite
		return r;

	static function main() {}
}
