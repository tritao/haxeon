package lint;

import project.PackageManifest.LintManifest;

/**
 * The rules a file turns off for itself, each with a line `// @lint:off RULE` (a rule or a group), which may go on to say why
 * (`: ...`): a test whose subject is the form a rule rewrites (a `function` lambda, say) keeps it. `haxeon lint` and the editor
 * both read it, for the rules on syntax (`LintRegistry`) and on types (`TypedLint`, `ModuleLint`).
 */
class LintSuppressions {
	/** The rules `source` turns off. */
	public static function rulesOff(source:String):Map<String, Bool> {
		var off:Map<String, Bool> = [];
		if (source.indexOf("@lint:off") < 0)
			return off;
		for (line in source.split("\n")) {
			var text = StringTools.trim(line);
			if (StringTools.startsWith(text, "//")) {
				text = StringTools.trim(text.substr(2));
				if (StringTools.startsWith(text, "@lint:off ")) {
					var rule = StringTools.trim(text.substr("@lint:off ".length)), end = 0;
					while (end < rule.length && rule.charAt(end) != " " && rule.charAt(end) != ":")
						end++;
					var name = rule.substr(0, end), expanded = LintManifest.expandRuleOrGroup(name);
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
