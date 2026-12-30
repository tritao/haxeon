function main():Int {
	var values = ["\u0100", "a", "\u00FF", "aa"];
	std.Comparison.sort(values);
	return values.join("|") == "a|aa|\u00FF|\u0100"
		&& std.Comparison.compare("same", "same") == 0
		&& std.Comparison.compare("short", "shorter") < 0
		&& Math.isNaN(0.0 / 0.0)
		&& !Math.isNaN(1.0) ? 42 : 1;
}
