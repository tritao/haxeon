import haxe.Json;

function main():Int {
	var parsed:Dynamic =
		Json.parse(' {"é水":"🙂", "escaped":"a\\nb\\t\\\"c", "unicode":"\\u00e9\\u6c34", "pair":"\\ud83d\\ude42", "n":-1.25e-3} ');
	if (Reflect.field(parsed, "é水") != "🙂")
		return 1;
	if (Reflect.field(parsed, "escaped") != "a\nb\t\"c")
		return 2;
	if (Reflect.field(parsed, "unicode") != "é水")
		return 3;
	if (Reflect.field(parsed, "pair") != "🙂")
		return 4;
	var number:Float = Reflect.field(parsed, "n");
	if (Math.abs(number + 0.00125) > 1e-12)
		return 5;
	var numbers:Dynamic = Json.parse('{"maxInt":2147483647,"minInt":-2147483648,"negZero":-0,"u31":2147483648,'
		+ '"belowMin":-2147483649,"bytes":4294967296,"safeMax":9007199254740991,'
		+ '"wholeFloat":1.0,"expInt":1e5}');
	var maxInt:Dynamic = Reflect.field(numbers, "maxInt"),
		minInt:Dynamic = Reflect.field(numbers, "minInt"),
		negZero:Dynamic = Reflect.field(numbers, "negZero"),
		u31:Dynamic = Reflect.field(numbers, "u31"),
		belowMin:Dynamic = Reflect.field(numbers, "belowMin"),
		bytes:Dynamic = Reflect.field(numbers, "bytes"),
		safeMax:Dynamic = Reflect.field(numbers, "safeMax"),
		wholeFloat:Dynamic = Reflect.field(numbers, "wholeFloat"),
		expInt:Dynamic = Reflect.field(numbers, "expInt");
	if (!Std.isOfType(maxInt, Int) || maxInt != 2147483647 || !Std.isOfType(minInt, Int) || minInt != -2147483648
		|| !Std.isOfType(negZero, Int) || negZero != 0)
		return 11;
	var u31f:Float = u31, belowMinf:Float = belowMin, bytesf:Float = bytes, safeMaxf:Float = safeMax;
	if (Std.isOfType(u31, Int) || !Std.isOfType(u31, Float) || u31f != 2147483648.0
		|| Std.isOfType(belowMin, Int) || !Std.isOfType(belowMin, Float) || belowMinf != -2147483649.0
		|| Std.isOfType(bytes, Int) || bytesf != 4294967296.0
		|| Std.isOfType(safeMax, Int) || safeMaxf != 9007199254740991.0)
		return 12;
	if (Std.isOfType(wholeFloat, Int) || !Std.isOfType(wholeFloat, Float) || Std.isOfType(expInt, Int)
		|| !Std.isOfType(expInt, Float))
		return 13;
	for (invalid in [
		'"\\ud800"',
		'"\\udc00"',
		'"\\ud800\\u0041"',
		'"\\x"',
		'"line\nbreak"',
		'[1,]',
		'{"x":}',
		'01',
		'1.',
		'1e+',
		'true false'
	]) {
		var rejected = false;
		try
			Json.parse(invalid)
		catch (_:Dynamic)
			rejected = true;
		if (!rejected)
			return 6;
	}
	var buffer = new std.text.StringBuilder();
	if (buffer.toString() != "")
		return 8;
	buffer.append("é水🙂");
	buffer.append("ab\nc".utf8Bytes().slice(1, 3));
	buffer.appendChar(65);
	if (buffer.toString() != "é水🙂b\nA" || buffer.toString() != "é水🙂b\nA")
		return 9;
	buffer.append("tail");
	if (buffer.toString() != "é水🙂b\nAtail")
		return 10;
	var large = new std.text.StringBuilder();
	large.append("[");
	for (i in 0...10000) {
		if (i > 0)
			large.append(",");
		large.append('"é水🙂"');
	}
	large.append("]");
	var values:Array<Dynamic> = cast Json.parse(large.toString());
	return values.length == 10000 && values[9999] == "é水🙂" ? 42 : 7;
}
