package inventory;

import runtime.ValueText;

/** The stock as an aligned table, most valuable first. */
class Report {
	public static function render(stock:Stock):String {
		var items = stock.list();
		items.sort((a, b) -> std.Comparison.compare(b.value(), a.value()));
		var width = items.fold(4,
			(widest, item) -> item.name.byteLength() > widest ? item.name.byteLength() : widest);
		var out = new std.text.StringBuilder();
		out.append("name".padEnd(width) + "  count     value\n");
		for (item in items) {
			var count = ValueText.of(item.count).padStart(5), value = money(item.value()).padStart(8);
			out.append(item.name.padEnd(width) + "  " + count + "  " + value + "\n");
		}
		return out.toString().trimEnd();
	}

	public static function money(value:Float):String {
		var cents = Math.round(value * 100);
		return Math.trunc(cents / 100) + "." + ValueText.of(cents % 100).padStart(2, "0");
	}
}
