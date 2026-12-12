#include "runtime.h"

HL_PRIM bool HL_NAME(__math_is_nan)( double value ) {
	return isnan(value);
}
DEFINE_PRIM(_BOOL,__math_is_nan,_F64);

HL_PRIM bool HL_NAME(__math_is_finite)(double value) {
	return isfinite(value);
}
DEFINE_PRIM(_BOOL,__math_is_finite,_F64);

HL_PRIM double HL_NAME(__math_pow)(double value, double exponent) {
	return pow(value, exponent);
}
DEFINE_PRIM(_F64,__math_pow,_F64 _F64);

HL_PRIM double HL_NAME(__math_cos)(double value) {
	return cos(value);
}
DEFINE_PRIM(_F64,__math_cos,_F64);

HL_PRIM double HL_NAME(__math_sin)(double value) {
	return sin(value);
}
DEFINE_PRIM(_F64,__math_sin,_F64);

HL_PRIM double HL_NAME(__math_tan)(double value) {
	return tan(value);
}
DEFINE_PRIM(_F64,__math_tan,_F64);

HL_PRIM double HL_NAME(__math_sqrt)(double value) {
	return sqrt(value);
}
DEFINE_PRIM(_F64,__math_sqrt,_F64);

// Used by the HL host only through the Wasm-shaped natives; Math.abs/min/max are inlined there but the declarations
// are still imported, so the library must define them. NaN in either operand gives NaN and -0.0 is below 0.0.
HL_PRIM double HL_NAME(__math_abs)(double value) {
	return fabs(value);
}
DEFINE_PRIM(_F64,__math_abs,_F64);

HL_PRIM double HL_NAME(__math_min)(double left, double right) {
	if (left != left || right != right)
		return NAN;
	return left < right ? left : (right < left ? right : (signbit(left) ? left : right));
}
DEFINE_PRIM(_F64,__math_min,_F64 _F64);

HL_PRIM double HL_NAME(__math_max)(double left, double right) {
	if (left != left || right != right)
		return NAN;
	return left > right ? left : (right > left ? right : (signbit(left) ? right : left));
}
DEFINE_PRIM(_F64,__math_max,_F64 _F64);

HL_PRIM double HL_NAME(__math_atan2)(double y, double x) {
	return atan2(y, x);
}
DEFINE_PRIM(_F64,__math_atan2,_F64 _F64);

HL_PRIM double HL_NAME(__math_exp)(double value) {
	return exp(value);
}
DEFINE_PRIM(_F64,__math_exp,_F64);

HL_PRIM double HL_NAME(__math_log)(double value) {
	return log(value);
}
DEFINE_PRIM(_F64,__math_log,_F64);

HL_PRIM double HL_NAME(__math_fmod)(double value, double modulus) {
	// Whole numbers below 2^53 are exact in int64, and an integer remainder is much cheaper than the general fmod.
	// Zero and negatives (which carry a sign) take the general path.
	if (value >= 1.0 && value < 9007199254740992.0 && modulus >= 1.0 && modulus < 9007199254740992.0) {
		int64_t a = (int64_t)value;
		int64_t b = (int64_t)modulus;
		if ((double)a == value && (double)b == modulus) {
			// 32-bit division is several times cheaper than 64-bit on most cores.
			if (((a | b) >> 32) == 0)
				return (double)((uint32_t)a % (uint32_t)b);
			return (double)(a % b);
		}
	}
	return fmod(value, modulus);
}
DEFINE_PRIM(_F64,__math_fmod,_F64 _F64);

HL_PRIM int HL_NAME(__math_round)(double value) {
	return (int)floor(value + 0.5);
}
DEFINE_PRIM(_I32,__math_round,_F64);

HL_PRIM int HL_NAME(__math_ceil)(double value) {
	return (int)ceil(value);
}
DEFINE_PRIM(_I32,__math_ceil,_F64);

