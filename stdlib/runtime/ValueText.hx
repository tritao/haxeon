package runtime;

#if wasm
import runtime.FloatText;
#end

/*
 * Values as text, where the static type does not say how: string interpolation and `+` on a Float or a Dynamic value call
 * `ValueText.of` (`StringConversion`), and a map's `toString` formats its entries with `ValueText.ofEntries`.
 */

/**
 * `value` as text: a string itself, `"null"` for null, a number as Haxe prints it, an object through its `toString` when
 * it has one.
 */
function of(value:Dynamic):String {
	#if wasm
	if (value is Float)
		return FloatText.format(cast value);
	if (value is Array)
		return ofArray(cast value);
	#end
	return __std_string(value);
}

/**
 * The UInt64 whose 64 bits are `value`, in decimal. One at or above 2^63, a negative Int64, prints as its tenth, an unsigned
 * division as a signed one, and its last digit.
 */
function ofUnsigned(value:haxe.Int64):String {
	if (value >= 0)
		return haxe.Int64.toStr(value);
	var tenth = (value >>> 1) / 5;
	return haxe.Int64.toStr(tenth) + haxe.Int64.toStr(value - tenth * 10);
}

/** A Null<UInt64> in decimal, as `ofUnsigned` prints one, or `"null"`. */
function ofNullableUnsigned(value:Null<haxe.Int64>):String
	return value == null ? "null" : ofUnsigned(value);

/** An Array<UInt64> as an array prints, each element in decimal as `ofUnsigned` prints it. */
function ofUnsignedArray(values:Array<UInt64>):String {
	var output = new std.text.StringBuilder();
	output.append("[");
	for (index in 0...values.length) {
		if (index > 0)
			output.append(",");
		var bits:haxe.Int64 = cast values[index];
		output.append(ofUnsigned(bits));
	}
	output.append("]");
	return output.toString();
}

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
