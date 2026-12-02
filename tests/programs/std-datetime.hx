import std.time.DateError;
import std.time.DateTime;

// std.time.DateTime: UTC dates and times, ISO 8601 read and written, checked against Python's datetime.
function main():Int {
	var moment = DateTime.of(2026, 11, 30, 4, 5, 6, 789).unwrap();
	if (moment.unixSeconds() != 1796011506.789 || moment.weekday() != 1)
		return 1;
	if (moment.year() != 2026 || moment.month() != 11 || moment.day() != 30 || moment.hour() != 4
		|| moment.minute() != 5
		|| moment.second() != 6 || moment.millisecond() != 789)
		return 2;
	if (moment.toIso() != "2026-11-30T04:05:06.789Z" || DateTime.fromUnixSeconds(0).toIso() != "1970-01-01T00:00:00Z")
		return 3;
	var leap = DateTime.of(2000, 2, 29).unwrap();
	if (leap.unixSeconds() != 951782400 || leap.after(86400).toIso() != "2000-03-01T00:00:00Z")
		return 4;
	if (DateTime.fromUnixSeconds(-1).toIso() != "1969-12-31T23:59:59Z" || DateTime.fromUnixSeconds(0).weekday() != 4)
		return 5;
	if (DateTime.of(1, 1, 1).unwrap().unixSeconds() != -62135596800.0
		|| DateTime.of(1, 1, 1).unwrap().toIso() != "0001-01-01T00:00:00Z")
		return 6;
	if (!DateTime.of(2026, 2, 29).match(Err(OutOfRange("day")))
		|| !DateTime.of(2026, 13, 1).match(Err(OutOfRange("month")))
		|| !DateTime.of(2026, 4, 31).match(Err(OutOfRange("day")))
		|| !DateTime.of(2026, 1, 1, 24).match(Err(OutOfRange("hour"))))
		return 7;

	if (DateTime.parseIso("2026-11-30T04:05:06.789Z").unwrap().unixSeconds() != moment.unixSeconds())
		return 8;
	if (DateTime.parseIso("2026-06-01T12:00+05:30").unwrap().toIso() != "2026-06-01T06:30:00Z"
		|| DateTime.parseIso("2026-06-01").unwrap().toIso() != "2026-06-01T00:00:00Z"
		|| DateTime.parseIso("2026-06-01 10:20:30z").unwrap().toIso() != "2026-06-01T10:20:30Z"
		|| DateTime.parseIso("2026-06-01T10:20:30.5Z").unwrap().millisecond() != 500)
		return 9;
	if (!invalidAt("2026-6-01", DateTime.parseIso("2026-6-01"), 6)
		|| !invalidAt("2026-06-01T10:20", DateTime.parseIso("2026-06-01T10:20"), 16)
		|| !invalidAt("2026-06-01X", DateTime.parseIso("2026-06-01X"), 10)
		|| !DateTime.parseIso("2026-02-30").match(Err(OutOfRange("day")))
		|| !invalidAt("", DateTime.parseIso(""), 0)
		|| !invalidAt("2026-06-01T10:20Z junk", DateTime.parseIso("2026-06-01T10:20Z junk"), 17))
		return 10;
	if (!invalidAt("2026-06-é1", DateTime.parseIso("2026-06-é1"), 8)
		|| !invalidAt("2026-06-01T10:20Z😀", DateTime.parseIso("2026-06-01T10:20Z😀"), 17))
		return 110;
	// A DateTime orders as its seconds do.
	if (std.Comparison.compare(leap, moment) >= 0 || moment.secondsSince(leap) <= 0)
		return 11;
	return 42;
}

/** Whether `result` failed as `Invalid` at the code point `column` of `text`. */
function invalidAt<T>(text:String, result:Result<T, DateError>, column:Int):Bool
	return switch result {
		case Err(Invalid(at)): text.slice(text.startIndex(), at).codePointCount() == column;
		default: false;
	};