HL_PRIM int HL_NAME(__math_floor)(double value) {
	return (int)floor(value);
}
DEFINE_PRIM(_I32,__math_floor,_F64);



typedef struct { double milliseconds; } realtime_date;
extern double hl_sys_time( void );

HL_PRIM realtime_date *HL_NAME(__date_now)( void ) {
	realtime_date *date = (realtime_date *)hl_gc_alloc_raw(sizeof(realtime_date));
	date->milliseconds = hl_sys_time() * 1000.0;
	return date;
}
DEFINE_PRIM(_ABSTRACT(realtime_date),__date_now,_NO_ARG);

HL_PRIM double HL_NAME(__date_get_time)( realtime_date *date ) { return date->milliseconds; }
DEFINE_PRIM(_F64,__date_get_time,_ABSTRACT(realtime_date));

HL_PRIM realtime_date *HL_NAME(__date_from_time)( double milliseconds ) {
	realtime_date *date = (realtime_date *)hl_gc_alloc_noptr(sizeof(realtime_date));
	date->milliseconds = milliseconds;
	return date;
}
DEFINE_PRIM(_ABSTRACT(realtime_date),__date_from_time,_F64);

/* The calendar fields of `date`, in local time or UTC. */
static struct tm realtime_date_parts( realtime_date *date, bool utc ) {
	time_t seconds = (time_t)floor(date->milliseconds / 1000.0);
	struct tm parts;
	memset(&parts, 0, sizeof(parts));
#ifdef HL_WIN
	if( utc ) gmtime_s(&parts, &seconds); else localtime_s(&parts, &seconds);
#else
	if( utc ) gmtime_r(&seconds, &parts); else localtime_r(&seconds, &parts);
#endif
	return parts;
}

#define REALTIME_DATE_FIELD(name, utc, value) \
	HL_PRIM int HL_NAME(name)( realtime_date *date ) { struct tm parts = realtime_date_parts(date, utc); return value; }
REALTIME_DATE_FIELD(__date_get_full_year, false, parts.tm_year + 1900)
REALTIME_DATE_FIELD(__date_get_month, false, parts.tm_mon)
REALTIME_DATE_FIELD(__date_get_date, false, parts.tm_mday)
REALTIME_DATE_FIELD(__date_get_day, false, parts.tm_wday)
REALTIME_DATE_FIELD(__date_get_hours, false, parts.tm_hour)
REALTIME_DATE_FIELD(__date_get_minutes, false, parts.tm_min)
REALTIME_DATE_FIELD(__date_get_seconds, false, parts.tm_sec)
REALTIME_DATE_FIELD(__date_get_utc_full_year, true, parts.tm_year + 1900)
REALTIME_DATE_FIELD(__date_get_utc_month, true, parts.tm_mon)
REALTIME_DATE_FIELD(__date_get_utc_date, true, parts.tm_mday)
REALTIME_DATE_FIELD(__date_get_utc_day, true, parts.tm_wday)
REALTIME_DATE_FIELD(__date_get_utc_hours, true, parts.tm_hour)
REALTIME_DATE_FIELD(__date_get_utc_minutes, true, parts.tm_min)
REALTIME_DATE_FIELD(__date_get_utc_seconds, true, parts.tm_sec)

/* The local time `year`-`month`-`day` `hour`:`minute`:`second` (month from 0), as Haxe's new Date. */
HL_PRIM realtime_date *HL_NAME(__date_new)( int year, int month, int day, int hour, int minute, int second ) {
	struct tm parts;
	memset(&parts, 0, sizeof(parts));
	parts.tm_year = year - 1900;
	parts.tm_mon = month;
	parts.tm_mday = day;
	parts.tm_hour = hour;
	parts.tm_min = minute;
	parts.tm_sec = second;
	parts.tm_isdst = -1;
	return HL_NAME(__date_from_time)((double)mktime(&parts) * 1000.0);
}
DEFINE_PRIM(_ABSTRACT(realtime_date),__date_new,_I32 _I32 _I32 _I32 _I32 _I32);


