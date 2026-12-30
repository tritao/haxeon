class Later {
	public static var total = Earlier.base * 10;
	public static var label = "total " + total;
	public static var ratio = Earlier.half * 2;
}

class Earlier {
	public static var base = 1 + Math.trunc(2.5);
	public static var half = base / 2;
}

class Main {
	static function main() {
		var total:Int = Later.total;
		var label:String = Later.label;
		var ratio:Float = Later.ratio;
		println(total > 0);
		println(label.startsWith("total"));
		println(ratio >= 0);
	}
}
