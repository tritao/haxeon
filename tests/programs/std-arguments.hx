import std.process.ArgumentParser;

// std.process.ArgumentParser: flags, options with values and defaults, positional arguments, and why arguments do not fit.
function parser():ArgumentParser
	return new ArgumentParser("tool", "Copies a file.")
		.flag("verbose", "Print each step", "v")
		.option("output", "Where to write", "o", "out.txt")
		.option("level", "How hard to try")
		.positional("input", "The file to read")
		.positional("mode", "How to copy", "plain");

function main():Int {
	var parsed = parser().parse(["-v", "--level=3", "source.txt"]).unwrap();
	if (!parsed.has("verbose") || parsed.value("level") != "3" || parsed.value("output") != "out.txt"
		|| parsed.value("input") != "source.txt" || parsed.value("mode") != "plain")
		return 1;
	var spaced = parser().parse(["--output", "copy.txt", "in", "fast"]).unwrap();
	if (spaced.has("verbose") || spaced.value("output") != "copy.txt" || spaced.value("mode") != "fast"
		|| spaced.value("level") != null)
		return 2;
	var dashed = parser().parse(["--", "-strange-name"]).unwrap();
	if (dashed.value("input") != "-strange-name")
		return 3;
	if (!parser().parse(["--help"]).match(Err(HelpRequested))
		|| !parser().parse(["--nope", "x"]).match(Err(Unknown("--nope")))
		|| !parser().parse(["x", "--output"]).match(Err(MissingValue("output")))
		|| !parser().parse(["--verbose=yes", "x"]).match(Err(UnexpectedValue("verbose")))
		|| !parser().parse([]).match(Err(MissingPositional("input")))
		|| !parser().parse(["a", "b", "c"]).match(Err(Extra("c"))))
		return 4;
	var help = parser().help();
	if (help.utf8Bytes().indexOf("Usage: tool [options] <input> [mode]") != 0
		|| help.utf8Bytes().indexOf("-o, --output <value>") < 0
		|| help.utf8Bytes().indexOf("(default: out.txt)") < 0 || help.utf8Bytes().indexOf("-h, --help") < 0)
		return 5;
	return 42;
}
