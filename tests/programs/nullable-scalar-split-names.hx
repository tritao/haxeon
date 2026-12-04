// A function with a private scalar ABI version (its enum argument is passed by its parts) whose nullable scalar result is
// split in both: each version has its own specialization, under its own name (ADR 0023).
enum Constant {
	Integer(value:Int);
	Floating(value:Float);
	Text(value:String);
	Missing;
}

class Constants {
	public static function integerValue(value:Null<Constant>):Null<Int>
		return switch value {
			case Integer(number): number;
			default: null;
		};

	public static function numberValue(value:Null<Constant>):Null<Float>
		return switch value {
			case Integer(number): number;
			case Floating(number): number;
			default: null;
		};
}

function main():Int {
	if (Constants.integerValue(Integer(4)) != 4 || Constants.integerValue(Text("x")) != null
		|| Constants.integerValue(null) != null)
		return 1;
	if (Constants.numberValue(Floating(1.5)) != 1.5 || Constants.numberValue(Integer(2)) != 2.0
		|| Constants.numberValue(Missing) != null)
		return 2;
	var integer:Null<Constant>->Null<Int> = Constants.integerValue,
		number:Null<Constant>->Null<Float> = Constants.numberValue;
	if (integer(Integer(7)) != 7 || integer(Missing) != null || number(Floating(0.25)) != 0.25 || number(null) != null)
		return 3;
	return 42;
}
