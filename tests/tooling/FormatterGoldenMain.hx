import compiler.core.Paths;
import compiler.formatter.FormatConfig.FormatConfigTools;
import compiler.formatter.Formatter;
import compiler.formatter.ProjectFormat;
import platform.HostFiles;

class FormatterGoldenMain {
	static function main():Void {
		var root = "tests/formatter", count = 0;
		for (directory in HostFiles.readDirectory(root)) {
			var directoryPath = Paths.join([root, directory]);
			if (!HostFiles.isDirectory(directoryPath))
				continue;
			var inputPath = Paths.join([directoryPath, "input.txt"]),
				expectedPath = Paths.join([directoryPath, "expected.txt"]);
			// A `stable.hx` case is already formatted in the default style (tabs, 120 columns): formatting it must change nothing.
			var stablePath = Paths.join([directoryPath, "stable.hx"]);
			if (HostFiles.exists(stablePath)) {
				var source = HostFiles.readText(stablePath),
					formatted = Formatter.format(source, ProjectFormat.standard());
				if (formatted != source)
					throw 'Stable formatter case "$directory" changed:\n$formatted';
				count++;
				continue;
			}
			if (!HostFiles.exists(inputPath) || !HostFiles.exists(expectedPath))
				throw 'Golden formatter case "$directory" needs input.txt and expected.txt';
			var config = FormatConfigTools.make(2, true);
			config.lineWidth = switch directory {
				case "arguments": 60;
				case "binary": 40;
				case "literals": 50;
				default: 120;
			};
			var input = HostFiles.readText(inputPath),
				expected = HostFiles.readText(expectedPath),
				formatted = Formatter.format(input, config);
			if (formatted == null)
				throw 'Golden formatter case "$directory" was rejected by the parser';
			if (formatted != expected)
				throw 'Golden formatter case "$directory" differs from expected output';
			if (Formatter.format(formatted, config) != expected)
				throw 'Golden formatter case "$directory" is not idempotent';
			count++;
		}
		if (count == 0)
			throw "No formatter golden cases found";
		println('PASS: $count formatter golden cases');
	}
}
