package lint;

import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.core.UsageError;
import compiler.formatter.FormatConfig;
import compiler.formatter.Formatter;
import compiler.formatter.ProjectFormat;
import compiler.modules.ModulePath;
import compiler.service.ImportOrder;
import compiler.service.SourceEdits;
import compiler.service.UnusedImports.ImportTarget;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import lint.LintRule.LintContext;
import lint.LintRule.LintFinding;
import platform.HostFiles;
import project.PackageManifest;
import project.PackageManifest.LintManifest;
import std.fs.Files;
import std.fs.Path;
import std.json.JsonObject;
import std.text.StringBuilder;
import workspace.SourceFiles;
import workspace.WorkspaceFiles;

/**
 * `haxeon lint [--fix] [--all | --only RULE[,RULE...]] [--exclude RULE[,RULE...]] [--manifest FILE]... FILE...`
 *
 * Rule groups:
 * - `default` (when no CLI `--only`/`--all` and no manifest `[lint]` overrides it): the 5 fast stock-Haxe-safe syntax
 *   rules (`unused-imports`, `import-order`, `redundant-argument-name`, `function-lambda`, `resize-to-empty`).
 * - `style`: idiomatic syntax & cleanups (`legacy-property`, `redundant-new`, `constructor-params`, `escaping-metadata`,
 *   `object-init-shorthand`, `single-arm-switch`, `result-try`, `prefer-final`, `redundant-boolean`).
 * - `correctness`: semantic / compiler-analyzed and binding checks (`unbound-local`, `unreachable`, `throw-non-exception`,
 *   `missing-import`, `shadowed-local`).
 * - `all` (`--all` or `--only all`): `default` + `style` + `correctness` (excludes workspace-only rules and opt-in rules).
 *
 * When neither `--only` nor `--all` is passed on the CLI, `[lint]` in the nearest `haxeon.toml` (`preset`, `enable`,
 * `disable`) configures the active rules, with any CLI `--exclude` removing rules on top.
 *
 * A file turns a rule (or group) off for itself with `// @lint:off RULE` (`LintSuppressions`).
 *
 * `--workspace FILE` lints a whole workspace in one pass: every `.hx` file below the workspace file's directory but those its
 * `[lint]` `exclude` and `excludeFiles` leave out (`workspace.WorkspaceFiles`), each as if it were named here, with every manifest of the
 * workspace given with `--manifest`. `[lint.excludeFilesByRule]` takes single rules from the files it lists. PATHs then narrow the pass to the files they name or hold.
 *
 * The rule `boundaries` checks the `[[boundaries]]` of each linted file's haxeon.toml (`BoundaryLint`). It runs unless `--only`
 * leaves it out or `--exclude` names it, and `--only boundaries` with no PATHs checks the project of the current directory.
 *
 * `--only` takes rules of any kinds together: `run` gives each to the pass that checks it (files, manifests and packages, or
 * whole projects) and returns 1 when any pass found something.
 *
 * The opt-in rule `layering` (`--only layering --workspace FILE [--layering FILE]`, see LayeringLint) checks a workspace's
 * units against its layering policy and takes no PATHs.
 *
 * Each file's imports resolve against its own project: the source roots of the nearest manifest (haxeon.toml) and
 * of its path dependencies, the directory its package declaration implies, Haxeon's standard library, and any manifest given
 * with `--manifest`.
 */
/** One source root that `LintCommand` resolves imports against, optionally prefixed by a manifest's `rootPackage`. */
private typedef LintRoot = {
	final path:String;
	final packagePrefix:Null<String>;
}

/** A typed rule `LintCommand` is to run over a workspace: on `files`, or without them on the projects, narrowed to `paths`. */
typedef PlannedRule = {
	final rule:String;
	final files:Null<Array<String>>;
	final paths:Array<String>;
}

/** What one rule found in a file. */
private typedef LintReport = {
	final rule:LintRule;
	final findings:Array<LintFinding>;
}

/** What one typed rule runs on: the projects, narrowed to `paths` when there are any, and `files`. */
private typedef TypedPlan = {
	final rule:String;
	final paths:Array<String>;
	final files:Array<String>;
}

/** Runs typed rules over the projects of a workspace (`LintCommand.projectRunner`). */
private typedef ProjectRunner = {
	/** The paths that narrow a run of `rule` to those of `files` the projects reach, and the `rest`. */
	final select:(rule:String, files:Array<String>) -> {paths:Array<String>, rest:Array<String>};

	/** Runs `rule` on what `select` gave as `paths`, and returns 1 when it found something. */
	final run:(rule:String, paths:Array<String>) -> Int;
}

class LintCommand {
	/** Roots every file resolves against: Haxeon's standard library and the `--manifest` source roots. */
	final sharedRoots:Array<LintRoot> = [];

	/** Source roots of a project by its manifest, its path dependencies' included. */
	final projectRoots:Map<String, Array<LintRoot>> = [];

	final programs:Map<String, Null<AstProgram>> = [];

	/** What the shared roots hold at each dotted path asked for: a workspace has hundreds of roots, and most files ask alike. */
	final sharedModules:Map<String, Null<AstProgram>> = [];

	/** Cached exported symbols per `(rootDir, packagePath)` for `no-wildcard-import --fix`. */
	final dirSymbols:Map<String, Map<String, String>> = [];

	function new() {}

	/** The rule groups `--only` and `--exclude` accept. */
	static final GROUPS = "default, style, correctness, all";

	/** The rules `--only` selects; the typed ones run only when it names them. */
	static function rulesList():String
		return LintManifest.FILE_RULES.concat(LintManifest.WORKSPACE_RULES).concat([BOUNDARIES]).join(", ");

	/** The rule of `[[boundaries]]`, which is a manifest's and not a file's, so no rule group and no `[lint]` table names it. */
	public static inline final BOUNDARIES = "boundaries";

