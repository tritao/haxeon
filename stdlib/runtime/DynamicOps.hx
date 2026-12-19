package runtime;

/**
	Operators whose operand is a Dynamic value: what the values are, Int, Float or String, is only known when the
	program runs, so the typer calls these where an operand is Dynamic. The result types are Haxe's: `+` is Dynamic
	(two Ints give an Int, a String joins, anything else a Float), `-`, `*`, `/`, `%` and negation are Float, the bitwise
	and shift operators are Int, and the comparisons are Bool.
**/
class DynamicOps {
	/** `left + right`: the strings joined when either is a string, an `Int` when both are, a `Float` otherwise. */
	public static function add(left:Dynamic, right:Dynamic):Dynamic {
		if ((left is String) || (right is String))
			return Std.string(left) + Std.string(right);
		if (bothInts(left, right)) {
			var first:Int = left, second:Int = right;
			return first + second;
		}
		return number(left) + number(right);
	}

	/** `left - right`, as `Float`s. */
	public static function sub(left:Dynamic, right:Dynamic):Float
		return number(left) - number(right);

	/** `left * right`, as `Float`s. */
	public static function mul(left:Dynamic, right:Dynamic):Float
		return number(left) * number(right);

	/** `left / right`, as `Float`s. */
	public static function div(left:Dynamic, right:Dynamic):Float
		return number(left) / number(right);

	/** `left % right`, as `Float`s. */
	public static function mod(left:Dynamic, right:Dynamic):Float
		return number(left) % number(right);

	/** `-value`, as a `Float`. */
	public static function neg(value:Dynamic):Float
		return -number(value);

	/** `left & right`, as `Int`s. */
	public static function bitAnd(left:Dynamic, right:Dynamic):Int
		return integer(left) & integer(right);

	/** `left | right`, as `Int`s. */
	public static function bitOr(left:Dynamic, right:Dynamic):Int
		return integer(left) | integer(right);

	/** `left ^ right`, as `Int`s. */
	public static function bitXor(left:Dynamic, right:Dynamic):Int
		return integer(left) ^ integer(right);

	/** `left << right`, as `Int`s. */
	public static function shiftLeft(left:Dynamic, right:Dynamic):Int
		return integer(left) << integer(right);

	/** `left >> right`, as `Int`s, keeping the sign. */
	public static function shiftRight(left:Dynamic, right:Dynamic):Int
		return integer(left) >> integer(right);

	/** `left >>> right`, as `Int`s, filling with zeros. */
	public static function unsignedShiftRight(left:Dynamic, right:Dynamic):Int
		return integer(left) >>> integer(right);

	/** What `Reflect.compare` returns for values that do not order: NaN, or kinds that cannot be compared. */
	static inline var UNORDERED = 0xAABBCCDD;

	/** `left < right`; values that do not order compare false, as for the typed operators. */
	public static function less(left:Dynamic, right:Dynamic):Bool {
		var order = Reflect.compare(left, right);
		return order != UNORDERED && order < 0;
	}

	/** `left <= right`; values that do not order compare false. */
	public static function lessEqual(left:Dynamic, right:Dynamic):Bool {
		var order = Reflect.compare(left, right);
		return order != UNORDERED && order <= 0;
	}

	/**
		`value[index]` on a Dynamic value, as Haxe reads it on HashLink: the element of the array `value` holds, or null past its
		end (a negative index fails, as a typed read does). A null value is a null access; any other value than an array fails
		as the cast to an array does.
	**/
	public static function index(value:Dynamic, index:Int):Dynamic {
		if (value == null)
			throw new std.RuntimeError(NullAccess, "Null access");
		var array:Array<Dynamic> = cast value;
		return index >= array.length ? null : array[index];
	}

	/**
		`value[index] = element` on a Dynamic value: stored in the array `value` holds, at an index inside it, as a typed write
		needs; any other index fails and leaves the array as it was.
	**/
	public static function setIndex(value:Dynamic, index:Int, element:Dynamic):Void {
		if (value == null)
			throw new std.RuntimeError(NullAccess, "Null access");
		var array:Array<Dynamic> = cast value;
		array[index] = element;
	}

	static function bothInts(left:Dynamic, right:Dynamic):Bool
		return (left is Int) && (right is Int);

	/** A boxed Int, Int64, UInt64 or Float as a Float. */
	static function number(value:Dynamic):Float {
		if (value is Int) {
			var integer:Int = value;
			return integer;
		}
		if (value is std.Int64.BuiltinInt64) {
			var wide:Int64 = value;
			return wide.toFloat();
		}
		if (value is UInt64) {
			// A cast converts a UInt64 to a Float as unsigned, which no implicit conversion does: it can round.
			var unsigned:UInt64 = value, number:Float = cast unsigned;
			return number;
		}
		if (value is Float) {
			var float:Float = value;
			return float;
		}
		throw new std.RuntimeError(InvalidCast, "Arithmetic on a Dynamic value that is not a number");
	}

	/** A boxed Int, the low 32 bits of a boxed Int64 or UInt64, or a Float truncated to an Int. */
	static function integer(value:Dynamic):Int {
		if (value is Int) {
			var integer:Int = value;
			return integer;
		}
		// A UInt64's box reads as the Int64 of its bits.
		if ((value is std.Int64.BuiltinInt64) || (value is UInt64)) {
			var wide:Int64 = value;
			return wide.toInt();
		}
		return Std.int(number(value));
	}
}
