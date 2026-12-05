class DapInlineProbe {
	public static inline function helper(x:Int):Int {
		return x + 1;
	}

	static function main():Void {
		Sys.println(helper(41));
	}
}
