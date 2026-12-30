// Operations on inline constants fold to what the program computes at runtime: Int arithmetic wraps to 32 bits, a shift counts
// with the low 5 bits (6 for Int64), `% -1` leaves no remainder, and an Int or Bool constant converts to its text, so
// `"n=" + COUNT` is a constant String, an inline field's initializer included. A Float constant still prints at runtime.
import runtime.SystemRandom;

class Limits {
	public static inline final COUNT = 64;
	public static inline final MASK = COUNT - 1;
	public static inline final ON = true;
	public static inline final LABEL = "n=" + COUNT;
	public static inline final FLAGGED = "on=" + ON + "/" + (COUNT - 1) + "/" + -COUNT;
	public static inline final SUM = COUNT + 1 + "x";
	public static inline final WRAPPED = 0x7fffffff + 1;
	public static inline final PRODUCT = 0x10000 * 0x10000;
	public static inline final SHIFTED = 1 << 33;
	public static inline final UNSIGNED = -2147483648 >>> 33;
	public static inline final REMAINDER = -2147483648 % -1;
	public static inline final WIDE:std.Int64 = 0x100000000 << 65;
	public static inline final HALF = 0.5;
	public static inline final NOT_COUNT = ~COUNT;
	public static inline final ORDERED = COUNT > 3 && COUNT >= 64 && COUNT != 3;
}

class Main {
	static function check(condition:Bool, code:Int):Int
		return condition ? 0 : code;

	static function main():Int {
		var failures = 0, index = SystemRandom.next(1);
		failures += check(Limits.LABEL == "n=64", 1);
		failures += check(Limits.FLAGGED == "on=true/63/-64", 2);
		failures += check(Limits.SUM == "65x", 3);
		failures += check(Limits.WRAPPED == -2147483648, 4);
		failures += check(Limits.PRODUCT == 0, 5);
		failures += check(Limits.SHIFTED == 2, 6);
		failures += check(Limits.UNSIGNED == 1073741824, 7);
		failures += check(Limits.REMAINDER == 0, 8);
		failures += check(Limits.WIDE == 0x200000000, 9);
		failures += check("h=" + Limits.HALF == "h=0.5", 10);
		failures += check(Limits.NOT_COUNT == -65, 11);
		failures += check(Limits.ORDERED, 12);
		// The same operations in a body, beside a value known only at runtime.
		failures += check("i=" + (index + Limits.MASK) == "i=63", 13);
		failures += check("c=" + Limits.COUNT + index == "c=640", 14);
		failures += check('${Limits.COUNT}:${Limits.ON}' == "64:true", 15);
		failures += check((index | 64) & Limits.MASK == 0, 16);
		return failures == 0 ? 42 : failures;
	}
}
