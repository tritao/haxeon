// An unannotated argument has its default's type: a case of an enum, bare or qualified, a value of an enum abstract or a static.
enum Severity {
	Error;
	Warning;
}

enum abstract Mode(Int) {
	var Fast = 3;
	var Slow = 5;
}

class Limits {
	public static inline final MAX = 20;
	public static final STAGE = "stage";
}

class Checks {
	static final OFFSET = 4;

	public static function severity(?value = Error):Int
		return value == Warning ? 1 : 2;

	public static function qualified(value = Severity.Warning):Int
		return value == Warning ? 1 : 2;

	public static function mode(value = Slow):Int
		return cast value;

	public static function stage(value = Limits.STAGE):Int
		return value.byteLength();

	public static function offset(value = OFFSET):Int
		return value;

	public static function limit(value = Limits.MAX):Int
		return value;
}

function main():Int {
	// 2 + 1 + 1 + 5 + 3 + 5 + 2 + 4 + 20 - 1 = 42
	return Checks.severity() + Checks.severity(Warning) + Checks.qualified() + Checks.mode() + Checks.mode(Fast)
		+ Checks.stage() + Checks.stage("ab") + Checks.offset() + Checks.limit() - 1;
}