	static final WORKSPACE_TYPED_RULES = compiler.service.TypedLintRules.PROJECT_LINT_RULES;

	/**
	 * Lints the files `arguments` names. `typedRules` runs a typed rule on the expanded files and returns its status: the
	 * command line runs them in a program that links the compiler (its `lint` role, or the `LintMain` tool), a test in its own
	 * process. `workspaceTypedRules` runs a read-only typed rule across a workspace manifest (`--workspace FILE`), on the files its
	 * paths name or hold when there are any. `sharedRules` runs one on files of a workspace, whichever its projects, where a compile
	 * server can, and else returns null: `typedRules` then has them. `startRules` is told, before the files are read, which calls of
	 * `workspaceTypedRules` and `sharedRules` follow that nothing in between changes, so that it can start them.
	 */
	public static function run(arguments:Array<String>, ?standardLibrary:String,
			?typedRules:(rule:String, files:Array<String>, fix:Bool) -> Int,
			?workspaceTypedRules:(rule:String, workspaceFile:String, filterPaths:Array<String>,
		policyFile:Null<String>) -> Int,
			?sharedRules:(rule:String, workspaceFile:String, files:Array<String>) -> Null<Int>,
			?startRules:(workspaceFile:String, policyFile:Null<String>, rules:Array<PlannedRule>) -> Void):Int {
		var fix = false,
			all = false,
			hasOnly = false,
			hasExclude = false,
			workspaceRules:Map<String, Bool> = [],
			hasWorkspaceRule = false,
			onlyTokens:Array<String> = [],
			onlyRules:Map<String, Bool> = [],
			excludedRules:Map<String, Bool> = [],
			manifests:Array<String> = [],
			paths:Array<String> = [],
			index = 0,
			workspace:Null<String> = null,
			policy:Null<String> = null,
			pinWire:Null<String> = null;
		while (index < arguments.length) {
			var argument = arguments[index++];
			if (argument == "--fix")
				fix = true;
			else if (argument == "--all")
				all = true;
			else if (argument == "--pin-wire") {
				if (index >= arguments.length || pinWire != null)
					throw new UsageError("Option --pin-wire requires one type name");
				pinWire = arguments[index++];
			} else if (argument == "--only") {
				if (index >= arguments.length)
					throw new UsageError('Option "--only" requires a rule or group (groups: $GROUPS; rules: ${rulesList()})');
				hasOnly = true;
				for (part in splitRuleList("--only", arguments[index++])) {
					onlyTokens.push(part);
					if (part == BOUNDARIES)
						onlyRules.set(part, true);
					else if (LintManifest.WORKSPACE_RULES.indexOf(part) >= 0) {
						hasWorkspaceRule = true;
						workspaceRules.set(part, true);
					} else {
						var expanded = LintManifest.expandRuleOrGroup(part);
						if (expanded == null)
							throw new UsageError('Unknown lint rule or group "$part" (groups: $GROUPS; rules: ${rulesList()})');
						for (rule in expanded)
							onlyRules.set(rule, true);
					}
				}
			} else if (argument == "--exclude") {
				if (index >= arguments.length)
					throw new UsageError('Option "--exclude" requires a rule or group (groups: $GROUPS; rules: ${rulesList()})');
				hasExclude = true;
				for (part in splitRuleList("--exclude", arguments[index++])) {
					if (part == BOUNDARIES) {
						excludedRules.set(part, true);
						continue;
					}
					var expanded = LintManifest.expandRuleOrGroup(part);
					if (expanded == null)
						throw new UsageError('Unknown lint rule or group "$part" (groups: $GROUPS; rules: ${rulesList()})');
					for (rule in expanded)
						excludedRules.set(rule, true);
				}
			} else if (argument == "--workspace" || argument == "--layering") {
				if (index >= arguments.length)
					throw new UsageError('Option "$argument" requires a value');
				if (argument == "--workspace")
					workspace = arguments[index++];
				else
					policy = arguments[index++];
			} else if (argument == "--manifest") {
				if (index >= arguments.length)
					throw new UsageError('Option "--manifest" requires a value');
				manifests.push(arguments[index++]);
			} else if (argument.startsWith("-"))
				throw new UsageError('Unknown lint option "$argument"');
			else
				paths.push(argument);
		}
		if (all && hasOnly)
			throw new UsageError('Cannot combine "--all" with "--only"');
		if (workspace != null && !hasWorkspaceRule && pinWire == null && manifests.length == 0
			&& lintsWorkspaceFiles(all || hasOnly, onlyTokens)) {
			var files = WorkspaceFiles.load(workspace, policy);
			return lintFiles(files.sources(paths), files.manifests(),
				all ? allRules() : hasOnly ? onlyRules : null, excludedRules,
				fix,
				standardLibrary, typedRules, files.excludedRules,
				workspaceTypedRules == null ? null : projectRunner(workspace, policy, files, workspaceTypedRules),
				sharedRunner(workspace, sharedRules), starter(workspace, policy, startRules));
		}
		if (workspace != null || hasWorkspaceRule) {
			var workspaceList = LintManifest.WORKSPACE_RULES.join("|"),
				workspaceNames = LintManifest.WORKSPACE_RULES.join(", ");
			var workspaceUsage =
				"Usage: haxeon lint [--fix] [--all | --only RULE[,...]] [--exclude RULE[,...]] --workspace FILE [--layering FILE] [PATH...]\n"
				+ '       haxeon lint [--fix] --only $workspaceList[,RULE...] [--exclude RULE[,...]] --workspace FILE [--layering FILE]';
			if (workspace == null)
				throw new UsageError(workspaceUsage);
			if (manifests.length != 0 || pinWire != null)
				throw new UsageError(workspaceUsage);
			var projectRules:Array<String> = [], fileRules:Map<String, Bool> = [], hasFileRule = false;
			for (rule in onlyRules.keys())
				if (!excludedRules.exists(rule) && WORKSPACE_TYPED_RULES.indexOf(rule) < 0) {
					fileRules.set(rule, true);
					hasFileRule = true;
				}
			for (rule in LintRegistry.typedNames(false))
				if (onlyRules.exists(rule) && !excludedRules.exists(rule) && WORKSPACE_TYPED_RULES.indexOf(rule) >= 0)
					projectRules.push(rule);
			if (fix && !hasFileRule)
				throw new InternalError('Workspace lint rule has no fix: update the workspace manifests, sources, or policy');
			if (hasWorkspaceRule) {
				if (!onlyRules.keys().hasNext() && (hasExclude || paths.length != 0))
					throw new UsageError('Usage: haxeon lint --only $workspaceList[,...] --workspace FILE [--layering FILE]');
				if (paths.length != 0)
					throw new UsageError('Workspace structural rules ($workspaceNames) do not accept path filters');
			} else if (!hasFileRule && projectRules.length == 0)
				throw new UsageError('Option "--exclude" leaves no rule of "--only" to run');
			if (projectRules.length > 0 && workspaceTypedRules == null)
				throw new InternalError('Typed workspace lint rules need the typed lint tool');
			var exitStatus = 0;
			// The files first: the other rules then read what --fix wrote.
			if (hasFileRule) {
				var files = WorkspaceFiles.load(workspace, policy);
				if (lintFiles(files.sources(paths), files.manifests(), fileRules, excludedRules, fix, standardLibrary,
					typedRules, files.excludedRules, null, sharedRunner(workspace, sharedRules),
					starter(workspace, policy, startRules)) != 0)
					exitStatus = 1;
			}
			if (hasWorkspaceRule && lintStructure(workspaceRules, workspace, policy ?? workspace) != 0)
				exitStatus = 1;
			if (workspaceTypedRules != null)
				for (rule in projectRules)
					if (workspaceTypedRules(rule, workspace, paths, policy) != 0)
						exitStatus = 1;
			return exitStatus;
		}
		if (policy != null)
			throw new UsageError('Option "--layering" requires "--workspace FILE"');
		if (paths.length == 0) {
			if (pinWire == null && !fix && !all && manifests.length == 0 && onlyTokens.length == 1
				&& onlyTokens[0] == BOUNDARIES && !excludedRules.exists(BOUNDARIES))
				return lintBoundaries([nearestManifest(Paths.join([
					Files.workingDirectory().toString(),
					PackageManifest.TOML_NAME
				]))],
					typedRules, true);
			throw new UsageError("haxeon lint requires at least one file");
		}
		if (pinWire != null) {
			if (!fix || paths.length != 1 || hasOnly || all || hasExclude || manifests.length != 0)
				throw new UsageError("Usage: haxeon lint --fix --pin-wire TYPE FILE");
			pinWireIds(SourceFiles.requireFile(paths[0]), pinWire);
			return 0;
		}

		return lintFiles(SourceFiles.expand(paths), [for (manifest in manifests) SourceFiles.requireFile(manifest)],
			all ? allRules() : hasOnly ? onlyRules : null, excludedRules, fix,
			standardLibrary, typedRules);
	}

