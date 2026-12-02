package std.time;

import std.text.TextIndex;

/** Why a date or a time is not one (`DateTime.of`, `DateTime.parseIso`). */
enum DateError {
	/** The character at `at`, an index into the text read, cannot be where it is in an ISO 8601 date and time. */
	Invalid(at:TextIndex);

	/** The value of `field` (`"month"`, `"day"`, `"hour"`, ...) is outside its range, as a 31st of April is. */
	OutOfRange(field:String);
}
