import compiler.driver.CompilerServerProtocol;
import haxe.io.Path;
import project.PackageManifest.LintManifest;
import sys.io.Process;

class CliHelpMain {
	static function main():Void {
		var launcher = Path.join([
			Needed.present(Sys.getEnv("HAXEON_SDK"), "HAXEON_SDK"),
			"bin",
			Sys.systemName() == "Windows" ? "haxeon.exe" : "haxeon"
		]);
		function help(words:Array<String>):String {
			var process = new Process(launcher, words.concat(["--help"]));
			var output = process.stdout.readAll().toString();
			var errors = process.stderr.readAll().toString();
			var status = process.exitCode();
			process.close();
			if (status != 0 || !output.contains("Usage:") || errors != "")
				throw 'haxeon ${words.join(" ")} --help exited $status:\n$output$errors';
			return output;
		}
		var listed = ~/^  ([a-z][a-z-]+) +\S/;
		var usage = ~/^ *(?:Usage: +)?haxeon ([a-z][a-z-]+) ([a-z][a-z-]*(?:\|[a-z][a-z-]*)*)(?: +|$)/;
		var dev = ~/^  ([a-z][a-z-]+)( |$)/;
		for (line in help([]).split("\n")) {
			if (!listed.match(line))
				continue;
			var command = listed.matched(1);
			for (detail in help([command]).split("\n")) {
				if (command == "dev") {
					if (dev.match(detail))
						help([command, dev.matched(1)]);
				} else if (usage.match(detail) && usage.matched(1) == command) {
					for (subcommand in usage.matched(2).split("|"))
						help([command, subcommand]);
				}
			}
		}
		help(["dev", "help"]);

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