	/** Runs the `rules` of `WORKSPACE_RULES`, which read manifests and packages, and returns 1 when one found anything. */
	static function lintStructure(rules:Map<String, Bool>, workspace:String, policy:String):Int {
		var findings:Array<String> = [];
		if (rules.exists("layering"))
			findings = findings.concat(LayeringLint.check(workspace, policy));
		else if (rules.exists("split-packages"))
			findings = findings.concat(LayeringLint.checkSplitPackagesOnly(workspace, policy));
		if (rules.exists("manifest-policy"))
			findings = findings.concat(ManifestPolicyLint.check(workspace, policy));
		if (rules.exists("unused-dependencies"))
			findings = findings.concat(LayeringLint.checkUnusedDependenciesOnly(workspace, policy));
		if (rules.exists("undeclared-dependencies"))
			findings = findings.concat(LayeringLint.checkUndeclaredDependenciesOnly(workspace, policy));
		for (finding in findings)
			println(finding);
		return findings.length > 0 ? 1 : 0;
	}

	/**
	 * Whether `--workspace` lints the workspace's files, each by the rules it enables: with no rule named, with `--all`, and when
	 * no name in `--only` is a rule the typed lint checks over whole projects (`WORKSPACE_TYPED_RULES`). Such a rule, enabled by a
	 * manifest or a group, then checks those files through their projects (`projectRunner`). With such a name, `run` gives the typed
	 * rules the projects as they are, files outside the workspace's directory included, and the others the files.
	 */
	static function lintsWorkspaceFiles(selected:Bool, onlyTokens:Array<String>):Bool {
		if (selected)
			for (token in onlyTokens)
				if (WORKSPACE_TYPED_RULES.indexOf(token) >= 0)
					return false;
		return true;
	}

	/**
	 * Runs a rule of `WORKSPACE_TYPED_RULES` on those of the files given that the workspace's projects reach, each project typed with
	 * all it depends on; the files no project reaches are left to a run on files.
	 */
	static function projectRunner(workspace:String, policy:Null<String>, files:WorkspaceFiles,
			@:escaping typedRules:(rule:String, workspaceFile:String, filterPaths:Array<String>,
		policyFile:Null<String>) -> Int):ProjectRunner {
		var projects:Null<WorkspaceProjects> = null;
		return {select: (rule, enabled) -> {
			var known = projects ?? new WorkspaceProjects(workspace, files);
			projects = known;
			known.select(rule, enabled);
		},
			run: (rule, paths) -> runTyped((name, batch, _) -> typedRules(name, workspace, batch, policy), rule, paths,
			false)};
	}

	/** `start`, for `workspace`. */
	static function starter(workspace:String, policy:Null<String>,
			@:escaping start:Null<(workspaceFile:String, policyFile:Null<String>,
		rules:Array<PlannedRule>) -> Void>):Null<(rules:Array<PlannedRule>) -> Void>
		return start == null ? null : rules -> start(workspace, policy, rules);

