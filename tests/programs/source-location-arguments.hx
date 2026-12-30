// The compiler fills an optional SourceLocation argument with where the call was written; Haxe's haxe.PosInfos is another
// name for the prelude's SourceLocation, filled the same way. Lines are compared with each other, so the test holds wherever
// the calls move in the file.

function where(?location:SourceLocation):SourceLocation {
	if (location == null)
		throw new Exception("no location");
	return location;
}

function legacy(?pos:haxe.PosInfos):Int
	return pos == null ? -1 : pos.lineNumber;

function main():Int {
	var first = where();
	var second = where();
	var third = legacy();
	if (second.lineNumber != first.lineNumber + 1 || third != first.lineNumber + 2 || first.lineNumber <= 0)
		return 1;
	if (first.methodName != "main" || first.fileName.utf8Bytes().indexOf("source-location-arguments.hx") < 0)
		return 2;
	var given = where({fileName: "given.hx", lineNumber: 7, className: "Given", methodName: "run"});
	return given.lineNumber == 7 ? 42 : 3;
}
