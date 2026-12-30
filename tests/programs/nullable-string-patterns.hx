// A string constant pattern on a nullable String compares text, as on a String: payloads, array elements and the value
// itself, with a string made at run time; null matches only a null pattern.
enum Value {
	Handle(name:String, release:Null<String>);
}

function released(value:Value):Int
	return switch value {
		case Handle("r", null): 2;
		case Handle("r", "destroy"): 1;
		case _: 0;
	};

function plain(text:Null<String>):Int
	return switch text {
		case "destroy": 1;
		case null: 2;
		case _: 0;
	};

function element(texts:Array<Null<String>>):Int
	return switch texts {
		case ["destroy"]: 1;
		case [null]: 2;
		case _: 0;
	};

function main():Int {
	var built = "de" + "stroyed".utf8Bytes().slice(0, 5);
	if (released(Handle("r", "destroy")) != 1 || released(Handle("r", built)) != 1 || released(Handle("r", null)) != 2
		|| released(Handle("r", "other")) != 0)
		return 1;
	if (plain(built) != 1 || plain(null) != 2 || plain("other") != 0)
		return 2;
	if (element([built]) != 1 || element([null]) != 2 || element(["other"]) != 0)
		return 3;
	return 42;
}
