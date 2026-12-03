# Dates and times

`std.time.DateTime` is a point in time in UTC with its calendar date and time of day, read from and written as ISO 8601.

```haxe
import std.time.DateTime;

function main():Int {
	var release = DateTime.parseIso("2026-11-30T09:00:00+01:00").unwrap();
	println(release.toIso()); // 2026-11-30T08:00:00Z
	return release.weekday(); // 1, a Monday
}
```

| Call | What it answers |
| --- | --- |
| `DateTime.now()` | the time it is now, by the system's clock |
| `DateTime.fromUnixSeconds(seconds)` | the time `seconds` after 1970-01-01T00:00:00Z |
| `DateTime.of(year, month, day, hour, minute, second, millisecond)` | the time of a UTC date and time of day, or `OutOfRange(field)` |
| `DateTime.parseIso(text)` | the time ISO 8601 text gives, or why it is not one |
| `time.toIso()` | `2026-11-30T08:00:00Z`, with `.fff` when there are milliseconds |
| `time.year()`, `month()`, `day()`, `hour()`, `minute()`, `second()`, `millisecond()` | the calendar fields, in UTC |
| `time.weekday()` | 1 for Monday to 7 for Sunday |
| `time.unixSeconds()`, `after(seconds)`, `secondsSince(earlier)` | the time as seconds, and arithmetic on them |
| `DateTime.daysInMonth(year, month)`, `DateTime.isLeapYear(year)` | the calendar's rules |

`parseIso` reads a date (`2026-11-30`, midnight UTC) or a date and a time (`T` or a space, then `HH:MM`, `HH:MM:SS` or
`HH:MM:SS.fff`) followed by `Z` or an offset (`+01:00`, `-05:00`), which it takes out to give UTC. A `DateError` says why
text is not one: `Invalid(at)` for the first character that cannot be where it is, `OutOfRange(field)` for a value
outside its range, as a 30th of February.

A `DateTime` is held as seconds since the Unix epoch, so it orders as they do (`std.Comparison.compare`) and is exact to
the millisecond. The calendar is the proleptic Gregorian one, for every year. Time zones and local time are not part of
it; Haxe's `Date` keeps local time as Haxe has it. Measuring elapsed time is `std.time.Instant`'s, on the monotonic clock.

## Time sources

Code that keeps deadlines takes a `std.time.TimeSource`, whose `now()` gives an `Instant`, rather than reading the clock
itself, so that it can be tested without waiting. `MonotonicTime.shared` reads the monotonic clock. A `ManualTime` stands
still until a test moves it with `advance(seconds)`:

```haxe
import std.time.ManualTime;

function main() {
	final time = new ManualTime();
	final deadline = time.now().after(0.5);
	time.advance(1.0);
	trace(deadline.isBefore(time.now())); // true
}
```

`haxeon.rpc` takes one for its connections, handshakes and clients.
