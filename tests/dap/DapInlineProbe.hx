class DapInlineProbe {
	public static inline function helper(x:Int):Int {
		return x + 1;
	}

	static function main():Void {
		println(helper(41));
	}
}
