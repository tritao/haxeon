class DapAotProbe {
	static function total(name:String, values:Array<Int>):Int {
		var sum = name.byteLength();
		for (value in values)
			sum += value;
		return sum;
	}

	static function main():Void {
		println(total("héllo", [1, 2, 3]));
	}
}
