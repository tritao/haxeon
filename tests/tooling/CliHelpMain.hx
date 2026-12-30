import build.AotCompiler;
import compiler.core.Paths;
import compiler.driver.CompilerServerProtocol;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import project.PackageManifest.LintManifest;
import std.fs.Files;
import std.process.Environment;
import std.regex.Regex;
import std.time.Clock;

class CliHelpMain {
	static function main():Void {
		var launcher = Paths.join([
			Needed.present(Environment.variable("HAXEON_SDK"), "HAXEON_SDK"),
			"bin",
			HostSystem.systemName() == "Windows" ? "haxeon.exe" : "haxeon"
		]);
		function help(words:Array<String>):String {
			var process = ProcessStatus.start(launcher, words.concat(["--help"]));
			var output = ProcessStatus.readAll(ProcessStatus.output(process)).toString();
			var errors = ProcessStatus.readAll(ProcessStatus.errors(process)).toString();
			var status = ProcessStatus.wait(process);
			process.close();
			if (status != 0 || !output.contains("Usage:") || errors != "")
				throw 'haxeon ${words.join(" ")} --help exited $status:\n$output$errors';
			return output;
		}
		var listed = Regex.compile("^  ([a-z][a-z-]+) +\\S").unwrap();
		var usage =
			Regex.compile("^ *(?:Usage: +)?haxeon ([a-z][a-z-]+) ([a-z][a-z-]*(?:\\|[a-z][a-z-]*)*)(?: +|$)").unwrap();
		var dev = Regex.compile("^  ([a-z][a-z-]+)( |$)").unwrap();
		for (line in help([]).split("\n")) {
			var entry = listed.find(line);
			if (entry == null)
				continue;
			var command = entry.group(1) ?? "";
			for (detail in help([command]).split("\n")) {
				if (command == "dev") {
					var subcommand = dev.find(detail);
					if (subcommand != null)
						help([command, subcommand.group(1) ?? ""]);
				} else {
					var found = usage.find(detail);
					if (found != null && found.group(1) == command)
						for (subcommand in (found.group(2) ?? "").split("|"))
							help([command, subcommand]);
				}
			}
		}
		help(["dev", "help"]);
		informationFreshness();

		// Verify `haxeon lint --help` stays in sync with LintManifest rules, --fix support, and --no-server rules.
		var lintHelp = help(["lint"]);
		var fixStart = lintHelp.utf8Bytes().indexOf("  --fix ");
		var allStart = lintHelp.utf8Bytes().indexOf("  --all ");
		var onlyStart = lintHelp.utf8Bytes().indexOf("  --only ");
		var excludeStart = lintHelp.utf8Bytes().indexOf("  --exclude ");
		var noServerStart = lintHelp.utf8Bytes().indexOf("  --no-server ");
		var manifestStart = lintHelp.utf8Bytes().indexOf("  --manifest ");
		if (fixStart < 0 || allStart <= fixStart || onlyStart <= allStart || excludeStart <= onlyStart
			|| noServerStart <= excludeStart || manifestStart <= noServerStart)
			throw 'haxeon lint --help is missing expected option sections:\n$lintHelp';
		var fixSection = lintHelp.utf8Bytes().slice(fixStart, allStart);
		var onlySection = lintHelp.utf8Bytes().slice(onlyStart, excludeStart);
		var noServerSection = lintHelp.utf8Bytes().slice(noServerStart, manifestStart);
		for (rule in LintManifest.FILE_RULES.concat(LintManifest.WORKSPACE_RULES))
			if (!containsRuleToken(onlySection, rule))
				throw 'haxeon lint --help (--only) is missing rule "$rule"';
		for (rule in LintManifest.FILE_RULES) {
			var inFixSection = containsRuleToken(fixSection, rule);
			var isFixable = LintManifest.FIXABLE_RULES.indexOf(rule) >= 0;
			if (isFixable && !inFixSection)
				throw 'haxeon lint --help (--fix) is missing fixable rule "$rule"';
			if (!isFixable && inFixSection)
				throw 'haxeon lint --help (--fix) lists non-fixable rule "$rule"';
		}
		for (rule in CompilerServerProtocol.LINT_RULES)
			if (!containsRuleToken(noServerSection, rule))
				throw 'haxeon lint --help (--no-server) is missing server lint rule "$rule"';
	}