	/** `rules`, on files of `workspace`. */
	static function sharedRunner(workspace:String,
			@:escaping rules:Null<(rule:String, workspaceFile:String,
		files:Array<String>) -> Null<Int>>):Null<(rule:String, files:Array<String>) -> Null<Int>>
		return rules == null ? null : (rule, files) -> rules(rule, workspace, files);

	/**
	 * Lints `files`, resolving imports against the source roots of `manifests` besides each file's own project. `cliSelected` is the
	 * command line's rules; without them each file loads `[lint]` from its nearest `haxeon.toml`, falling back to `default`. The
	 * rules `excluded` holds are taken from either, and those `excludedFor` gives for a file from that file. `projectRules` runs the
	 * rules of `WORKSPACE_TYPED_RULES` over the projects of a workspace first, and `typedRules` then has the files it leaves, but
	 * for a rule without a fix to write that `sharedRules` runs on them. `startRules` is told of both before the files are read, unless
	 * a fix may write them.
	 */
	static function lintFiles(files:Array<String>, manifests:Array<String>, cliSelected:Null<Map<String, Bool>>,
			excludedRules:Map<String, Bool>, fix:Bool, standardLibrary:Null<String>,
			typedRules:Null<(rule:String, files:Array<String>, fix:Bool) -> Int>,
			?excludedFor:(path:String) -> Array<String>,
			?projectRules:ProjectRunner, ?sharedRules:(rule:String, files:Array<String>) -> Null<Int>,
			?startRules:(rules:Array<PlannedRule>) -> Void):Int {
		var boundaries = (cliSelected == null || cliSelected.exists(BOUNDARIES)) && !excludedRules.exists(BOUNDARIES);
		if (cliSelected != null)
			for (excluded in excludedRules.keys())
				cliSelected.remove(excluded);

		// When `--fix` targets a single non-fixable rule explicitly, fail with its specific guidance.
		if (fix && cliSelected != null) {
			var single = singleRule(cliSelected);
			if (single != null)
				throwIfUnfixable(single);
		}

		var rulesForFile:Map<String, Map<String, Bool>> = [];
		var manifestLintCache:Map<String, Null<LintManifest>> = [];
		for (path in files) {
			var manifest = nearestManifest(path);
			if (cliSelected != null) {
				rulesForFile.set(path, cliSelected);
			} else {
				var selected:Map<String, Bool>;
				if (manifest != null) {
					var key = HostFiles.absolutePath(manifest);
					var lintManifest:Null<LintManifest>;
					if (manifestLintCache.exists(key))
						lintManifest = manifestLintCache.get(key);
					else {
						lintManifest = PackageManifest.parseLint(key, HostFiles.readText(key));
						manifestLintCache.set(key, lintManifest);
					}
					selected = lintManifest != null ? lintManifest.resolveRules() : ruleMap(LintManifest.DEFAULT_RULES);
				} else {
					selected = ruleMap(LintManifest.DEFAULT_RULES);
				}
				for (excluded in excludedRules.keys())
					selected.remove(excluded);
				rulesForFile.set(path, selected);
			}
			var left = excludedFor == null ? [] : excludedFor(path);
			if (left.length > 0) {
				// A copy: the command line's rules are one map for every file.
				var remaining = (rulesForFile.get(path) ?? []).copy();
				for (rule in left)
					remaining.remove(rule);
				rulesForFile.set(path, remaining);
			}
		}

		function planTyped():Array<TypedPlan> {
			var plans:Array<TypedPlan> = [];
			for (rule in LintRegistry.typedNames(fix)) {
				var ruleFiles = [for (path in files) if ((rulesForFile.get(path) ?? []).exists(rule)) path];
				if (ruleFiles.length == 0)
					continue;
				var selected = projectRules != null && WORKSPACE_TYPED_RULES.indexOf(rule) >= 0
					? projectRules.select(rule, ruleFiles) : {paths: [], rest: ruleFiles};
				plans.push({rule: rule, paths: selected.paths, files: selected.rest});
			}
			return plans;
		}
		// A project that does not resolve fails the command below, once what the files hold is printed.
		var early:Null<Array<TypedPlan>> = null;
		if (startRules != null && !fix && typedRules != null)
			try
				early = planTyped()
			catch (_:Exception) {}
		if (startRules != null && early != null) {
			var planned:Array<PlannedRule> = [];
			for (plan in early) {
				for (batch in argumentBatches(plan.paths))
					planned.push({rule: plan.rule, files: null, paths: batch});
				if (plan.files.length > 0 && sharedRules != null)
					planned.push({rule: plan.rule, files: plan.files, paths: []});
			}
			if (planned.length > 0)
				startRules(planned);
		}

		var command = new LintCommand();
		if (standardLibrary != null)
			command.sharedRoots.push({path: standardLibrary, packagePrefix: null});
		for (manifest in manifests)
			for (root in command.manifestRoots(manifest, []))
				addTo(command.sharedRoots, root);
		var projects = new ProjectFormat(), found = 0, unfixableFound = 0, typedLambdaFiles:Array<String> = [];
		for (path in files) {
			var selected = rulesForFile.get(path) ?? [];
			var rules = LintRegistry.selected(selected, typedRules != null);
			if (rules.length == 0)
				continue;
			var source = HostFiles.readText(path),
				off = LintSuppressions.rulesOff(source),
				active = [for (rule in rules) if (!off.exists(rule.name)) rule],
				known:Null<Array<LintRoot>> = null,
				roots = () -> known ?? (known = command.rootsFor(path, source)),
				context = new LintContext(path, source, active, fix, importPath -> command.resolve(roots(), importPath),
					packagePath -> command.listPackageSymbols(roots(), packagePath)),
				reports:Array<LintReport> = [];
			for (rule in active) {
				var findings = rule.find(context);
				if (findings.length > 0)
					reports.push({rule: rule, findings: findings});
			}
			if (reports.length == 0)
				continue;
			for (report in reports)
				for (finding in report.findings) {
					found++;
					if (finding.unfixable == true)
						unfixableFound++;
					println('$path:${context.file.lineAt(finding.start)}: ${finding.message}');
				}
			if (fix && isFixable(reports))
				fixFile(context, active, reports, selected, projects.forFile(path), typedLambdaFiles);
		}
		// The lambdas only a type can show agree, once the edits above are written and the files read again.
		var typedStatus = 0;
		if (typedLambdaFiles.length > 0 && typedRules != null) {
			var status = runTyped(typedRules, "function-lambda", typedLambdaFiles, true);
			if (status != 0)
				typedStatus = status;
		}
		for (plan in early ?? planTyped()) {
			var rule = plan.rule, ruleFiles = plan.files;
			if (projectRules != null && plan.paths.length > 0 && projectRules.run(rule, plan.paths) != 0)
				typedStatus = 1;
			if (ruleFiles.length == 0)
				continue;
			if (typedRules == null) {
				if (rule == "shared-mutable-static")
					continue;
				throw new InternalError('Rule "$rule" needs the typed lint tool');
			}
			var writes = fix && rule == "missing-import",
				shared = writes || sharedRules == null ? null : sharedRules(rule, ruleFiles),
				status = shared ?? runTyped(typedRules, rule, ruleFiles, writes);
			if (status != 0)
				typedStatus = 1;
		}
		// After the fixes, which can remove the import a boundary was broken by.
		if (boundaries
			&& lintBoundaries([for (path in files) nearestManifest(path)], typedRules,
			cliSelected != null && singleRule(cliSelected) == BOUNDARIES) != 0)
			typedStatus = 1;
		if (typedStatus != 0)
			return 1;
		if (fix)
			return unfixableFound > 0 ? 1 : 0;
		return found > 0 ? 1 : 0;
	}

