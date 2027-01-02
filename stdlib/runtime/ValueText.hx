package runtime;

/*
 * Values as text, where the static type does not say how: string interpolation and `+` on a Float or a Dynamic value call
 * `ValueText.of` (`StringConversion`), and a map's `toString` formats its entries with `ValueText.ofEntries`.
 */

/**
 * `value` as text: a string itself, `"null"` for null, a number as Haxe prints it, an object through its `toString` when
 * it has one.
 */
function of(value:Dynamic):String
	return __std_string(value);

/**
 * The UInt64 whose 64 bits are `value`, in decimal. One at or above 2^63, a negative Int64, prints as its tenth, an unsigned
 * division as a signed one, and its last digit.
 */
function ofUnsigned(value:Int64):String {
	if (value >= 0)
		return '$value';
	var tenth = (value >>> 1) / 5;
	return '$tenth${value - tenth * 10}';
}

/** A Null<UInt64> in decimal, as `ofUnsigned` prints one, or `"null"`. */
function ofNullableUnsigned(value:Null<Int64>):String
	return value == null ? "null" : ofUnsigned(value);

/** A Null<Int> in decimal, or `"null"`. */
function ofNullableInt(value:Null<Int>):String
	return value == null ? "null" : '$value';

/** A Null<Int64> in decimal, or `"null"`. */
function ofNullableInt64(value:Null<Int64>):String
	return value == null ? "null" : '$value';

/** A Null<Float> as text, or `"null"`. */
function ofNullableFloat(value:Null<Float>):String
	return value == null ? "null" : '$value';

/** A Null<Bool> as `"true"`, `"false"`, or `"null"`. */
function ofNullableBool(value:Null<Bool>):String
	return value == null ? "null" : (value ? "true" : "false");

/**
 * Entries as a map prints them, `[key => value, ...]`, from its keys and its values in the same order. Both are read before
 * any is converted, since an entry's `toString` can change the map.
 */
function ofEntries<K, V>(keys:Iterator<K>, values:Iterator<V>):String {
	var output = new std.text.StringBuilder();
	output.append("[");
	var first = true;
	while (keys.hasNext()) {
		if (!first)
			output.append(", ");
		first = false;
		output.append('${keys.next()}');
		output.append(" => ");
		output.append('${values.next()}');
	}
	output.append("]");
	return output.toString();
}

#if wasm
/** An array as Haxe's `Array.toString` prints it, and as HashLink does: `[a,b]`. The runtime's `__std_string` calls it. */
function ofArray(values:Array<Dynamic>):String {
	var output = new std.text.StringBuilder();
	output.append("[");
	for (index in 0...values.length) {
		if (index > 0)
			output.append(",");
		output.append(of(values[index]));
	}
	output.append("]");
	return output.toString();
}
#end