	/** When help and the version may be printed without walking the sources (`AotCompiler.informationCurrent`). */
	static function informationFreshness():Void {
		// Help's constants come from these imports: each must be among the sources whose change makes it stale.
		var sources =
			Needed.present(AotCompiler.sources(Needed.present(Environment.variable("HAXEON_SDK"), "HAXEON_SDK")),
			"sources");
		for (line in HostFiles.readText(Paths.join([sources, "cli", "CliHelp.hx"])).split("\n")) {
			if (!line.startsWith("import "))
				continue;
			var module = line.removePrefix("import ").removeSuffix(";").split(".");
			// A module's name is the first capitalized part.
			var path:Array<String> = [];
			for (part in module) {
				path.push(part);
				var first = part.codePointAt(part.startIndex());
				if (first >= "A".code && first <= "Z".code)
					break;
			}
			var file = path.join("/") + ".hx";
			if (AotCompiler.INFORMATION_SOURCES.filter(root -> file == root || file.startsWith(root + "/")).length == 0)
				throw 'CliHelp imports $file, which AotCompiler.INFORMATION_SOURCES does not cover';
		}

		var home = Paths.join([
			Needed.present(Environment.variable("HAXEON_SDK"), "HAXEON_SDK"),
			"..",
			'help-freshness-${Clock.unixTime()}'
		]),
			help = Paths.join([home, "src", "cli", "CliHelp.hx"]),
			stamp = AotCompiler.stamp(home);
		for (directory in ["src/cli/nested", "src/project", "src/compiler/driver", "bin"])
			HostFiles.createDirectory(Paths.join([home, directory]));
		HostFiles.writeText(Paths.join([home, "haxeon-sdk.toml"]), 'source = "$home"\n');
		HostFiles.writeText(help, "a");
		HostFiles.writeText(Paths.join([home, "src", "compiler", "driver", "CompilerServerProtocol.hx"]), "a");
		function expect(current:Bool, when:String):Void
			if (AotCompiler.informationCurrent(home) != current)
				throw 'informationCurrent should be $current $when';
		expect(false, "without a stamp");
		// Times are whole seconds: a source must have changed in a second before the stamp's.
		Clock.sleep(1.1);
		HostFiles.writeText(stamp, "digest\n");
		expect(true, "with a stamp newer than every source");
		HostFiles.writeText(Paths.join([home, "src", "compiler", "driver", "Other.hx"]), "a");
		expect(true, "after an edit outside the printed sources");
		HostFiles.writeText(help, "b");
		expect(false, "after an edit to the help");
		Clock.sleep(1.1);
		HostFiles.writeText(stamp, "digest\n");
		HostFiles.writeText(Paths.join([home, "src", "cli", "nested", "Added.hx"]), "a");
		expect(false, "after a file is added below src/cli");
		Files.removeTree(home).unwrap();
	}

	static function containsRuleToken(text:String, rule:String):Bool {
		var index = text.find(rule);
		while (index != null) {
			var beforeOk = index == text.startIndex() || !isRuleChar(text.codePointAt(text.indexBefore(index)));
			var rest = text.slice(index).removePrefix(rule);
			var afterOk = rest.isEmpty() || !isRuleChar(rest.codePointAt(rest.startIndex()));
			if (beforeOk && afterOk)
				return true;
			index = text.find(rule, text.indexAfter(index));
		}
		return false;
	}

	static function isRuleChar(code:Null<Int>):Bool
		return code != null && ((code >= "a".code && code <= "z".code) || (code >= "0".code && code <= "9".code)
			|| code == "-".code);
}
