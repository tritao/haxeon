/*
 * C functions of every scalar call shape, which a program calls directly (tests/integration/test-direct-c-calls.sh). Narrow
 * results are computed in a full register first, so a caller that does not convert them reads the wrong value.
 */
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#if defined(_WIN32)
#include <windows.h>
#else
#include <dlfcn.h>
#endif

#if defined(_WIN32)
#define FIXTURE_EXPORT __declspec(dllexport)
#else
#define FIXTURE_EXPORT __attribute__((visibility("default")))
#endif

/* Opaque to the optimizer, so the narrow results below leave their upper register bits set. */
static volatile int64_t fixture_noise = 0x5A5A5A5A5A5A5A00;

FIXTURE_EXPORT int32_t direct_counter = 0;

FIXTURE_EXPORT void direct_touch(void) {
	direct_counter++;
}

FIXTURE_EXPORT int8_t direct_i8(int8_t value) {
	return (int8_t)(value - 1);
}

FIXTURE_EXPORT uint8_t direct_u8(uint8_t value) {
	return (uint8_t)(value + 1);
}

FIXTURE_EXPORT int16_t direct_i16(int16_t value) {
	return (int16_t)(value - 1);
}

FIXTURE_EXPORT uint16_t direct_u16(uint16_t value) {
	return (uint16_t)(value + 1);
}

/* A narrow result read from a full register: its upper bits are the noise above. */
FIXTURE_EXPORT int8_t direct_i8_noisy(void) {
	return (int8_t)(fixture_noise | 0x7F);
}

FIXTURE_EXPORT uint16_t direct_u16_noisy(void) {
	return (uint16_t)(fixture_noise | 0xFFFF);
}

/* Narrow arguments: the callee sees only the C value, whatever the caller held. */
FIXTURE_EXPORT int32_t direct_widen(int8_t a, uint8_t b, int16_t c, uint16_t d) {
	return (int32_t)a * 1000000 + (int32_t)b * 10000 + (int32_t)c * 10 + (int32_t)d;
}

FIXTURE_EXPORT int32_t direct_i32(int32_t left, int32_t right) {
	return left - right;
}

FIXTURE_EXPORT uint32_t direct_u32(uint32_t value) {
	return value * 2u;
}

FIXTURE_EXPORT int64_t direct_i64(int64_t value) {
	return value * 3;
}

FIXTURE_EXPORT uint64_t direct_u64(uint64_t value) {
	return value + 1u;
}

FIXTURE_EXPORT float direct_f32(float value) {
	return value * 0.5f;
}

FIXTURE_EXPORT double direct_f64(double left, double right) {
	return left / right;
}

FIXTURE_EXPORT uint32_t direct_bool(uint32_t value) {
	return value ? 0u : 7u;
}

/* Every argument register class at once, and some on the stack: sixteen arguments, the most a call takes. */
FIXTURE_EXPORT double direct_mixed(int32_t a, double b, int64_t c, float d, int8_t e, double f, uint16_t g, float h, int32_t i,
	double j, int32_t k, double l, int32_t m, double n, int32_t o, double p) {
	return a + b + (double)c + d + e + f + g + h + i + j + k + l + m + n + o + p;
}

/*
 * Called through a function value, a closure of the C function, as an address that arrives at run time is: past the argument
 * registers of each class, on x86-64 and AArch64.
 */
FIXTURE_EXPORT double direct_spill_integers(int32_t a, int32_t b, int32_t c, int32_t d, int32_t e, int32_t f, int32_t g, int32_t h,
	int32_t i, double j, double k, double l, double m, double n, double o, double p) {
	return a + 2 * b + 3 * c + 4 * d + 5 * e + 6 * f + 7 * g + 8 * h + 9 * i + j + k + l + m + n + o + 0.5 * p;
}

FIXTURE_EXPORT double direct_spill_floats(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, double g, double h,
	double i, double j, double k, double l, double m, double n, double o, double p) {
	return (double)(a + b + c + d + e + f) + g + 2 * h + 3 * i + 4 * j + 5 * k + 6 * l + 7 * m + 8 * n + 9 * o + 10 * p;
}

/* A record by pointer, as a Bytes object's data: read, null read as -1, and written in place. */
typedef struct direct_pair {
	int32_t left;
	int32_t right;
} direct_pair;

FIXTURE_EXPORT int32_t direct_pair_difference(const direct_pair *pair) {
	return pair == NULL ? -1 : pair->left - pair->right;
}

FIXTURE_EXPORT void direct_pair_swap(direct_pair *pair) {
	int32_t left = pair->left;
	pair->left = pair->right;
	pair->right = left;
}

/* A span of bytes and its length. */
FIXTURE_EXPORT uint32_t direct_span_sum(const uint8_t *data, uint32_t length) {
	uint32_t sum = 0;
	for (uint32_t index = 0; index < length; index++)
		sum += data[index];
	return sum;
}

/*
 * Whether the calling thread is in the GC's blocking mode, as the VM that runs the program says: 1 or 0, or -1 when the program
 * does not export `hl_is_blocking`. A plain call is made in blocking mode; a @nonBlocking one's is not.
 */
FIXTURE_EXPORT int32_t direct_blocking(void) {
	typedef bool (*is_blocking_fn)(void);
#if defined(_WIN32)
	is_blocking_fn is_blocking = (is_blocking_fn)GetProcAddress(GetModuleHandleA(NULL), "hl_is_blocking");
#else
	is_blocking_fn is_blocking = (is_blocking_fn)dlsym(RTLD_DEFAULT, "hl_is_blocking");
#endif
	return is_blocking == NULL ? -1 : is_blocking() ? 1 : 0;
}
