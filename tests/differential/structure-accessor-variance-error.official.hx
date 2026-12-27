// A `(get, set)` field is invariant: `{ var x(get, set):Sub; }` does not convert to `{ var x(get, set):Base; }`.
class Base {
	public function new() {}
}

class Sub extends Base {
	public function new()
		super();
}

typedef SubProp = {
	var x(get, set):Sub;
};

typedef BaseProp = {
	var x(get, set):Base;
};

class Main {
	static function widen(s:SubProp):BaseProp
		return s;

	static function main() {}
}
