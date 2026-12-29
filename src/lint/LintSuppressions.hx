package lint;

import project.PackageManifest.LintManifest;
import std.text.TextCursor;

/**
 * The rules a file turns off for itself, each with a line `// @lint:off RULE` (a rule or a group), which may go on to say why
 * (`: ...`): a test whose subject is the form a rule rewrites (a `function` lambda, say) keeps it. `haxeon lint` and the editor
 * both read it, for the rules on syntax (`LintRegistry`) and on types (`TypedLint`, `ModuleLint`).
 */
class LintSuppressions {
	/** The rules `source` turns off. */
	public static function rulesOff(source:String):Map<String, Bool> {
		var off:Map<String, Bool> = [];
		if (!source.contains("@lint:off"))
			return off;
		for (line in source.split("\n")) {
			var text = StringTools.trim(line);
			if (StringTools.startsWith(text, "//")) {
				text = StringTools.trim(text.removePrefix("//"));
				if (StringTools.startsWith(text, "@lint:off ")) {
					var rule = StringTools.trim(text.removePrefix("@lint:off "));
					var cursor = new TextCursor(rule), start = cursor.index();
					cursor.skipWhile(code -> code != " ".code && code != ":".code);
					var name = cursor.sliceFrom(start), expanded = LintManifest.expandRuleOrGroup(name);
					if (expanded != null)
						for (entry in expanded)
							off.set(entry, true);
					else
						off.set(name, true);
				}
			}
		}
		return off;
	}
}
