// Each sized integer type names its least and greatest values (`UInt8.MAX`), and arithmetic at a bound wraps at the
// type's width.

@:hlNative("std", "sys_exit")
extern function exit(code:Int):Void;

class Main {
	static function main() {
		var failures = 0;
		var minInt8 = Int8.MIN, maxInt8 = Int8.MAX;
		if (minInt8 != -128 || maxInt8 != 127)
			failures++;
		if (maxInt8 + 1 != Int8.MIN)
			failures++;
		var maxUInt8 = UInt8.MAX;
		if (UInt8.MIN != 0 || maxUInt8 != 255 || maxUInt8 + 1 != UInt8.MIN)
			failures++;
		if (Int16.MIN != -32768 || Int16.MAX != 32767 || Int16.MAX + 1 != Int16.MIN)
			failures++;
		if (UInt16.MIN != 0 || UInt16.MAX != 65535 || UInt16.MAX + 1 != UInt16.MIN)
			failures++;
		var maxUInt32 = UInt32.MAX;
		var widened:Int64 = maxUInt32;
		if (UInt32.MIN != 0 || widened != 4294967295 || maxUInt32 + 1 != UInt32.MIN)
			failures++;
		var maxUInt64 = UInt64.MAX;
		if (UInt64.MIN != 0 || maxUInt64 + 1 != UInt64.MIN || '$maxUInt64' != "18446744073709551615")
			failures++;
		if (UInt64.MAX <= UInt64.MIN || UInt32.MAX <= UInt32.MIN)
			failures++;
		var widest:Int = UInt16.MAX;
		exit(failures == 0 && widest == 65535 ? 42 : failures);
	}
}
