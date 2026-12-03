package std.json;

/** What `JsonReader.next` reads: a value, the start or end of an array or object, a field's name, or the end. */
enum JsonToken {
	/** `null`. */
	Null;

	/** `true` or `false`. */
	Bool(value:Bool);

	/** A number written without a fraction or exponent, within the `Int64` range. */
	Integer(value:Int64);

	/** Any other number: one with a fraction or exponent, or an integer beyond the `Int64` range, to the nearest `Float`. */
	Number(value:Float);

	/** A string. */
	Text(value:String);

	/** `[`: the array's items follow, then `ListEnd`. */
	ListStart;

	/** `]`. */
	ListEnd;

	/** `{`: each field follows as its `Name` and its value, then `ObjectEnd`. */
	ObjectStart;

	/** A field's name; its value comes next. */
	Name(name:String);

	/** `}`. */
	ObjectEnd;

	/** The one value has been read and only white space follows it. Every later `next` reads `End` again. */
	End;

	/** The text is not JSON. Every later `next` reads the same `Failed`. */
	Failed(error:JsonError);
}
