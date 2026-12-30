import std.text.ParseError;

function showDefer():Void {
	var x = 1;
	final snap = x;
	defer println('snap=$snap x=$x');
	x = 2;
}

function doublePort(text:String):Result<Int, ParseError> {
	final port = Int.parse(text)?;
	return Ok(port * 2);
}

function main():Void {
	showDefer();
	switch doublePort("40") {
		case Ok(v): println('port=$v');
		case Err(e): println('err=$e');
	}
}
