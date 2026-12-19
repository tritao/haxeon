package haxeon.platform.app;

import nativekit.ffi.NativeKit;

/*
 * The clock the platform stamps its events, frame ticks and presentation feedback with, read as `PlatformClock.now()`:
 * monotonic seconds from an unspecified start. Code that compares its own times with the platform's, or measures time
 * beside them, reads this clock, so every time it holds is on one clock. Its seconds mean nothing to another process; a
 * timestamp to keep or show is `std.time.Clock.unixTime()`.
 */
/** The platform's time now, in seconds. */
function now():Float
	return NativeKit.nk_time_seconds();
