package std.time;

import std.text.TextCursor;
import std.text.TextIndex;
import std.time.Clock;

/**
 * A point in time in UTC with its calendar date and time of day: year, month, day, hour, minute, second, millisecond, on
 * the proleptic Gregorian calendar. It is held as seconds since the Unix epoch, so it orders as those seconds do
 * (`Comparable`) and converts to and from them exactly to the millisecond. Time zones are not part of it: text with an
 * offset is read into UTC.
 */
abstract DateTime(Float) {
	inline function new(seconds:Float)
		this = seconds;

	/** The time `seconds` after the Unix epoch (1970-01-01T00:00:00Z). */
	public static inline function fromUnixSeconds(seconds:Float):DateTime
		return new DateTime(seconds);

	/** The time it is now, by the system's clock. */
	public static inline function now():DateTime
		return new DateTime(Clock.unixTime());

	/**
	 * The time of the date and time of day given in UTC. `OutOfRange` names the first field outside its range: a month from
	 * 1 to 12, a day of the month the month has, an hour to 23, a minute and second to 59, a millisecond to 999.
	 */
	public static function of(year:Int, month:Int, day:Int, hour:Int = 0, minute:Int = 0, second:Int = 0,
			millisecond:Int = 0):Result<DateTime, DateError> {
		if (month < 1 || month > 12)
			return Err(OutOfRange("month"));
		if (day < 1 || day > daysInMonth(year, month))
			return Err(OutOfRange("day"));
		if (hour < 0 || hour > 23)
			return Err(OutOfRange("hour"));
		if (minute < 0 || minute > 59)
			return Err(OutOfRange("minute"));
		if (second < 0 || second > 59)
			return Err(OutOfRange("second"));
		if (millisecond < 0 || millisecond > 999)
			return Err(OutOfRange("millisecond"));
		var days = daysFromCivil(year, month, day);
		return Ok(new DateTime(days * 86400.0 + hour * 3600 + minute * 60 + second + millisecond / 1000));
	}

	/**
	 * The time ISO 8601 text gives: a date `YYYY-MM-DD`, alone (midnight UTC) or followed by `T` and a time `HH:MM`,
	 * `HH:MM:SS` or `HH:MM:SS.fff` (any count of fraction digits, read to the millisecond), then `Z` or an offset `+HH:MM`
	 * or `-HH:MM`, which is taken out to give UTC. A lowercase `t` or `z`, or a space for the `T`, is read as well.
	 */
	public static function parseIso(text:String):Result<DateTime, DateError> {
		var reader = new IsoReader(text);
		var year = reader.digits(4), month = reader.after("-".code, 2), day = reader.after("-".code, 2);
		var dateFailed = reader.failed;
		if (dateFailed != null)
			return Err(Invalid(dateFailed));
		var hour = 0, minute = 0, second = 0, millisecond = 0, offset = 0;
		if (!reader.atEnd()) {
			var separator = reader.peek();
			if (separator != "T".code && separator != "t".code && separator != " ".code)
				return Err(Invalid(reader.index()));
			reader.advance();
			hour = reader.digits(2);
			minute = reader.after(":".code, 2);
			if (reader.failed == null && reader.peek() == ":".code) {
				second = reader.after(":".code, 2);
				if (reader.failed == null && reader.peek() == ".".code) {
					reader.advance();
					millisecond = reader.fraction();
				}
			}
			var timeFailed = reader.failed;
			if (timeFailed != null)
				return Err(Invalid(timeFailed));
			var zone = reader.peek();
			if (zone == "Z".code || zone == "z".code)
				reader.advance();
			else if (zone == "+".code || zone == "-".code) {
				reader.advance();
				var offsetHours = reader.digits(2), offsetMinutes = reader.after(":".code, 2);
				var offsetFailed = reader.failed;
				if (offsetFailed != null)
					return Err(Invalid(offsetFailed));
				if (offsetHours > 23 || offsetMinutes > 59)
					return Err(OutOfRange("offset"));
				offset = (zone == "+".code ? 1 : -1) * (offsetHours * 3600 + offsetMinutes * 60);
			} else
				return Err(Invalid(reader.index()));
		}
		if (!reader.atEnd())
			return Err(Invalid(reader.index()));
		return switch of(year, month, day, hour, minute, second, millisecond) {
			case Ok(local): Ok(new DateTime(local.unixSeconds() - offset));
			case Err(error): Err(error);
		};
	}

	/** The seconds since the Unix epoch, with the milliseconds as a fraction. */
	public inline function unixSeconds():Float
		return this;

	/** The time `seconds` after this one (before it, for a negative count). */
	public inline function after(seconds:Float):DateTime
		return new DateTime(this + seconds);

	/** The seconds from `earlier` to this time: negative when `earlier` is later. */
	public inline function secondsSince(earlier:DateTime):Float
		return this - earlier.unixSeconds();

	/** The year: negative before 1 BC, which is year 0. */
	public function year():Int
		return civil().year;

	/** The month, from 1 (January) to 12. */
	public function month():Int
		return civil().month;

	/** The day of the month, from 1. */
	public function day():Int
		return civil().day;

	/** The hour of the day, from 0 to 23. */
	public function hour():Int
		return (secondOfDay() / 3600).toInt();

	/** The minute of the hour, from 0 to 59. */
	public function minute():Int
		return (secondOfDay() / 60).toInt() % 60;

	/** The second of the minute, from 0 to 59. */
	public function second():Int
		return secondOfDay().toInt() % 60;

	/** The millisecond of the second, from 0 to 999. */
	public function millisecond():Int {
		var ms = milliseconds();
		return (ms - (ms / 1000).floor() * 1000).toInt();
	}

	/** The day of the week, ISO 8601's: 1 for Monday to 7 for Sunday. */
	public function weekday():Int {
		// 1970-01-01 was a Thursday, day 4.
		var days = (milliseconds() / 86400000.0).floor(), index = (days - (days / 7).floor() * 7).toInt();
		return (index + 3) % 7 + 1;
	}

	/**
	 * The time as ISO 8601 text in UTC: `2026-11-30T04:05:06Z`, with `.fff` milliseconds when there are any. A year before
	 * 0000 or after 9999 is written with its sign, as `+10000` or `-0001`.
	 */
	public function toIso():String {
		var ms = milliseconds();
		var totalSeconds = (ms / 1000).floor();
		var date = civilFromDays(((totalSeconds / 86400.0).floor()).toInt());
		var seconds = totalSeconds - (totalSeconds / 86400.0).floor() * 86400.0;
		var text = yearText(date.year) + "-" + pad(date.month, 2) + "-" + pad(date.day,
			2) + "T" + pad((seconds / 3600).toInt(), 2)
			+ ":" + pad((seconds / 60).toInt() % 60, 2) + ":" + pad(seconds.toInt() % 60, 2);
		var millis = (ms - totalSeconds * 1000).toInt();
		return (millis == 0 ? text : text + "." + pad(millis, 3)) + "Z";
	}

	/** The days in `month` (1 to 12) of `year`. */
	public static function daysInMonth(year:Int, month:Int):Int
		return month == 2 ? (isLeapYear(year) ? 29 : 28) : month == 4 || month == 6 || month == 9
			|| month == 11 ? 30 : 31;

	/** Whether `year` has a 29th of February: divisible by 4, but not by 100 unless by 400. */
	public static function isLeapYear(year:Int):Bool
		return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);

	/** The time as whole milliseconds, rounded: what the calendar fields are read from. */
	inline function milliseconds():Float
		return (this * 1000 + 0.5).floor();

	/** The seconds since the start of the day, from 0 to 86399. */
	function secondOfDay():Float {
		var seconds = (milliseconds() / 1000).floor();
		return seconds - (seconds / 86400).floor() * 86400;
	}

	function civil():{year:Int, month:Int,
		day:Int} return civilFromDays(((milliseconds() / 86400000.0).floor()).toInt());

	/** The days from 1970-01-01 to the date (Howard Hinnant's days_from_civil, exact for every year). */
	static function daysFromCivil(year:Int, month:Int, day:Int):Int {
		var y = month <= 2 ? year - 1 : year;
		var era = ((y / 400).floor()).toInt(),
			yearOfEra = y - era * 400,
			dayOfYear = ((153 * (month > 2 ? month - 3 : month + 9) + 2) / 5).toInt() + day - 1,
			dayOfEra = yearOfEra * 365 + (yearOfEra / 4).toInt() - (yearOfEra / 100).toInt() + dayOfYear;
		return era * 146097 + dayOfEra - 719468;
	}

	/** The date `days` after 1970-01-01 (Howard Hinnant's civil_from_days). */
	static function civilFromDays(days:Int):{year:Int, month:Int, day:Int} {
		var z = days + 719468;
		var era = ((z / 146097).floor()).toInt(),
			dayOfEra = z - era * 146097,
			yearOfEra = ((dayOfEra - (dayOfEra / 1460).toInt() + (dayOfEra / 36524).toInt()
				- (dayOfEra / 146096).toInt()) / 365).toInt(),
			dayOfYear = dayOfEra - (365 * yearOfEra + (yearOfEra / 4).toInt() - (yearOfEra / 100).toInt()),
			shifted = ((5 * dayOfYear + 2) / 153).toInt(),
			day = dayOfYear - ((153 * shifted + 2) / 5).toInt() + 1,
			month = shifted < 10 ? shifted + 3 : shifted - 9,
			year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0);
		return {year: year, month: month, day: day};
	}

	static function pad(value:Int, width:Int):String
		return '$value'.padStart(width, "0");

	static function yearText(year:Int):String
		return year >= 0 && year <= 9999 ? pad(year, 4) : (year < 0 ? "-" : "+") + pad(year < 0 ? -year : year, 4);
}

