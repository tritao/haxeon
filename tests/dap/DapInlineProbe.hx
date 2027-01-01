class DapInlineProbe {
	static inline function innermost(value:Int):Int {
		var doubled = value * 2;
		return doubled + 1;
	}

	public static inline function helper(amount:Int):Int {
		var shifted = innermost(amount) + 3;
		return shifted - 1;
	}

	static var base = 20;

	static function main():Void {
		var first = helper(base);
		var second = helper(first);
		println(second);
	}
}
