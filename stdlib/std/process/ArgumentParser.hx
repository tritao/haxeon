package std.process;

import std.text.StringBuilder;

/** A flag, an option or a positional argument an `ArgumentParser` declares. */
private typedef Declared = {
	final name:String;
	final short:Null<String>;
	final description:String;
	final takesValue:Bool;
	final fallback:Null<String>;
}

/**
 * Reads command-line arguments against what a program declares: flags (`--verbose`, `-v`), options with a value
 * (`--output path`, `--output=path`, `-o path`) and positional arguments in order. `--` ends the options: what follows is
 * positional. `help()` writes the usage and each declaration's description.
 */
class ArgumentParser {
	final program:String;
	final summary:String;
	final options:Array<Declared> = [];
	final positionals:Array<Declared> = [];

	/** A parser for `program`, which `summary` describes in the help. */
	public function new(program:String, summary:String) {
		this.program = program;
		this.summary = summary;
	}

	/** Declares the flag `--name` (and `-short`): present or not. */
	public function flag(name:String, description:String, ?short:String):ArgumentParser {
		options.push({name: name, short: short, description: description, takesValue: false, fallback: null});
		return this;
	}

	/** Declares the option `--name value` (and `-short value`), `fallback` when it is not given. */
	public function option(name:String, description:String, ?short:String, ?fallback:String):ArgumentParser {
		options.push({name: name, short: short, description: description, takesValue: true, fallback: fallback});
		return this;
	}

	/** Declares the next positional argument, required unless it has a `fallback`. */
	public function positional(name:String, description:String, ?fallback:String):ArgumentParser {
		positionals.push({name: name, short: null, description: description, takesValue: true, fallback: fallback});
		return this;
	}

	/** What `arguments` (`Environment.arguments()`) give for each declaration, or why they do not fit. */
	public function parse(arguments:Array<String>):Result<ParsedArguments, ArgumentError> {
		var flags:Map<String, Bool> = [],
			values:Map<String, String> = [],
			given:Array<String> = [],
			index = 0,
			optionsEnded = false;
		while (index < arguments.length) {
			var argument = arguments[index++];
			if (optionsEnded || argument == "-" || !argument.startsWith("-")) {
				given.push(argument);
				continue;
			}
			if (argument == "--") {
				optionsEnded = true;
				continue;
			}
			if (argument == "--help" || argument == "-h")
				return Err(HelpRequested);
			var long = argument.startsWith("--"),
				body = argument.removePrefix(long ? "--" : "-"),
				equals = body.find("="),
				key = equals == null ? body : body.slice(body.startIndex(), equals),
				attached = equals == null ? null : body.slice(body.indexAfter(equals)),
				declared = find(key, long);
			if (declared == null)
				return Err(Unknown(argument));
			if (!declared.takesValue) {
				if (attached != null)
					return Err(UnexpectedValue(declared.name));
				flags.set(declared.name, true);
				continue;
			}
			var value = attached;
			if (value == null) {
				if (index >= arguments.length)
					return Err(MissingValue(declared.name));
				value = arguments[index++];
			}
			values.set(declared.name, value);
		}
		for (declared in options)
			if (declared.takesValue && !values.exists(declared.name) && declared.fallback != null)
				values.set(declared.name, declared.fallback);
		for (position in 0...positionals.length) {
			var declared = positionals[position];
			if (position < given.length)
				values.set(declared.name, given[position]);
			else if (declared.fallback != null)
				values.set(declared.name, declared.fallback);
			else
				return Err(MissingPositional(declared.name));
		}
		if (given.length > positionals.length)
			return Err(Extra(given[positionals.length]));
		return Ok(new ParsedArguments(flags, values));
	}

	/** The usage line, the summary and each declaration with its description, for `--help`. */
	public function help():String {
		var text = new StringBuilder();
		text.append('Usage: $program');
		if (options.length > 0)
			text.append(" [options]");
		for (declared in positionals)
			text.append(declared.fallback == null ? ' <${declared.name}>' : ' [${declared.name}]');
		text.append('\n\n$summary\n');
		var rows:Array<{label:String, description:String}> = [];
		for (declared in positionals)
			rows.push({label: declared.name, description: declared.description});
		for (declared in options) {
			var label = (declared.short == null ? "    " : '-${declared.short}, ') + '--${declared.name}'
				+ (declared.takesValue ? " <value>" : "");
			rows.push({
				label: label,
				description: declared.description
					+ (declared.fallback == null ? "" : ' (default: ${declared.fallback})')
			});
		}
		rows.push({label: "-h, --help", description: "Print this help"});
		var width = 0;
		// padEnd counts code points, so the column does too.
		for (row in rows)
			if (row.label.codePointCount() > width)
				width = row.label.codePointCount();
		text.append("\n");
		for (row in rows)
			text.append('  ${row.label.padEnd(width)}  ${row.description}\n');
		return text.toString();
	}

	function find(key:String, long:Bool):Null<Declared> {
		for (declared in options)
			if (long ? declared.name == key : declared.short == key)
				return declared;
		return null;
	}
}

/** What an `ArgumentParser` read: each flag given, and each option's and positional argument's value. */
class ParsedArguments {
	final flags:Map<String, Bool>;
	final values:Map<String, String>;

	/** The flags given and the values read, by declared name. */
	public function new(flags:Map<String, Bool>, values:Map<String, String>) {
		this.flags = flags;
		this.values = values;
	}

	/** Whether the flag `name` was given. */
	public function has(name:String):Bool
		return flags.exists(name);

	/** The value of the option or positional argument `name`: given, or its fallback; null when it has neither. */
	public function value(name:String):Null<String>
		return values.get(name);
}