/** Reads ISO 8601 text a part at a time, noting where it first fails. */
private class IsoReader {
	final cursor:TextCursor;

	/** Where the text first failed to be what was read, or null. */
	public var failed:Null<TextIndex> = null;

	public function new(text:String)
		cursor = new TextCursor(text);

	public inline function atEnd():Bool
		return cursor.atEnd();

	public inline function peek():Int
		return cursor.peek();

	public inline function advance():Void
		cursor.advance();

	public inline function index():TextIndex
		return cursor.index();

	/** `count` decimal digits as a number. */
	public function digits(count:Int):Int {
		var value = 0;
		for (_ in 0...count) {
			var code = cursor.peek();
			if (code < "0".code || code > "9".code) {
				fail();
				return 0;
			}
			value = value * 10 + code - "0".code;
			cursor.advance();
		}
		return value;
	}

	/** `separator`, then `count` decimal digits as a number. */
	public function after(separator:Int, count:Int):Int {
		if (failed != null)
			return 0;
		if (!cursor.skip(separator)) {
			fail();
			return 0;
		}
		return digits(count);
	}

	/** A fraction of a second's digits, one or more, as milliseconds (the digits past three dropped). */
	public function fraction():Int {
		var read = 0, value = 0;
		while (cursor.peek() >= "0".code && cursor.peek() <= "9".code) {
			if (read < 3)
				value = value * 10 + cursor.advance() - "0".code;
			else
				cursor.advance();
			read++;
		}
		if (read == 0) {
			fail();
			return 0;
		}
		for (_ in read...3)
			value *= 10;
		return value;
	}

	inline function fail():Void
		if (failed == null)
			failed = cursor.index();
}
