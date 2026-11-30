package std.time;

/** Why a date or a time is not one (`DateTime.of`, `DateTime.parseIso`). */
enum DateError {
	/** The character at `position` cannot be where it is in an ISO 8601 date and time. */
	Invalid(position:Int);

	/** The value of `field` (`"month"`, `"day"`, `"hour"`, ...) is outside its range, as a 31st of April is. */
	OutOfRange(field:String);
}
