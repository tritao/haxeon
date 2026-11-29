#include "runtime.h"

HL_PRIM int64_t HL_NAME(__int64_parse)(vstring *value) {
	if (value == NULL)
		hl_error("Cannot parse a null Int64 string");
	char *text = realtime_utf8_copy(value), *end = NULL;
	errno = 0;
	long long parsed = strtoll(text, &end, 10);
	bool valid = errno != ERANGE && end != text && *end == 0;
	free(text);
	if (!valid)
		hl_error("Invalid Int64 string");
	return (int64_t)parsed;
}
DEFINE_PRIM(_I64,__int64_parse,_STRING);

HL_PRIM vstring *HL_NAME(__int64_to_string)(int64_t value) {
	char text[32];
	snprintf(text, sizeof(text), "%lld", (long long)value);
	return realtime_string_from_utf8(text);
}
DEFINE_PRIM(_STRING,__int64_to_string,_I64);

HL_PRIM double HL_NAME(__int64_to_float)(int64_t value) { return (double)value; }
DEFINE_PRIM(_F64,__int64_to_float,_I64);

HL_PRIM int64_t HL_NAME(__f64_to_i64_bits)(double value) {
	int64_t bits;
	memcpy(&bits, &value, sizeof(bits));
	return bits;
}
DEFINE_PRIM(_I64,__f64_to_i64_bits,_F64);

HL_PRIM double HL_NAME(__i64_to_f64_bits)(int64_t bits) {
	double value;
	memcpy(&value, &bits, sizeof(value));
	return value;
}
DEFINE_PRIM(_F64,__i64_to_f64_bits,_I64);

/* The bits of `value` rounded to a 32-bit float, for callers whose floats are all doubles. */
HL_PRIM int HL_NAME(__float_to_f32_bits)(double value) {
	float single = (float)value;
	int bits;
	memcpy(&bits, &single, sizeof(bits));
	return bits;
}
DEFINE_PRIM(_I32,__float_to_f32_bits,_F64);

/* The 32-bit float whose bits are `bits`, as a double. */
HL_PRIM double HL_NAME(__f32_bits_to_float)(int bits) {
	float single;
	memcpy(&single, &bits, sizeof(single));
	return (double)single;
}
DEFINE_PRIM(_F64,__f32_bits_to_float,_I32);

HL_PRIM int HL_NAME(__f32_to_i32_bits)(float value) {
	int bits;
	memcpy(&bits, &value, sizeof(bits));
	return bits;
}
DEFINE_PRIM(_I32,__f32_to_i32_bits,_F32);

HL_PRIM float HL_NAME(__i32_to_f32_bits)(int bits) {
	float value;
	memcpy(&value, &bits, sizeof(value));
	return value;
}
DEFINE_PRIM(_F32,__i32_to_f32_bits,_I32);

HL_PRIM int64_t HL_NAME(__int64_of_int)(int value) { return (int64_t)value; }
DEFINE_PRIM(_I64,__int64_of_int,_I32);
HL_PRIM int64_t HL_NAME(__int64_from_float)(double value) { return float_to_int64(value); }
DEFINE_PRIM(_I64,__int64_from_float,_F64);
HL_PRIM int64_t HL_NAME(__int64_make)(int high, int low) { return (int64_t)(((uint64_t)(uint32_t)high << 32) | (uint32_t)low); }
DEFINE_PRIM(_I64,__int64_make,_I32 _I32);
HL_PRIM int HL_NAME(__int64_to_int)(int64_t value) { return (int)value; }
DEFINE_PRIM(_I32,__int64_to_int,_I64);
HL_PRIM int64_t HL_NAME(__int64_add)(int64_t left, int64_t right) { return left + right; }
DEFINE_PRIM(_I64,__int64_add,_I64 _I64);
HL_PRIM int64_t HL_NAME(__int64_sub)(int64_t left, int64_t right) { return left - right; }
DEFINE_PRIM(_I64,__int64_sub,_I64 _I64);
HL_PRIM int64_t HL_NAME(__int64_neg)(int64_t value) { return (int64_t)(0 - (uint64_t)value); }
DEFINE_PRIM(_I64,__int64_neg,_I64);
HL_PRIM int64_t HL_NAME(__int64_mul)(int64_t left, int64_t right) { return (int64_t)((uint64_t)left * (uint64_t)right); }
DEFINE_PRIM(_I64,__int64_mul,_I64 _I64);
/* Truncating division, as Haxe's Int64.div: the minimum divided by -1 wraps to the minimum; dividing by zero is an error. */
HL_PRIM int64_t HL_NAME(__int64_div)(int64_t left, int64_t right) {
	if( right == 0 ) hl_error("Division by zero");
	return right == -1 ? (int64_t)(0 - (uint64_t)left) : left / right;
}
DEFINE_PRIM(_I64,__int64_div,_I64 _I64);
/* The remainder of that division, with the dividend's sign. */
HL_PRIM int64_t HL_NAME(__int64_mod)(int64_t left, int64_t right) {
	if( right == 0 ) hl_error("Division by zero");
	return right == -1 ? 0 : left % right;
}
DEFINE_PRIM(_I64,__int64_mod,_I64 _I64);
HL_PRIM int64_t HL_NAME(__int64_and)(int64_t left, int64_t right) { return left & right; }
DEFINE_PRIM(_I64,__int64_and,_I64 _I64);
HL_PRIM int64_t HL_NAME(__int64_or)(int64_t left, int64_t right) { return left | right; }
DEFINE_PRIM(_I64,__int64_or,_I64 _I64);
HL_PRIM int64_t HL_NAME(__int64_xor)(int64_t left, int64_t right) { return left ^ right; }
DEFINE_PRIM(_I64,__int64_xor,_I64 _I64);
HL_PRIM int64_t HL_NAME(__int64_shl)(int64_t value, int shift) {
	return shift < 0 || shift >= 64 ? 0 : (int64_t)((uint64_t)value << shift);
}
DEFINE_PRIM(_I64,__int64_shl,_I64 _I32);
HL_PRIM int64_t HL_NAME(__int64_shr)(int64_t value, int shift) {
	if (shift < 0 || shift >= 64)
		return value < 0 ? -1 : 0;
	if (shift == 0)
		return value;
	uint64_t shifted = (uint64_t)value >> shift;
	if (value < 0)
		shifted |= UINT64_MAX << (64 - shift);
	return (int64_t)shifted;
}
DEFINE_PRIM(_I64,__int64_shr,_I64 _I32);
HL_PRIM int64_t HL_NAME(__int64_ushr)(int64_t value, int shift) {
	return shift < 0 || shift >= 64 ? 0 : (int64_t)((uint64_t)value >> shift);
}
DEFINE_PRIM(_I64,__int64_ushr,_I64 _I32);
HL_PRIM int HL_NAME(__int64_compare)(int64_t left, int64_t right) { return left < right ? -1 : left > right ? 1 : 0; }
DEFINE_PRIM(_I32,__int64_compare,_I64 _I64);
HL_PRIM int HL_NAME(__int64_unsigned_compare)(int64_t left, int64_t right) {
	uint64_t unsigned_left = (uint64_t)left, unsigned_right = (uint64_t)right;
	return unsigned_left < unsigned_right ? -1 : unsigned_left > unsigned_right ? 1 : 0;
}
DEFINE_PRIM(_I32,__int64_unsigned_compare,_I64 _I64);
