enum ParseError {
	Empty;
	NotPositive(value:Int);
}

class Order {
	public function new(public final item:String, public final quantity:Int) {}

	public function describe():String
		return '$quantity × $item';

	public static function parseQuantity(text:String):Result<Int, ParseError> {
		if (text.trim().isEmpty())
			return Err(Empty);
		final value = switch Int.parse(text) {
			case Ok(number): number;
			case Err(_): return Err(NotPositive(0));
		};
		return value > 0 ? Ok(value) : Err(NotPositive(value));
	}

	public static function build(item:String, rawQuantity:String):Result<Order, ParseError> {
		final quantity = parseQuantity(rawQuantity)?;
		return Ok(Order(item, quantity));
	}
}

function main():Void {
	final quantities = ["3", "0", ""];
	final descriptions = quantities.map(raw -> switch Order.build("notebook", raw) {
		case Ok(order): order.describe();
		case Err(Empty): "missing quantity";
		case Err(NotPositive(value)): 'invalid quantity: $value';
	});
	for (line in descriptions)
		println(line);
}
