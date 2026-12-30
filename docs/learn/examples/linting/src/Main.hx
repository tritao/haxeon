import std.text.ParseError;

enum QuantityError {
	Empty;
	BadNumber(cause:ParseError);
	NotPositive(value:Int);
}

class Order {
	public function new(public final item:String, public final quantity:Int) {}

	public function describe():String
		return '$quantity × $item';

	public static function parseQuantity(text:String):Result<Int, QuantityError> {
		if (text.trim().isEmpty())
			return Err(Empty);
		final value = Int.parse(text).mapErr(QuantityError.BadNumber)?;
		return value > 0 ? Ok(value) : Err(NotPositive(value));
	}

	public static function build(item:String, rawQuantity:String):Result<Order, QuantityError> {
		final quantity = parseQuantity(rawQuantity)?;
		return Ok(Order(item, quantity));
	}
}

function main():Void {
	final quantities = ["3", "0", "abc", ""];
	final descriptions = quantities.map(raw -> switch Order.build("notebook", raw) {
		case Ok(order): order.describe();
		case Err(Empty): "missing quantity";
		case Err(BadNumber(_)): 'not a number: "$raw"';
		case Err(NotPositive(value)): 'invalid quantity: $value';
	});
	for (line in descriptions)
		println(line);
}
