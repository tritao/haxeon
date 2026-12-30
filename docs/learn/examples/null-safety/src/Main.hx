function label(name:Null<String>):String {
	return name?.toUpperCase() ?? "anonymous";
}

function main():Void {
	final names = ["Ada"];
	println(label(names.pop()));
	println(label(names.pop()));
	final counts:Map<String, Int> = ["Ada" => 3];
	final count = counts.get("Lin") ?? 0;
	println('Lin: $count');
}