/* "YYYY-MM-DD HH:MM:SS" in local time, as Haxe's Date.toString. */
HL_PRIM vstring *HL_NAME(__date_to_string)( realtime_date *date ) {
	struct tm parts = realtime_date_parts(date, false);
	char text[32];
	strftime(text, sizeof(text), "%Y-%m-%d %H:%M:%S", &parts);
	return realtime_string_from_utf8(text);
}
DEFINE_PRIM(_STRING,__date_to_string,_ABSTRACT(realtime_date));

/* An `Unreachable` IR terminator on HashLink: not an exception, so no Haxe code can catch it. */
HL_PRIM void HL_NAME(__unreachable)( void ) {
	hl_fatal("unreachable: control reached a method of a class that has no instance");
}
DEFINE_PRIM(_VOID,__unreachable,_NO_ARG);

DEFINE_PRIM(_I32,__date_get_full_year,_ABSTRACT(realtime_date));
DEFINE_PRIM(_I32,__date_get_utc_full_year,_ABSTRACT(realtime_date));
DEFINE_PRIM(_I32,__date_get_month,_ABSTRACT(realtime_date));
DEFINE_PRIM(_I32,__date_get_utc_month,_ABSTRACT(realtime_date));
DEFINE_PRIM(_I32,__date_get_date,_ABSTRACT(realtime_date));
DEFINE_PRIM(_I32,__date_get_utc_date,_ABSTRACT(realtime_date));
DEFINE_PRIM(_I32,__date_get_day,_ABSTRACT(realtime_date));
DEFINE_PRIM(_I32,__date_get_utc_day,_ABSTRACT(realtime_date));
DEFINE_PRIM(_I32,__date_get_hours,_ABSTRACT(realtime_date));
DEFINE_PRIM(_I32,__date_get_utc_hours,_ABSTRACT(realtime_date));
DEFINE_PRIM(_I32,__date_get_minutes,_ABSTRACT(realtime_date));
DEFINE_PRIM(_I32,__date_get_utc_minutes,_ABSTRACT(realtime_date));
DEFINE_PRIM(_I32,__date_get_seconds,_ABSTRACT(realtime_date));
DEFINE_PRIM(_I32,__date_get_utc_seconds,_ABSTRACT(realtime_date));

/* The program's `std.RuntimeError.raise` (ADR 0033), which every failed runtime check throws through once installed. */
static vclosure *runtime_error_raise = NULL;

static void runtime_error_throw( int kind, vdynamic *message ) {
	vclosure *raise = runtime_error_raise;
	if( raise == NULL ) return;
	vdynamic *arguments[2];
	arguments[0] = hl_make_dyn(&kind,&hlt_i32);
	arguments[1] = (vdynamic *)realtime_string_of_ustr(message == NULL ? NULL : (const uchar *)message->v.ptr);
	hl_dyn_call(raise,arguments,2);
}

HL_PRIM void HL_NAME(__runtime_error_install)( vclosure *raise ) {
	if( runtime_error_raise == NULL ) hl_add_root(&runtime_error_raise);
	runtime_error_raise = raise;
	hl_set_error_thrower(runtime_error_throw);
}
DEFINE_PRIM(_VOID,__runtime_error_install,_FUN(_VOID,_I32 _STRING));

/* A failed check the compiled code makes itself (a checked cast, a structure accessor's null check): the same throw as the
 * runtime's own checks (IrRuntimeFailure). */
HL_PRIM void HL_NAME(__runtime_fail)( int kind, vstring *message ) {
	// The message as every other failure gives it: its characters boxed as bytes, which the thrower reads.
	vdynamic *box = NULL;
	if( message != NULL ) {
		box = hl_alloc_dynamic(&hlt_bytes);
		box->v.ptr = (vbyte *)realtime_string_ustr(message);
	}
	hl_throw_error(kind, box);
}
DEFINE_PRIM(_VOID,__runtime_fail,_I32 _STRING);