	/**
	 * Checks the `[[boundaries]]` of each of `manifests` that declares any, and returns 1 when one is broken. `required` when
	 * the command asks for nothing else: it then fails if none declares one.
	 */
	static function lintBoundaries(manifests:Array<Null<String>>,
			typedRules:Null<(rule:String, files:Array<String>, fix:Bool) -> Int>, required:Bool):Int {
		var declaring:Array<String> = [], seen:Map<String, Bool> = [];
		for (manifest in manifests) {
			if (manifest == null || seen.exists(manifest))
				continue;
			seen.set(manifest, true);
			if (PackageManifest.parseBoundaries(manifest, HostFiles.readText(manifest)).length > 0)
				declaring.push(manifest);
		}
		if (declaring.length == 0) {
			if (required)
				throw new UsageError("haxeon lint --only boundaries: no [[boundaries]] in the haxeon.toml of what is linted");
			return 0;
		}
		if (typedRules == null)
			throw new InternalError('Rule "$BOUNDARIES" needs the typed lint tool');
		return runTyped(typedRules, BOUNDARIES, declaring, false);
	}

	/** The most characters of file paths one typed run is given: its process takes them as arguments, which Windows limits to 32767. */
	static inline final TYPED_ARGUMENTS = 24000;

	/** Runs the typed `rule` on `files`, in as many runs as their paths need (`TYPED_ARGUMENTS`), and returns 1 when one fails. */
	static function runTyped(typedRules:(rule:String, files:Array<String>, fix:Bool) -> Int, rule:String,
			files:Array<String>, fix:Bool):Int {
		var status = 0;
		for (batch in argumentBatches(files))
			if (typedRules(rule, batch, fix) != 0)
				status = 1;
		return status;
	}

	/** `files` in as few runs as their paths need (`TYPED_ARGUMENTS`). */
	static function argumentBatches(files:Array<String>):Array<Array<String>> {
		var batches:Array<Array<String>> = [], batch:Array<String> = [], length = 0;
		for (file in files) {
			if (batch.length > 0 && length + file.byteLength() + 3 > TYPED_ARGUMENTS) {
				batches.push(batch);
				batch = [];
				length = 0;
			}
			batch.push(file);
			length += file.byteLength() + 3;
		}
		if (batch.length > 0)
			batches.push(batch);
		return batches;
	}

	/** What `--all` selects. */
	static function allRules():Map<String, Bool>
		return ruleMap((LintManifest.expandRuleOrGroup("all") ?? []).concat([BOUNDARIES]));

	static function splitRuleList(option:String, raw:String):Array<String> {
		var parts = raw.split(",");
		for (part in parts)
			if (part.isEmpty())
				throw new UsageError('Option "$option" requires a rule or group (groups: $GROUPS; rules: ${rulesList()})');
		return parts;
	}

	static function ruleMap(rules:Array<String>):Map<String, Bool> {
		var map:Map<String, Bool> = [];
		for (rule in rules)
			map.set(rule, true);
		return map;
	}

	static function singleRule(selected:Map<String, Bool>):Null<String> {
		var only:Null<String> = null;
		for (rule in selected.keys()) {
			if (only != null)
				return null;
			only = rule;
		}
		return only;
	}

	/** Refuses to fix a rule that has no fix, with what to do about its findings. */
	static function throwIfUnfixable(rule:String):Void {
		var guidance = LintRegistry.guidance(rule);
		if (guidance != null)
			throw new InternalError('Rule "$rule" has no fix: $guidance');
	}

	/** Whether `--fix` rewrites a file with `reports`: one whose findings all stay is not read again. */
	static function isFixable(reports:Array<LintReport>):Bool {
		for (report in reports)
			for (finding in report.findings)
				if (finding.unfixable != true)
					return true;
		return false;
	}

