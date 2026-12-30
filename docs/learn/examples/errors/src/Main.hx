import std.text.ParseError;

enum PortError {
	BadNumber(cause:ParseError);
	OutOfRange(value:Int);
}

function parsePort(text:String):Result<Int, PortError> {
	final value = Int.parse(text).mapErr(PortError.BadNumber)?;
	return value < 1 || value > 65535 ? Err(OutOfRange(value)) : Ok(value);
}

function check(text:String):Result<Void, PortError> {
	parsePort(text)?;
	return Ok();
}

function describe(text:String):String
	return switch parsePort(text) {
		case Ok(value): 'port $value';
		case Err(BadNumber(_)): 'not a number: "$text"';
		case Err(OutOfRange(value)): '$value is out of range';
	}

function main():Void {
	for (text in ["8080", "abc", "70000"])
		println(describe(text));
	println(parsePort("41").map(value -> value + 1).unwrapOr(0));
	println(check("443").isOk());
	_ = check("oops");
}
