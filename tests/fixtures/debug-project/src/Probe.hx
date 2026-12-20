class Probe {
	static function main() {
		var args = std.process.Environment.arguments();
		var count = args.length == 0 ? 0 : Int.parse(args[0]).unwrapOr(0);
		count += 1;
		count *= 2;
		println(count);
	}
}
