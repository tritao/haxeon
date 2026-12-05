# Command-line arguments

`std.process.ArgumentParser` reads a program's arguments against what it declares, and writes its help.

```haxe
import std.process.ArgumentParser;
import std.process.Environment;

function main():Int {
	var parser = new ArgumentParser("copy", "Copies a file.")
		.flag("verbose", "Print each step", "v")
		.option("output", "Where to write", "o", "out.txt")
		.positional("input", "The file to read");
	return switch parser.parse(Environment.arguments()) {
		case Ok(arguments):
			if (arguments.has("verbose"))
				println('copying ${arguments.value("input")} to ${arguments.value("output")}');
			0;
		case Err(HelpRequested):
			print(parser.help());
			0;
		case Err(error):
			println('copy: $error');
			print(parser.help());
			2;
	}
}
```

A flag (`--verbose`, `-v`) is present or not. An option takes a value, as `--output path`, `--output=path` or `-o path`,
and has its fallback when it is not given. Positional arguments are read in the order they are declared; one with a
fallback is optional. `--` ends the options, so what follows is positional even when it starts with `-`, and `-` alone is
positional too. `ParsedArguments.has(name)` and `value(name)` answer by the declared name.

`parse` answers why the arguments do not fit, as an `ArgumentError`: `HelpRequested` (`-h` or `--help`), `Unknown`,
`MissingValue`, `UnexpectedValue` (a flag given `=value`), `MissingPositional` and `Extra`. `InvalidValue` is for a
program that checks an option's value itself, as a number or one of a few words: `parse` takes any value. `help()`
writes the usage line, the summary, and each declaration with its description and default.
