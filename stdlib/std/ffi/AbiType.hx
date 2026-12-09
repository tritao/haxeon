package std.ffi;

/** The C type of an argument or result of a `Function`: a scalar of a width, or a pointer. */
enum abstract AbiType(Int) to Int {
	/** No value: the result of a function that returns nothing. */
	var Void = 0;

	/** `int8_t`. */
	var I8 = 1;

	/** `uint8_t`. */
	var U8 = 2;

	/** `int16_t`. */
	var I16 = 3;

	/** `uint16_t`. */
	var U16 = 4;

	/** `int32_t`. */
	var I32 = 5;

	/** `uint32_t`. */
	var U32 = 6;

	/** `int64_t`. */
	var I64 = 7;

	/** `uint64_t`. */
	var U64 = 8;

	/** `float`. */
	var F32 = 9;

	/** `double`. */
	var F64 = 10;

	/** Any pointer. */
	var Pointer = 11;
}
