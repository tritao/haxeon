package compiler.driver;

import compiler.CompileOptions;
import compiler.NullSafetyRule;
import compiler.SourcePackages;

/**
 * The options of one compiler that types several programs at once (`SharedChecks`, `cli.lint.SharedLint`): what each program's
 * own options say of its modules, all in one. Whether that left a program's modules as its own options have them is checked
 * module by module (`agree`), as packages may disagree about a path.
 */
class SharedOptions {
	/** The name, before its directory, of the package that owns the files standing in for others (`merge`). */
	static inline final STAND_IN = "<shared ";

	public final options:CompileOptions;

	final packages:SourcePackages;

	function new(options:CompileOptions) {
		this.options = options;
		packages = new SourcePackages(options.sourcePackages);
	}

	/**
	 * The options of `programs`, which differ only in what they say of paths. A file under `standIns` is read for others of the same
	 * text, a generated one say, which each program has under its own build: a package of no program owns it, so that none reaches
	 * it with a right only one of them has.
	 */
	public static function merge(programs:Array<CompileOptions>, standIns:Array<String>):SharedOptions {
		var nullSafety:Array<NullSafetyRule> = [],
			packages:Array<SourcePackage> = [],
			escaping:Array<String> = [],
			seen:Map<String, Bool> = [];
		function fresh(kind:String, value:String):Bool {
			var key = kind + value;
			if (seen.exists(key))
				return false;
			seen.set(key, true);
			return true;
		}
		for (program in programs) {
			for (rule in program.nullSafety)
				if (fresh("rule ", rule.argument()))
					nullSafety.push(rule);
			for (directory in program.escapingClosures)
				if (fresh("escaping ", directory))
					escaping.push(directory);
			for (entry in program.sourcePackages)
				if (fresh("package ", entry.argument()))
					packages.push(entry);
		}
		for (directory in standIns)
			packages.push(new SourcePackage(STAND_IN + directory + ">", directory));
		return new SharedOptions(programs[0].withNullSafety(nullSafety)
			.withEscapingClosures(escaping)
			.withSourcePackages(packages)
			.withWarnings([])
			.withWarningsAsErrors(false));
	}

	/** Whether two programs' packages can be told apart in one compile: a name both use is one directory with the same friends. */
	public static function samePackages(left:CompileOptions, right:CompileOptions):Bool {
		var known:Map<String, SourcePackage> = [for (entry in left.sourcePackages) entry.name => entry];
		for (entry in right.sourcePackages) {
			var other = known.get(entry.name);
			if (other != null && (other.root != entry.root || other.friends.join(",") != entry.friends.join(",")))
				return false;
		}
		return true;
	}

	/** What the options say beside paths, which programs of one compile must have in common. */
	public static function common(options:CompileOptions):Array<String>
		return options.withNullSafety([])
			.withEscapingClosures([])
			.withSourcePackages([])
			.withWarnings([])
			.withWarningsAsErrors(false)
			.arguments()
			.filter(argument -> argument != CompileOptions.REQUIRE_DOCS);

	/**
	 * Whether these options give `module`, read from `file`, what `own` gives it as `ownFile`, the path its program names it by:
	 * its null safety, its closure parameters and its package, but for a file that stands in for others, which has none.
	 */
	public function agree(own:CompileOptions, ownPackages:SourcePackages, module:String, ownFile:String, file:String,
			standard:Bool):Bool {
		if (rulesReaching(own.nullSafety, module) != rulesReaching(options.nullSafety, module)
			|| own.escapesByDefault(ownFile, standard) != options.escapesByDefault(file, standard))
			return false;
		if (standard)
			return true;
		var owner = packages.packageOf(file);
		return (owner != null && StringTools.startsWith(owner, STAND_IN)) || ownPackages.packageOf(ownFile) == owner;
	}

	/** The null-safety rules of `rules` that may reach a type of `module`, in order. */
	static function rulesReaching(rules:Array<NullSafetyRule>, module:String):String
		return rules.length == 0
			? "" : [for (rule in rules) if (rule.mayReachModule(module)) rule.argument()].join("\n");
}
