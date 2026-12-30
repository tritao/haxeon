function main():Int {
	var f = String.fromCharCode;
	var text = String.fromCharCode(72) + f(0x263A);
	if (Int.MAX + 1 != Int.MIN || Int.MIN.abs() != Int.MIN || Int.MAX != 2147483647)
		return 1;
	if (Int.parse("-2147483648").unwrap() != Int.MIN || Int.parse("ff", 16).unwrap() != 255
		|| Int.parse("2147483648").isOk())
		return 3;
	if (Int64.parse("9223372036854775807").unwrap() != Int64.MAX
		|| Int64.parse("-9223372036854775808").unwrap() != Int64.MIN)
		return 4;
	if (Float.parse("2.5e3").unwrap() != 2500 || !Float.parse("nan").unwrap().isNaN() || Float.NaN == Float.NaN)
		return 5;
	if (Float.POSITIVE_INFINITY != -Float.NEGATIVE_INFINITY || (Float.PI * 1e6).round() != 3141593 || Float.E <= 2.7)
		return 6;
	return text.utf8Bytes().get(0) == 72 && text.utf8Bytes().drop(1) == f(0x263A) ? 42 : 2;
}
