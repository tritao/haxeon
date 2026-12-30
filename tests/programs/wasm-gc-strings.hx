function main():Int {
	var combined = "ha" + "xeon",
		left:Dynamic = "same",
		right:Dynamic = "sa" + "me";
	return combined.byteLength() == 6 && combined == "haxeon" && combined.utf8Bytes().get(0) == 104 && left == right
		? 42 : 0;
}
