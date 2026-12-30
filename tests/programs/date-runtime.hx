import std.time.Clock;
function main():Int {
	var now = Clock.unixTime() * 1000;
	return now > 0.0 ? 42 : 0;
}
