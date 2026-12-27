package std.expression;

/** Numeric values use host-defined base units. The empty dimension is scalar. */
enum Value implements Equatable {
	Number(amount:Float, dimension:String);
	Text(text:String);
	Boolean(value:Bool);
	Nil;
	List(items:Array<Value>);
	Record(fields:Map<String, Value>);

	/**
	 * Structural equality across all variants, including nested lists and records.
	 * Numbers follow IEEE-754 equality (`-0.0 == 0.0`, `NaN != NaN`) with matching dimension;
	 * records compare keys and values regardless of insertion order.
	 */
	public function equals(other:Value):Bool {
		return switch [this, other] {
			case [Number(a, dimA), Number(b, dimB)]: a == b && dimA == dimB;
			case [Text(a), Text(b)]: a == b;
			case [Boolean(a), Boolean(b)]: a == b;
			case [Nil, Nil]: true;
			case [List(a), List(b)]:
				if (a.length != b.length) return false;
				for (i in 0...a.length) {
					if (!a[i].equals(b[i])) return false;
				}
				true;
			case [Record(a), Record(b)]:
				if (a.size() != b.size()) return false;
				for (key => value in a) {
					final otherValue = b.get(key);
					if (otherValue == null || !value.equals(otherValue)) return false;
				}
				true;
			default: false;
		};
	}
}
