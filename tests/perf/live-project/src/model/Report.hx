package model;

import runtime.ValueText;

class Report {
	public static function describe(counter:Counter):String
		return "total " + label(counter.total);

	static function label(value:Int):String
		return ValueText.of(value);
}
