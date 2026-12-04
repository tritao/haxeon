#include <hl.h>
#include <float.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* The runtime's float text (vendor/hashlink/src/std/float_text.c) against the C library, whose strtod and printf("%.*e")
   are correctly rounded on the platforms CI runs: parsing must give strtod's double for every input, and formatting must
   give text that reads back as the value, in the fewest digits, the nearest of them. */

extern int hl_format_float( uchar *output, double value, int single );
extern double hl_parse_double( const uchar *text, int length, int *consumed );

static unsigned long long state = 0x9e3779b97f4a7c15ull;
static long failures = 0;

static unsigned long long next( void ) {
	state ^= state << 13;
	state ^= state >> 7;
	state ^= state << 17;
	return state;
}

static int fail( void ) {
	return failures++ < 20;
}

static void check_parse( const char *text ) {
	uchar units[2048];
	int length = (int)strlen(text), consumed, index;
	char *end;
	double expected = strtod(text,&end), actual;
	for( index = 0; index < length; index++ ) units[index] = (uchar)(unsigned char)text[index];
	actual = hl_parse_double(units,length,&consumed);
	if( consumed != (int)(end - text) || (memcmp(&expected,&actual,sizeof(double)) != 0 && !(isnan(expected) && isnan(actual))) ) {
		if( fail() ) printf("FAIL parse \"%.80s\": %.17g (%d characters), strtod %.17g (%d)\n",text,actual,consumed,expected,(int)(end - text));
	}
}

/* The significant digits of printf's correctly rounded `digits`-digit form of `value`, or 0 when `digits` is below 1. */
static int rounded_digits( char *output, double value, int digits ) {
	char text[64];
	int count = 0, index;
	if( digits < 1 ) return 0;
	snprintf(text,sizeof(text),"%.*e",digits - 1,value);
	for( index = 0; text[index] && text[index] != 'e'; index++ )
		if( text[index] >= '0' && text[index] <= '9' ) output[count++] = text[index];
	output[count] = 0;
	return count;
}

static int reads_back( double value, int digits, int single ) {
	char text[64];
	snprintf(text,sizeof(text),"%.*e",digits - 1,value);
	return single ? strtof(text,NULL) == (float)value : strtod(text,NULL) == value;
}

static void check_format( double value, int single ) {
	uchar units[40];
	char text[40], digits[32], nearest[32];
	int length = hl_format_float(units,value,single), index, count = 0, leading = 1;
	double back;
	if( !isfinite(value) || value == 0 ) return;
	for( index = 0; index <= length; index++ ) text[index] = (char)units[index];
	back = single ? strtof(text,NULL) : strtod(text,NULL);
	if( back != value ) {
		if( fail() ) printf("FAIL format %.17g%s: %s reads back as %.17g\n",value,single ? " (float)" : "",text,back);
		return;
	}
	for( index = 0; text[index] && text[index] != 'e'; index++ ) {
		if( text[index] < '0' || text[index] > '9' || (leading && text[index] == '0') ) continue;
		leading = 0;
		digits[count++] = text[index];
	}
	while( count > 1 && digits[count - 1] == '0' ) count--;
	digits[count] = 0;
	/* One digit fewer never reads back; the nearest decimal of this many digits is the one written when it reads back. */
	if( count > 1 && reads_back(value,count - 1,single) ) {
		if( fail() ) printf("FAIL format %.17g%s: %s is not the shortest\n",value,single ? " (float)" : "",text);
		return;
	}
	rounded_digits(nearest,value,count);
	if( reads_back(value,count,single) && strcmp(nearest,digits) != 0 && fail() )
		printf("FAIL format %.17g%s: %s is not the nearest (%s)\n",value,single ? " (float)" : "",text,nearest);
}

static double double_of_bits( unsigned long long bits ) {
	double value;
	memcpy(&value,&bits,sizeof(value));
	return value;
}

int main( int argc, char **argv ) {
	long rounds = argc > 1 ? atol(argv[1]) : 300000, round;
	char text[2048];
	int exponent, index;
	const char *cases[] = {
		"0", "-0", ".5", "5.", ".", "-", "+1", "1e", "1e+", "1e-5x", "inf", "-Infinity", "nan", "NaN", "infx", "1e309",
		"1.7976931348623157e308", "1.7976931348623158e308", "1.7976931348623159e308", "2.2250738585072011e-308",
		"4.9406564584124654e-324", "2.4703282292062327e-324", "2.4703282292062328e-324", "1e-400", "1e-350",
		"123456789012345678901234567890", "9007199254740993", "9007199254740993.0000000000000000000000001",
		".662373054381047242951e-327", "100000000000000000000000000000000000000000000000000e-50", "1e23", "8.533e+68",
		"1e100000", "1e-100000", "1.5e000000000000000000000000000000000000000000000000000000000000000000000000000001",
	};
	for( index = 0; index < (int)(sizeof(cases) / sizeof(*cases)); index++ ) check_parse(cases[index]);
	/* Every power of two, and the doubles beside each binade's ends. */
	for( exponent = 0; exponent < 2047; exponent++ )
		for( index = 0; index < 4; index++ ) {
			unsigned long long fraction = index < 2 ? (unsigned long long)index : (1ull << 52) - (unsigned long long)(index - 1);
			double value = double_of_bits(((unsigned long long)exponent << 52) | fraction);
			check_format(value,0);
			check_format((float)value,1);
		}
	for( round = 0; round < rounds; round++ ) {
		double value = double_of_bits(next());
		float single;
		unsigned int bits = (unsigned int)next();
		memcpy(&single,&bits,sizeof(single));
		check_format(value,0);
		check_format(single,1);
		/* Printed at a random precision, then random digits with a random exponent, sometimes very many. */
		if( isfinite(value) ) {
			snprintf(text,sizeof(text),"%.*g",(int)(1 + next() % 25),value);
			check_parse(text);
		}
		{
			int digits = 1 + (int)(next() % (round % 100 == 0 ? 900 : 40)), point = (int)(next() % (unsigned)(digits + 1)), at = 0;
			if( next() & 1 ) text[at++] = '-';
			for( index = 0; index < digits; index++ ) {
				if( index == point ) text[at++] = '.';
				text[at++] = (char)('0' + next() % 10);
			}
			if( next() & 1 ) at += snprintf(text + at,sizeof(text) - at,"e%d",(int)(next() % 700) - 360);
			text[at] = 0;
			check_parse(text);
		}
#if LDBL_MANT_DIG >= 64
		/* The exact halfway point between two doubles, and a hair either side of it. */
		if( round % 10 == 0 ) {
			double low = fabs(double_of_bits(next() & 0x7fefffffffffffffull)), high = nextafter(low,INFINITY);
			long double halfway = ((long double)low + (long double)high) / 2;
			char *e;
			size_t mantissa;
			snprintf(text,sizeof(text),"%.900Le",halfway);
			e = strchr(text,'e');
			{
				char power[16], *last = e - 1;
				strcpy(power,e);
				while( *last == '0' ) last--;
				last[1] = 0;
				mantissa = strlen(text);
				strcat(text,power);
				check_parse(text);
				memmove(text + mantissa + 1,text + mantissa,strlen(power) + 1);
				text[mantissa] = '1';
				check_parse(text);
				if( text[mantissa - 1] >= '1' ) {
					text[mantissa - 1]--;
					text[mantissa] = '9';
					check_parse(text);
				}
			}
		}
#endif
	}
	if( failures ) {
		printf("%ld failures\n",failures);
		return 1;
	}
	printf("float text: %ld rounds agree with the C library\n",rounds);
	return 0;
}
