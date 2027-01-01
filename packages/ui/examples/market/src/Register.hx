private class Product {
	public final name:String;
	public final group:Int;
	public final unit:String;
	public final cents:Int;
	public final initials:String;

	public function new(name:String, group:Int, unit:String, cents:Int) {
		this.name = name;
		this.group = group;
		this.unit = unit;
		this.cents = cents;
		var start = name.startIndex();
		initials = name.slice(start, name.indexAfter(name.indexAfter(start))).toUpperCase();
	}
}

class Register {
	public static final groups = ["All", "Fruit", "Bakery", "Drinks", "Dairy"];
	public static final products = [
		new Product("Blood orange", 1, "1 kg", 329),
		new Product("Sourdough", 2, "500 g", 450),
		new Product("Cold brew", 3, "330 ml", 375),
		new Product("Greek yogurt", 4, "250 g", 195),
		new Product("Pink Lady apple", 1, "1 kg", 285),
		new Product("Butter croissant", 2, "1 pc", 210),
		new Product("Sparkling water", 3, "1 L", 125),
		new Product("Fresh milk", 4, "1 L", 189),
		new Product("Blueberries", 1, "125 g", 395),
		new Product("Sesame bagel", 2, "1 pc", 185),
		new Product("Apple juice", 3, "750 ml", 345),
		new Product("Salted butter", 4, "250 g", 399),
		new Product("Banana", 1, "1 kg", 175),
		new Product("Rye bread", 2, "400 g", 295),
		new Product("Iced tea", 3, "330 ml", 275),
		new Product("Cheddar", 4, "200 g", 415),
		new Product("Strawberries", 1, "250 g", 395),
		new Product("Lemon cake", 2, "1 slice", 325),
		new Product("Ginger beer", 3, "330 ml", 280),
		new Product("Mozzarella", 4, "125 g", 240)
	];

	static inline var batch = 10000;
	final matches:Array<Int> = [];
	final quantities:Map<Int, Int> = [];
	final basket:Array<Int> = [];
	public var query(default, null) = "";
	public var group(default, null) = 0;
	public var reviewing = false;
	public var count(default, null) = 0;
	public var total(default, null) = 0;
	var rows = 0;

	public function new() {
		filter("", 0);
	}

	public function filter(text:String, department:Int):Void {
		query = text;
		group = department;
		matches.truncate(0);
		var term = text.trim().toLowerCase();
		var digits = term;
		while (digits.startsWith("#")) digits = digits.slice(digits.indexAfter(digits.startIndex()));
		var sku = Int.parse(digits).unwrapOr(-1);
		for (i in 0...products.length) {
			var product = products[i];
			if (group != 0 && product.group != group) continue;
			if (sku > 0 && (sku - 1) % products.length == i) matches.push(sku - 1);
			else if (sku < 0 && product.name.toLowerCase().contains(term)) matches.push(i);
		}
		rows = sku >= 0 || matches.length == 0 ? matches.length : batch;
	}

	public function length():Int return reviewing ? basket.length : rows;

	public function extend(end:Int):Void {
		if (!reviewing && rows >= batch && end + 40 >= rows) rows += batch;
	}

	// Repeat the matching slots, preserving each SKU's position in the full catalog.
	public function idAt(index:Int):Int {
		if (reviewing) return index >= 0 && index < basket.length ? basket[index] : 0;
		if (matches.length == 0 || index < 0) return 0;
		return matches[index % matches.length] + (index / matches.length).toInt() * products.length;
	}

	public function quantity(id:Int):Int return quantities[id] ?? 0;

	public function change(id:Int, delta:Int):Void {
		var old = quantity(id);
		var next = old + delta;
		if (next < 0) return;
		if (next == 0) {
			quantities.remove(id);
			basket.remove(id);
		} else {
			if (old == 0) {
				var pos = 0;
				while (pos < basket.length && basket[pos] < id) pos++;
				basket.insert(pos, id);
			}
			quantities[id] = next;
		}
		count += delta;
		total += products[id % products.length].cents * delta;
	}

	public function empty():Void {
		basket.truncate(0);
		quantities.clear();
		count = 0;
		total = 0;
	}

	public static function money(cents:Int):String
		return "$" + (cents / 100).toInt() + (cents % 100 < 10 ? ".0" : ".") + cents % 100;

	public static function code(id:Int):String {
		var value = "" + (id + 1);
		while (value.codePointCount() < 6) value = "0" + value;
		return "#" + value;
	}
}
