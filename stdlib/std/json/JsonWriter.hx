package std.json;

import std.text.StringBuilder;

/**
 * Writes JSON text a token at a time, the counterpart of `JsonReader`: what `Json.print` and the `Json.encode` codecs
 * write with. The caller nests the calls, and each value in an object follows its `name`; the nesting is not checked.
 * Typed records are `std.wire.JsonWire`'s.
 */
class JsonWriter {
	final output = StringBuilder();
	final indent:String;
	final upperCaseEscapes:Bool;

	/** How many arrays and objects are open. */
	var depth = 0;

	/** Whether the next name or value follows one in the same array or object. */
	var separate = false;

	/** Whether a `name` was written and its value comes next. */
	var named = false;

	/**
	 * A writer of compact text, or with each array item and object field on a line of its own, indented by `indent` per
	 * level. With `upperCaseEscapes` the digits of a `\u00xx` escape are written in upper case.
	 */
	public function new(indent:String = "", upperCaseEscapes:Bool = false) {
		this.indent = indent;
		this.upperCaseEscapes = upperCaseEscapes;
	}

	/** The text written so far. */
	public function toString():String
		return output.toString();

	/** Starts an object: each field is a `name`, then its value. */
	public function beginObject():JsonWriter
		return open("{".code);

	/** Ends the innermost object. */
	public function endObject():JsonWriter
		return close("}".code);

	/** Starts an array, whose items are the values up to `endArray`. */
	public function beginArray():JsonWriter
		return open("[".code);

	/** Ends the innermost array. */
	public function endArray():JsonWriter
		return close("]".code);

	/** The name of the next field. */
	public function name(name:String):JsonWriter {
		item();
		output.appendJson(name, upperCaseEscapes);
		output.append(indent.isEmpty() ? ":" : ": ");
		named = true;
		return this;
	}

	/** `value` as a string, or `null`. */
	public function string(value:Null<String>):JsonWriter {
		if (value == null)
			return nil();
		beforeValue();
		output.appendJson(value, upperCaseEscapes);
		return this;
	}

	/** `value` as an integer. */
	public function int(value:Int):JsonWriter
		return int64(value);

	/** `value` as an integer. */
	public function int64(value:Int64):JsonWriter {
		beforeValue();
		output.appendInteger(value);
		return this;
	}

	/** `value` as `'$value'` gives it (a whole one without a fraction), or `null` when it is not finite. */
	public function float(value:Float):JsonWriter {
		if (!value.isFinite())
			return nil();
		beforeValue();
		output.appendNumber(value);
		return this;
	}

	/** `true` or `false`. */
	public function bool(value:Bool):JsonWriter
		return raw(value ? "true" : "false");

	/** `null`. */
	public function nil():JsonWriter
		return raw("null");

	/** `values` as an array of strings, or `null`. */
	public function strings(values:Null<Array<String>>):JsonWriter {
		if (values == null)
			return nil();
		beginArray();
		for (value in values)
			string(value);
		return endArray();
	}

	/** `text`, which is already the JSON of one value, as the next value. */
	public function raw(text:String):JsonWriter {
		beforeValue();
		output.append(text);
		return this;
	}

	function open(bracket:Int):JsonWriter {
		beforeValue();
		output.appendChar(bracket);
		depth++;
		separate = false;
		return this;
	}

	function close(bracket:Int):JsonWriter {
		depth--;
		// An empty array or object stays on its line.
		if (separate)
			line();
		output.appendChar(bracket);
		separate = true;
		return this;
	}

	/** A value that has a `name` is already placed. */
	function beforeValue():Void {
		if (named)
			named = false;
		else
			item();
	}

	/** Separates the next array item or object field from what is before it. */
	function item():Void {
		if (separate)
			output.appendChar(",".code);
		if (depth > 0)
			line();
		separate = true;
	}

	function line():Void {
		if (indent.isEmpty())
			return;
		output.appendChar("\n".code);
		for (_ in 0...depth)
			output.append(indent);
	}
}
