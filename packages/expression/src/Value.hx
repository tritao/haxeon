package std.expression;

/** Numeric values use host-defined base units. The empty dimension is scalar. */
enum Value {
	Number(amount:Float, dimension:String);
	Text(text:String);
	Boolean(value:Bool);
	Nil;
	List(items:Array<Value>);
	Record(fields:Map<String, Value>);
}
