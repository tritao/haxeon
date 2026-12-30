import inventory.Item;
import inventory.Parser;
import inventory.Report;
import inventory.Stock;
import std.fs.Files;
import std.fs.Path;
import std.process.Environment;

/** A small program of the kind perf-guard's small-project build measures: stdlib collections, strings and sys. */
class Main {
	static function main() {
		var stock = new Stock();
		for (item in Parser.parse("apple,fruit,3,0.5\npear,fruit,2,0.75\nleek,vegetable,5,1.2\nbread,bakery,1,2.5\n"))
			stock.add(item);
		var arguments = Environment.arguments();
		if (arguments.length > 0 && Files.metadata(Path.of(arguments[0])).isOk())
			for (item in Parser.parse(Files.readText(Path.of(arguments[0])).unwrap()))
				stock.add(item);
		stock.remove("pear", 1);
		println(Report.render(stock));
		println('categories: ${[for (category in stock.categories()) category].join(", ")}');
		println('total: ${Report.money(stock.total())}');
	}
}