	/**
	 * Rewrites the file of `context` as the rules of `reports` fix it, sorts its imports when `active` has that rule, and formats it
	 * when it was formatted before. A file only whose types show that a lambda may be an arrow joins `typedLambdaFiles`.
	 */
	static function fixFile(context:LintContext, active:Array<LintRule>, reports:Array<LintReport>,
			selected:Map<String, Bool>, config:FormatConfig, typedLambdaFiles:Array<String>):Void {
		var path = context.path,
			wasFormatted = Formatter.format(context.source, config) == context.source,
			edited:String;
		if (needsSteps(reports, selected))
			edited = fixInSteps(context, active, typedLambdaFiles);
		else {
			var edits = new SourceEdits(context.file);
			for (report in reports) {
				writeFixes(report.rule, context, report.findings, edits);
				if (needsTypes(report.findings))
					typedLambdaFiles.push(path);
			}
			edited = edits.apply();
		}
		// Sorted after the removal, which can join two runs or empty one.
		for (rule in active)
			if (rule.name == "import-order") {
				var tokens:Null<compiler.syntax.TokenTable> = try ImportOrder.tokens(path, edited)
					catch (_:Exception) null;
				if (tokens != null)
					edited = ImportOrder.sort(edited, tokens, context.resolve);
			}
		if (wasFormatted)
			edited = Formatter.format(edited, config) ?? edited;
		HostFiles.writeText(path, edited);
	}

	/**
	 * Whether the fixes of a file run one rule after another: those of two rules can overlap, as can those of one whose rewrites
	 * nest. The fixes of one other rule are written together.
	 */
	static function needsSteps(reports:Array<LintReport>, selected:Map<String, Bool>):Bool {
		var fixing = 0;
		for (report in reports) {
			var fix = report.rule.fix;
			if (fix == null || !isFixable([report]))
				continue;
			fixing++;
			if (fixing > 1 || fix.nests == true || (fix.nestsWith != null && selected.exists(fix.nestsWith)))
				return true;
		}
		return false;
	}

	/** The text the fixes of `active` leave, each rule reading what the one before it wrote (`LintFix.step`). */
	static function fixInSteps(context:LintContext, active:Array<LintRule>, typedLambdaFiles:Array<String>):String {
		var edited = context.source;
		for (rule in LintRegistry.inFixOrder(active)) {
			var fix = rule.fix;
			if (fix == null)
				continue;
			var wrote = true;
			while (wrote) {
				var current = context.after(edited, rule),
					findings = rule.find(current),
					edits = new SourceEdits(current.file),
					pick = fix.pick;
				if (needsTypes(findings) && typedLambdaFiles.indexOf(context.path) < 0)
					typedLambdaFiles.push(context.path);
				wrote = writeFixes(rule, current, pick == null ? findings : pick(findings), edits);
				if (wrote)
					edited = edits.apply();
				if (fix.repeats != true)
					break;
			}
		}
		return edited;
	}

	/** Adds the fixes of `findings`, those of `rule` in the file of `context`, to `edits`; whether there were any. */
	static function writeFixes(rule:LintRule, context:LintContext, findings:Array<LintFinding>,
			edits:SourceEdits):Bool {
		var fix = rule.fix, write = fix == null ? null : fix.write;
		if (write != null) {
			if (findings.length > 0)
				write(context, edits);
			return findings.length > 0;
		}
		var wrote = false;
		for (finding in findings)
			for (edit in finding.edits) {
				if (edit.statement == true)
					edits.removeStatement(edit.start, edit.end);
				else
					edits.replace(edit.start, edit.end, edit.text);
				wrote = true;
			}
		return wrote;
	}

	static function needsTypes(findings:Array<LintFinding>):Bool {
		for (finding in findings)
			if (finding.needsTypes == true)
				return true;
		return false;
	}

	static function pinWireIds(path:String, name:String):Void {
		var file = new SourceFile(path, HostFiles.readText(path)),
			tokens = new Lexer(file).tokenize(),
			program = new Parser(tokens).parseProgram();
		var members:Array<{offset:Int, metadata:Array<AstMetadata>}> = [];
		var metadata:Array<AstMetadata> = [], start = -1, service = false;
		for (declaration in program.interfaces)
			if (declaration.name == name) {
				compiler.syntax.RpcServiceDeclaration.validate(declaration, (message, _) -> {
					throw new InternalError(message);
				});
				start = declaration.span.start;
				service = true;
				for (method in declaration.methods)
					members.push({offset: method.span.start, metadata: method.metadata ?? []});
			}
		for (record in program.classes)
			if (record.name == name && record.typeParameters.length == 0 && record.base == null
				&& record.isExtern != true) {
				start = record.span.start;
				metadata = record.metadata;
				for (field in record.fields)
					if (!field.isStatic)
						members.push({offset: (field.declarationSpan ?? field.span).start, metadata: field.metadata});
			}
		for (declaration in program.enums)
			if (declaration.name == name && declaration.typeParameters.length == 0) {
				start = declaration.span.start;
				metadata = declaration.metadata;
				for (constructor in declaration.cases)
					members.push({offset: constructor.span.start, metadata: constructor.metadata});
			}
		for (alias in program.aliases)
			if (alias.name == name && alias.typeParameters.length == 0)
				switch alias.type {
					case AnonymousType(fields):
						start = alias.span.start;
						metadata = alias.metadata;
						for (field in fields)
							members.push({offset: field.span.start, metadata: field.metadata});
					default:
				}
		if (start < 0 || members.length == 0)
			throw new InternalError('Type "$name" must be a nonempty concrete record, enum, or RPC service interface declared in "$path"');

		var numbered = 0;
		for (member in members)
			for (annotation in member.metadata)
				if (annotation.name == "id") {
					numbered++;
					break;
				}
		if (numbered != 0 && numbered != members.length)
			throw new InternalError('Type "$name" mixes named and numbered members');

		var edits:Map<Int, String> = [], marked = service;
		for (annotation in metadata)
			if (annotation.name == "wire")
				marked = true;
		if (!marked) {
			for (index in 0...tokens.length)
				if (tokens[index].offset == start) {
					var declaration = index;
					while (declaration > 0 && switch tokens[declaration - 1].kind {
						case Private | Public: true;
						default: false;
					})
						declaration--;
					edits.set(tokens[declaration].offset, "@:wire ");
					break;
				}
		}
		if (numbered == 0) {
			var index = 0;
			for (memberIndex in 0...members.length) {
				while (tokens[index].offset < members[memberIndex].offset)
					index++;
				var field = index;
				while (field > 0 && switch tokens[field - 1].kind {
					case Question | Final | Var | Function | Public | Private | Inline | Static: true;
					default: false;
				})
					field--;
				edits.set(tokens[field].offset, '@:id(${memberIndex + 1}) ');
			}
		}
		var offsets = [for (offset in edits.keys()) offset];
		if (offsets.length == 0)
			return;
		std.Comparison.sort(offsets);
		var result = new StringBuilder(), cursor = 0;
		for (offset in offsets) {
			result.append(file.slice(cursor, offset));
			result.append(edits.get(offset));
			cursor = offset;
		}
		result.append(file.slice(cursor, file.bytes.length));
		var edited = result.toString(), config = new ProjectFormat().forFile(path);
		if (Formatter.format(file.text, config) == file.text)
			edited = Formatter.format(edited, config) ?? edited;
		HostFiles.writeText(path, edited);
	}

	/** The roots of its own `path` resolves against, before the shared ones: its package root, then its project's source roots. */
	function rootsFor(path:String, source:String):Array<LintRoot> {
		var roots:Array<LintRoot> = [],
			root = ModulePath.packageRoot(Paths.directory(path), ModulePath.declaredPackage(source)),
			manifest = nearestManifest(path);
		if (root != null)
			roots.push({path: root, packagePrefix: null});
		if (manifest != null)
			for (projectRoot in manifestRoots(manifest, []))
				addTo(roots, projectRoot);
		return roots;
	}

	/** The manifest (haxeon.toml) in the file's directory or the nearest one above it. */
	public static function nearestManifest(path:String):Null<String> {
		for (ancestor in Path.of(HostFiles.absolutePath(path)).ancestors().slice(1)) {
			var manifest = PackageManifest.find(ancestor);
			if (manifest != null)
				return manifest;
		}
		return null;
	}

	/** A manifest's source roots and, through its path dependencies, theirs. `visiting` stops a dependency cycle. */
	function manifestRoots(manifest:String, visiting:Array<String>):Array<LintRoot> {
		var key = HostFiles.absolutePath(manifest), cached = projectRoots.get(key);
		if (cached != null)
			return cached;
		if (visiting.indexOf(key) >= 0)
			return [];
		visiting.push(key);
		var roots:Array<LintRoot> = [], directory = Paths.directory(key), raw:Null<JsonObject> = null;
		try
			raw = PackageManifest.decodeResolvedTable(key, HostFiles.readText(key))
		catch (_:Exception) {}
		if (raw != null) {
			var sourceRoots = raw.array("sourceRoots"),
				unscoped = [for (item in raw.array("unscopedSourceRoots") ?? []) item.asText() ?? ""],
				declaredPackage = raw.string("rootPackage"),
				rootPackage = declaredPackage == null || declaredPackage.isEmpty() ? null : declaredPackage;
			for (sourceRoot in sourceRoots == null ? ["src"] : [for (item in sourceRoots) {
				var text = item.asText();
				if (text != null)
					text;
			}]) {
				var prefix = rootPackage != null && unscoped.indexOf(sourceRoot) < 0 ? rootPackage : null;
				addTo(roots, {path: Paths.join([directory, sourceRoot]), packagePrefix: prefix});
			}
			var dependencies = raw.object("dependencies");
			if (dependencies != null)
				for (field in dependencies) {
					var location = PackageManifest.dependencyDirectoryOf(field.value, field.name, key);
					if (location != null) {
						var dependencyManifest = PackageManifest.find(Paths.isAbsolute(location)
							? location : Paths.join([
								directory,
								location
							]));
						if (dependencyManifest != null)
							for (root in manifestRoots(dependencyManifest, visiting))
								addTo(roots, root);
					}
				}
		}
		projectRoots.set(key, roots);
		return roots;
	}

	static function addTo(roots:Array<LintRoot>, root:LintRoot):Void {
		for (existing in roots)
			if (existing.path == root.path && existing.packagePrefix == root.packagePrefix)
				return;
		roots.push(root);
	}

	/**
	 * The module an import names: the longest prefix of the path that is a source file of `roots`, then of the shared roots, and
	 * the type after it.
	 */
	function resolve(roots:Array<LintRoot>, importPath:String):Null<ImportTarget> {
		var parts = importPath.split("."), count = parts.length;
		while (count > 0) {
			var program = moduleIn(roots, parts, count) ?? sharedModule(parts, count);
			if (program != null) {
				var member = count < parts.length ? parts[count] : null;
				return count < parts.length - 1 ? null : {program: program, member: member};
			}
			count--;
		}
		return null;
	}

	function sharedModule(parts:Array<String>, count:Int):Null<AstProgram> {
		var name = parts.slice(0, count).join(".");
		if (sharedModules.exists(name))
			return sharedModules.get(name);
		var program = moduleIn(sharedRoots, parts, count);
		sharedModules.set(name, program);
		return program;
	}

	/** The module the first `count` of `parts` name in the first of `roots` that holds it. */
	function moduleIn(roots:Array<LintRoot>, parts:Array<String>, count:Int):Null<AstProgram> {
		var module = parts.slice(0, count).join("/") + ".hx";
		for (root in roots) {
			var base = root.path == "" ? "." : root.path;
			var program = load(Paths.join([base, module]));
			if (program == null && root.packagePrefix != null) {
				var prefixParts = root.packagePrefix.split(".");
				if (count > prefixParts.length && startsWithSegments(parts, prefixParts)) {
					var stripped = parts.slice(prefixParts.length, count).join("/") + ".hx";
					program = load(Paths.join([base, stripped]));
				}
			}
			if (program != null)
				return program;
		}
		return null;
	}

	static function startsWithSegments(parts:Array<String>, prefix:Array<String>):Bool {
		for (index in 0...prefix.length)
			if (parts[index] != prefix[index])
				return false;
		return true;
	}

	/**
	 * Resolves all exported symbols of a wildcard package (`import a.b.*;`) or module (`import a.b.Mod.*;`)
	 * across `roots` and `sharedRoots`, returning `simpleName => fullImportPath`, or `null` if not found.
	 */
	function listPackageSymbols(roots:Array<LintRoot>, pkgPath:String):Null<Map<String, String>> {
		var parts = pkgPath.split(".");
		var out:Map<String, String> = [];
		var foundAny = false;
		// 1. Check module-level wildcard (`import a.b.Mod.*;`).
		var modProgram = moduleIn(roots, parts, parts.length) ?? sharedModule(parts, parts.length);
		if (modProgram != null) {
			foundAny = true;
			addModuleExportedSymbols(modProgram, pkgPath, null, out, true);
		}
		// 2. Check package-level wildcard (`import a.b.*;`) across project roots and shared roots.
		inline function scanRoot(root:LintRoot):Void {
			var dirs = packageDirsInRoot(root, parts);
			for (dir in dirs) {
				var cacheKey = dir + "\u0001" + pkgPath;
				var cached = dirSymbols.get(cacheKey);
				if (cached == null) {
					cached = [];
					if (HostFiles.exists(dir) && HostFiles.isDirectory(dir)) {
						for (entry in HostFiles.readDirectory(dir)) {
							if (!entry.endsWith(".hx"))
								continue;
							var full = Paths.join([dir, entry]);
							if (HostFiles.isDirectory(full))
								continue;
							var modName = entry.removeSuffix(".hx");
							var program = load(full);
							if (program != null)
								addModuleExportedSymbols(program, '$pkgPath.$modName', modName, cached, false);
							else if (!cached.exists(modName))
								cached.set(modName, '$pkgPath.$modName');
						}
					}
					dirSymbols.set(cacheKey, cached);
				}
				for (sym => fullPath in cached) {
					foundAny = true;
					if (!out.exists(sym))
						out.set(sym, fullPath);
				}
			}
		}
		for (root in roots)
			scanRoot(root);
		for (root in sharedRoots)
			scanRoot(root);
		return foundAny ? out : null;
	}

	static function packageDirsInRoot(root:LintRoot, parts:Array<String>):Array<String> {
		var base = root.path == "" ? "." : root.path;
		var dirs:Array<String> = [Paths.join([base, parts.join("/")])];
		if (root.packagePrefix != null) {
			var prefixParts = root.packagePrefix.split(".");
			if (parts.length >= prefixParts.length && startsWithSegments(parts, prefixParts)) {
				var stripped = parts.slice(prefixParts.length).join("/");
				var prefixedDir = stripped.isEmpty() ? base : Paths.join([base, stripped]);
				if (dirs.indexOf(prefixedDir) < 0)
					dirs.push(prefixedDir);
			}
		}
		return dirs;
	}

	static function addModuleExportedSymbols(program:AstProgram, moduleImportPath:String,
			primaryName:Null<String>, out:Map<String, String>, includeMembers:Bool):Void {
		inline function regType(name:String):Void {
			if (name == null || name.isEmpty())
				return;
			var full = primaryName != null && name == primaryName ? moduleImportPath : '$moduleImportPath.$name';
			if (!out.exists(name))
				out.set(name, full);
		}
		for (cls in program.classes) {
			regType(cls.name);
			if (includeMembers) {
				for (field in cls.fields)
					if (field.isStatic && field.visibility != compiler.syntax.Ast.AstVisibility.Private)
						out.set(field.name, '$moduleImportPath.${field.name}');
				for (method in cls.methods)
					if (method.isStatic && method.visibility != compiler.syntax.Ast.AstVisibility.Private)
						out.set(method.name, '$moduleImportPath.${method.name}');
			}
		}
		for (iface in program.interfaces)
			regType(iface.name);
		for (en in program.enums) {
			regType(en.name);
			if (includeMembers)
				for (c in en.cases)
					out.set(c.name, '$moduleImportPath.${c.name}');
		}
		for (ab in program.abstracts) {
			regType(ab.name);
			if (includeMembers) {
				for (field in ab.fields)
					if (field.isStatic && field.visibility != compiler.syntax.Ast.AstVisibility.Private)
						out.set(field.name, '$moduleImportPath.${field.name}');
				for (method in ab.methods)
					if (method.isStatic && method.visibility != compiler.syntax.Ast.AstVisibility.Private)
						out.set(method.name, '$moduleImportPath.${method.name}');
			}
		}
		for (alias in program.aliases)
			regType(alias.name);
		if (program.dimensions != null)
			for (dim in program.dimensions)
				regType(dim.name);
		for (fn in program.functions)
			if (fn.visibility != compiler.syntax.Ast.AstVisibility.Private) {
				var full = '$moduleImportPath.${fn.name}';
				if (!out.exists(fn.name))
					out.set(fn.name, full);
			}
	}

	function load(path:String):Null<AstProgram> {
		if (programs.exists(path))
			return programs.get(path);
		var program:Null<AstProgram> = null;
		if (HostFiles.exists(path) && !HostFiles.isDirectory(path))
			try
				program =
					new Parser(new Lexer(new SourceFile(path, HostFiles.readText(path))).tokenize()).parseProgram()
			catch (_:Exception) {}
		programs.set(path, program);
		return program;
	}
}
