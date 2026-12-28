package lint;

import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.core.UsageError;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.formatter.Formatter;
import compiler.formatter.ProjectFormat;
import compiler.modules.ModulePath;
import compiler.service.FunctionLambdas;
import compiler.service.ImportOrder;
import compiler.service.ObjectInitializers;
import compiler.service.RedundantArgumentNames;
import compiler.service.RedundantBooleans;
import compiler.service.ResizeToEmpty;
import compiler.service.SharedMutableStatics;
import compiler.service.SourceEdits;
import compiler.service.UnusedImports;
import compiler.service.UnusedImports.ImportTarget;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import haxe.io.Path;
import lint.BugPreventionLint.BraceFinding;
import lint.ClassViewLint.ClassView;
import lint.NullIdiomsLint.NullIdiomFinding;
import lint.StdlibIdiomsLint.StdlibFinding;
import project.PackageManifest;
import project.PackageManifest.LintManifest;
import sys.FileSystem;
import sys.io.File;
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
 *   `integer-text`, `missing-import`, `shadowed-local`).
 * - `all` (`--all` or `--only all`): `default` + `style` + `correctness` (excludes workspace-only rules and opt-in rules).
 *
 * When neither `--only` nor `--all` is passed on the CLI, `[lint]` in the nearest `haxeon.toml` (`preset`, `enable`,
 * `disable`) configures the active rules, with any CLI `--exclude` removing rules on top.
 *
 * A file turns a syntax rule (or group) off for itself with `// @lint:off RULE` (`rulesOff`).
 *
 * `--workspace FILE` lints a whole workspace in one pass: every `.hx` file below the workspace file's directory but those its
 * `[lint]` `exclude` and `excludeFiles` leave out (`workspace.WorkspaceFiles`), each as if it were named here, with every manifest of the
 * workspace given with `--manifest`. `[lint.excludeFilesByRule]` takes single rules from the files it lists. PATHs then narrow the pass to the files they name or hold.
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
		return LintManifest.FILE_RULES.concat(LintManifest.WORKSPACE_RULES).join(", ");

	static final WORKSPACE_TYPED_RULES = compiler.driver.CompilerServerProtocol.LINT_RULES.concat(["unreachable"]);

	/** Typed rules in check order (report mode). */
	static final TYPED_RULES_ORDER = [
		"unbound-local",
		"unreachable",
		"throw-non-exception",
		"integer-text",
		"no-typedef-mutation",
		"discarded-result",
		"unclosed-disposable",
		"undisposed-field",
		"mutex-defer-release",
		"shared-mutable-static",
		"module-namespace",
		"missing-import"
	];

	/** Typed rules in fix order (`missing-import` first so newly added imports let subsequent typed checks type). */
	static final TYPED_RULES_FIX_ORDER = [
		"missing-import",
		"unbound-local",
		"unreachable",
		"throw-non-exception",
		"integer-text",
		"no-typedef-mutation",
		"discarded-result",
		"unclosed-disposable",
		"undisposed-field",
		"mutex-defer-release",
		"shared-mutable-static",
		"module-namespace"
	];

	/**
	 * Lints the files `arguments` names. `typedRules` runs a typed rule on the expanded files and returns its status: the
	 * command line runs them in a program that links the compiler (its `lint` role, or the `LintMain` tool), a test in its own
	 * process. `workspaceTypedRules` runs a read-only typed rule across a workspace manifest (`--workspace FILE`), on the files its
	 * paths name or hold when there are any.
	 */
	public static function run(arguments:Array<String>, ?standardLibrary:String,
			?typedRules:(rule:String, files:Array<String>, fix:Bool) -> Int,
			?workspaceTypedRules:(rule:String, workspaceFile:String, filterPaths:Array<String>,
		policyFile:Null<String>) -> Int):Int {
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
					if (LintManifest.WORKSPACE_RULES.indexOf(part) >= 0) {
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
			} else if (StringTools.startsWith(argument, "-"))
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
				all ? ruleMap(LintManifest.expandRuleOrGroup("all") ?? []) : hasOnly ? onlyRules : null, excludedRules,
				fix,
				standardLibrary, typedRules, files.excludedRules,
				workspaceTypedRules == null ? null : projectRunner(workspace, policy, files, workspaceTypedRules));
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
			for (rule in TYPED_RULES_ORDER)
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
					typedRules, files.excludedRules) != 0)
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
		if (paths.length == 0)
			throw new UsageError("haxeon lint requires at least one file");
		if (pinWire != null) {
			if (!fix || paths.length != 1 || hasOnly || all || hasExclude || manifests.length != 0)
				throw new UsageError("Usage: haxeon lint --fix --pin-wire TYPE FILE");
			pinWireIds(SourceFiles.requireFile(paths[0]), pinWire);
			return 0;
		}

		return lintFiles(SourceFiles.expand(paths), [for (manifest in manifests) SourceFiles.requireFile(manifest)],
			all ? ruleMap(LintManifest.expandRuleOrGroup("all") ?? []) : hasOnly ? onlyRules : null, excludedRules, fix,
			standardLibrary, typedRules);
	}

	/** Runs the `rules` of `WORKSPACE_RULES`, which read manifests and packages, and returns 1 when one found anything. */
	static function lintStructure(rules:Map<String, Bool>, workspace:String, policy:String):Int {
		var findings:Array<String> = [];
		if (rules.exists("layering"))
			findings = findings.concat(LayeringLint.check(workspace, policy));
		else if (rules.exists("split-packages"))
			findings = findings.concat(LayeringLint.checkSplitPackagesOnly(workspace, policy));
		if (rules.exists("no-compat"))
			findings = findings.concat(NoCompatLint.check(workspace, policy));
		if (rules.exists("manifest-policy"))
			findings = findings.concat(ManifestPolicyLint.check(workspace, policy));
		if (rules.exists("unused-dependencies"))
			findings = findings.concat(LayeringLint.checkUnusedDependenciesOnly(workspace, policy));
		if (rules.exists("undeclared-dependencies"))
			findings = findings.concat(LayeringLint.checkUndeclaredDependenciesOnly(workspace, policy));
		for (finding in findings)
			Sys.println(finding);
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
	 * all it depends on, and returns the status and the files no project reaches, which are left to a run on files.
	 */
	static function projectRunner(workspace:String, policy:Null<String>, files:WorkspaceFiles,
			@:escaping typedRules:(rule:String, workspaceFile:String, filterPaths:Array<String>,
		policyFile:Null<String>) -> Int):(rule:String, files:Array<String>) -> {
			status:Int,
			rest:Array<String>
		} {
		var projects:Null<WorkspaceProjects> = null;
		return (rule, enabled) -> {
			var known = projects ?? new WorkspaceProjects(workspace, files);
			projects = known;
			var selected = known.select(rule, enabled);
			return {
				status: runTyped((name, paths, _) -> typedRules(name, workspace, paths, policy), rule, selected.paths,
					false),
				rest: selected.rest
			};
		};
	}

	/**
	 * Lints `files`, resolving imports against the source roots of `manifests` besides each file's own project. `cliSelected` is the
	 * command line's rules; without them each file loads `[lint]` from its nearest `haxeon.toml`, falling back to `default`. The
	 * rules `excluded` holds are taken from either, and those `excludedFor` gives for a file from that file. `projectRules` runs the
	 * rules of `WORKSPACE_TYPED_RULES` over the projects of a workspace first, and `typedRules` then has the files it leaves.
	 */
	static function lintFiles(files:Array<String>, manifests:Array<String>, cliSelected:Null<Map<String, Bool>>,
			excludedRules:Map<String, Bool>, fix:Bool, standardLibrary:Null<String>,
			typedRules:Null<(rule:String, files:Array<String>, fix:Bool) -> Int>,
			?excludedFor:(path:String) -> Array<String>,
			?projectRules:(rule:String, files:Array<String>) -> {status:Int, rest:Array<String>}):Int {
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
		var manifestCompatHaxeCache:Map<String, Bool> = [];
		var fileCompatHaxe:Map<String, Bool> = [];
		for (path in files) {
			var manifest = nearestManifest(path);
			var compatHaxe = false;
			if (manifest != null) {
				var key = FileSystem.absolutePath(manifest);
				if (manifestCompatHaxeCache.exists(key))
					compatHaxe = manifestCompatHaxeCache.get(key) ?? false;
				else {
					compatHaxe = isManifestCompatHaxe(key);
					manifestCompatHaxeCache.set(key, compatHaxe);
				}
			}
			fileCompatHaxe.set(path, compatHaxe);
			if (cliSelected != null) {
				rulesForFile.set(path, cliSelected);
			} else {
				var selected:Map<String, Bool>;
				if (manifest != null) {
					var key = FileSystem.absolutePath(manifest);
					var lintManifest:Null<LintManifest>;
					if (manifestLintCache.exists(key))
						lintManifest = manifestLintCache.get(key);
					else {
						lintManifest = PackageManifest.parseLint(key, File.getContent(key));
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

		var command = new LintCommand();
		if (standardLibrary != null)
			command.sharedRoots.push({path: standardLibrary, packagePrefix: null});
		for (manifest in manifests)
			for (root in command.manifestRoots(manifest, []))
				addTo(command.sharedRoots, root);
		var projects = new ProjectFormat(), found = 0, unfixableFound = 0, typedLambdaFiles:Array<String> = [];
		for (path in files) {
			var selected = rulesForFile.get(path) ?? [];
			var checkUnused = selected.exists("unused-imports"),
				checkOrder = selected.exists("import-order"),
				checkArguments = selected.exists("redundant-argument-name"),
				checkLambdas = selected.exists("function-lambda"),
				checkResize = selected.exists("resize-to-empty"),
				checkBooleans = selected.exists("redundant-boolean"),
				checkInitializers = selected.exists("object-initializer"),
				checkStatics = typedRules == null && selected.exists("shared-mutable-static"),
				checkClassViews = selected.exists("class-view"),
				checkFinals = selected.exists("prefer-final"),
				checkShadows = selected.exists("shadowed-local"),
				checkLegacyProperties = selected.exists("legacy-property"),
				checkRedundantNew = selected.exists("redundant-new"),
				checkEscapingMetadata = selected.exists("escaping-metadata"),
				checkObjectInitShorthand = selected.exists("object-init-shorthand"),
				checkConstructorParams = selected.exists("constructor-params"),
				checkSingleArmSwitch = selected.exists("single-arm-switch"),
				checkResultTry = selected.exists("result-try"),
				checkCatchException = selected.exists("catch-exception"),
				checkCatchString = selected.exists("catch-string"),
				checkUnwrapInTry = selected.exists("unwrap-in-try"),
				checkSilentCatch = selected.exists("silent-catch"),
				checkCatchCleanupDefer = selected.exists("catch-cleanup-defer"),
				checkNoUnsafeCast = selected.exists("no-unsafe-cast"),
				checkNoDynamic = selected.exists("no-dynamic"),
				checkNoUntyped = selected.exists("no-untyped"),
				checkNoNullSafetyOff = selected.exists("no-null-safety-off"),
				checkDisposableInterface = selected.exists("disposable-interface"),
				checkNanComparison = selected.exists("nan-comparison"),
				checkDuplicateBranch = selected.exists("duplicate-branch"),
				checkMathRoundOverflow = selected.exists("math-round-overflow"),
				checkNullCoalesce = selected.exists("prefer-null-coalesce"),
				checkSafeNav = selected.exists("prefer-safe-navigation"),
				checkSingleVar = selected.exists("single-declarator-per-var"),
				checkModernFnType = selected.exists("modern-function-type"),
				checkStdlibMethods = selected.exists("prefer-stdlib-methods"),
				checkInlineFinal = selected.exists("prefer-inline-final"),
				checkRedundantOptParam = selected.exists("redundant-optional-param"),
				checkSamePkgImport = selected.exists("redundant-same-package-import"),
				checkQualifiedName = selected.exists("redundant-qualified-name"),
				checkArrayPredicates = selected.exists("prefer-array-predicate-helpers"),
				checkStdComparison = selected.exists("prefer-std-comparison"),
				checkMapKvIter = selected.exists("prefer-map-key-value-iter"),
				checkMapDoubleLookup = selected.exists("map-double-lookup"),
				checkRedundantElse = selected.exists("redundant-else-after-jump"),
				checkMathSqrt = selected.exists("prefer-math-sqrt"),
				checkInlineArrayContains = selected.exists("inline-array-contains"),
				checkOrphanedDoc = selected.exists("orphaned-doc-comment"),
				checkUnusedParam = selected.exists("unused-parameter"),
				checkMutateIter = selected.exists("mutate-collection-during-iteration"),
				checkIdentityTernary = selected.exists("identity-ternary"),
				checkControlBraces = selected.exists("consistent-control-braces"),
				checkMixedLogical = selected.exists("mixed-logical-operators"),
				checkNoPrivateAccess = selected.exists("no-private-access"),
				checkNoAccessEscape = selected.exists("no-access-escape"),
				checkNoAllowEscape = selected.exists("no-allow-escape"),
				checkNoUnwrap = selected.exists("no-unwrap"),
				checkNoCheckedCast = selected.exists("no-checked-cast"),
				checkNoNestedTernary = selected.exists("no-nested-ternary"),
				checkNoWildcardImport = selected.exists("no-wildcard-import"),
				checkNoChainedAssign = selected.exists("no-chained-assignment"),
				checkMaxParams = selected.exists("max-parameters"),
				checkMaxFnLines = selected.exists("max-function-lines"),
				checkMaxNesting = selected.exists("max-nesting-depth"),
				checkSentinelExtrema = selected.exists("sentinel-extrema-literal"),
				compatHaxe = fileCompatHaxe.get(path) ?? false;
			if (!checkUnused && !checkOrder && !checkArguments && !checkLambdas && !checkResize && !checkBooleans
				&& !checkInitializers && !checkStatics && !checkClassViews && !checkFinals && !checkShadows
				&& !checkLegacyProperties && !checkRedundantNew && !checkEscapingMetadata && !checkObjectInitShorthand
				&& !checkConstructorParams && !checkSingleArmSwitch && !checkResultTry && !checkCatchException
				&& !checkCatchString && !checkUnwrapInTry && !checkSilentCatch && !checkCatchCleanupDefer
				&& !checkNoUnsafeCast && !checkNoDynamic && !checkNoUntyped && !checkNoNullSafetyOff
				&& !checkDisposableInterface && !checkNanComparison && !checkDuplicateBranch
				&& !checkMathRoundOverflow
				&& !checkNullCoalesce && !checkSafeNav && !checkSingleVar && !checkModernFnType
				&& !checkStdlibMethods && !checkInlineFinal && !checkRedundantOptParam && !checkSamePkgImport
				&& !checkQualifiedName && !checkArrayPredicates && !checkStdComparison && !checkMapKvIter
				&& !checkMapDoubleLookup && !checkRedundantElse
				&& !checkMathSqrt && !checkInlineArrayContains && !checkOrphanedDoc && !checkUnusedParam
				&& !checkMutateIter && !checkIdentityTernary && !checkControlBraces && !checkMixedLogical
				&& !checkNoPrivateAccess && !checkNoAccessEscape && !checkNoAllowEscape && !checkNoUnwrap
				&& !checkNoCheckedCast
				&& !checkNoNestedTernary && !checkNoWildcardImport && !checkNoChainedAssign && !checkMaxParams
				&& !checkMaxFnLines && !checkMaxNesting && !checkSentinelExtrema)
				continue;

			var source = File.getContent(path), file = new SourceFile(path, source);
			// Unused imports read the raw tokens: with directives blanked out, an import used only in an inactive branch would look
			// unused, so a file the raw lexer rejects (it has `#if`) is not judged. Order reads through the directives.
			var tokens:Null<Array<compiler.syntax.Token>> = checkUnused
				? (try new Lexer(file).tokenize() catch (_:haxe.Exception) null) : null;
			var orderTokens:Null<Array<compiler.syntax.Token>> = checkOrder
				? (try ImportOrder.tokens(path, source) catch (_:haxe.Exception) null) : null;
			var roots = (checkUnused || checkOrder || (checkNoWildcardImport && fix))
				? command.rootsFor(path, source) : [],
				resolve = (importPath:String) -> command.resolve(roots, importPath),
				off = rulesOff(source);
			var unused = (checkUnused && !off.exists("unused-imports")
				&& tokens != null) ? UnusedImports.find(compiler.syntax.TokenTable.ofTokens(tokens), resolve) : [];
			var unordered = orderTokens != null && !off.exists("import-order") ? ImportOrder.find(source, orderTokens,
				resolve).filter(block -> block.sorted != null) : [];
			var code:Null<Array<compiler.formatter.FormatToken>> = (checkArguments || checkResize || checkBooleans
				|| checkInitializers || checkStatics || checkClassViews || checkLegacyProperties || checkRedundantNew
				|| checkEscapingMetadata || checkObjectInitShorthand || checkConstructorParams || checkSingleArmSwitch
				|| checkResultTry || checkCatchException || (checkCatchString && !compatHaxe) || checkNoUntyped
				|| checkSingleVar || checkModernFnType || checkInlineFinal || checkRedundantOptParam
				|| checkSamePkgImport || checkQualifiedName || checkRedundantElse || checkControlBraces
				|| checkNoPrivateAccess
				|| checkNoAccessEscape || checkNoAllowEscape || checkNoWildcardImport)
				? (try FormatTokenTools.code(path, source) catch (_:haxe.Exception) null) : null;
			var redundant = (checkArguments && !off.exists("redundant-argument-name")
				&& code != null) ? RedundantArgumentNames.find(code) : [];
			var lambdas = checkLambdas && !off.exists("function-lambda")
				? (try FunctionLambdas.find(path, source) catch (_:haxe.Exception) []) : [];
			var emptied = checkResize && !off.exists("resize-to-empty") && code != null ? ResizeToEmpty.find(code) : [];
			var booleans = (checkBooleans && !off.exists("redundant-boolean")
				&& code != null) ? RedundantBooleans.find(code, source) : [];
			var initializers = (checkInitializers && !off.exists("object-initializer")
				&& code != null) ? ObjectInitializers.find(code, source) : [];
			var statics = (checkStatics && !off.exists("shared-mutable-static")
				&& code != null) ? SharedMutableStatics.find(code) : [];
			var classViews = (checkClassViews && !off.exists("class-view")
				&& code != null) ? ClassViewLint.find(code) : [];
			var legacyProperties = (checkLegacyProperties && !off.exists("legacy-property")
				&& code != null) ? LegacyPropertyLint.find(code) : [];
			var redundantNews = (checkRedundantNew && !off.exists("redundant-new")
				&& code != null) ? RedundantNewLint.find(code, source) : [];
			var escapingMetas = (checkEscapingMetadata && !off.exists("escaping-metadata")
				&& code != null) ? EscapingMetadataLint.find(code) : [];
			var objectInitShorthands = (checkObjectInitShorthand && !off.exists("object-init-shorthand")
				&& code != null) ? ObjectInitShorthandLint.find(code, source) : [];
			var constructorParams = (checkConstructorParams && !off.exists("constructor-params")
				&& code != null) ? ConstructorParamsLint.find(path, source, code) : [];
			var singleArmSwitches = (checkSingleArmSwitch && !off.exists("single-arm-switch")
				&& code != null) ? SingleArmSwitchLint.find(path, source, code) : [];
			var resultTrySwitches = (checkResultTry && !off.exists("result-try")
				&& code != null) ? ResultTryLint.find(path, source, code) : [];
			var catchExceptions = (checkCatchException && !off.exists("catch-exception")
				&& code != null) ? CatchExceptionLint.find(code) : [];
			var catchStrings = (checkCatchString && !compatHaxe && !off.exists("catch-string")
				&& code != null) ? CatchStringLint.find(path, source, code) : [];
			var needsErrorAst = (checkUnwrapInTry && !off.exists("unwrap-in-try"))
				|| (checkSilentCatch && !off.exists("silent-catch"))
				|| (checkCatchCleanupDefer && !off.exists("catch-cleanup-defer"))
				|| (checkNoUnsafeCast && !off.exists("no-unsafe-cast"))
				|| (checkNoDynamic && !off.exists("no-dynamic"))
				|| (checkNoUntyped && !off.exists("no-untyped"))
				|| (checkNoNullSafetyOff && !off.exists("no-null-safety-off"))
				|| (checkDisposableInterface && !off.exists("disposable-interface"))
				|| (checkNanComparison && !off.exists("nan-comparison"))
				|| (checkDuplicateBranch && !off.exists("duplicate-branch"))
				|| (checkMathRoundOverflow && !off.exists("math-round-overflow"))
				|| (checkNullCoalesce && !off.exists("prefer-null-coalesce"))
				|| (checkSafeNav && !off.exists("prefer-safe-navigation"))
				|| (checkStdlibMethods && !compatHaxe && !off.exists("prefer-stdlib-methods"))
				|| (checkArrayPredicates && !off.exists("prefer-array-predicate-helpers"))
				|| (checkStdComparison && !off.exists("prefer-std-comparison"))
				|| (checkMapKvIter && !off.exists("prefer-map-key-value-iter"))
				|| (checkMapDoubleLookup && !off.exists("map-double-lookup"))
				|| (checkMathSqrt && !off.exists("prefer-math-sqrt"))
				|| (checkInlineArrayContains && !off.exists("inline-array-contains"))
				|| (checkUnusedParam && !off.exists("unused-parameter"))
				|| (checkMutateIter && !off.exists("mutate-collection-during-iteration"))
				|| (checkIdentityTernary && !off.exists("identity-ternary"))
				|| (checkMixedLogical && !off.exists("mixed-logical-operators"))
				|| (checkNoUnwrap && !off.exists("no-unwrap"))
				|| (checkNoCheckedCast && !off.exists("no-checked-cast"))
				|| (checkNoNestedTernary && !off.exists("no-nested-ternary"))
				|| (checkNoChainedAssign && !off.exists("no-chained-assignment"))
				|| (checkMaxParams && !off.exists("max-parameters"))
				|| (checkMaxFnLines && !off.exists("max-function-lines"))
				|| (checkMaxNesting && !off.exists("max-nesting-depth"))
				|| (checkSentinelExtrema && !off.exists("sentinel-extrema-literal"));
			var errorProgram = needsErrorAst ? UnwrapInTryLint.parseProgram(file) : null;
			var unwrapInTries = (checkUnwrapInTry && !off.exists("unwrap-in-try")
				&& errorProgram != null) ? UnwrapInTryLint.findInProgram(errorProgram) : [];
			var silentCatches = (checkSilentCatch && !off.exists("silent-catch")
				&& errorProgram != null) ? SilentCatchLint.findInProgram(file, errorProgram) : [];
			var catchCleanupDefers = (checkCatchCleanupDefer && !off.exists("catch-cleanup-defer")
				&& errorProgram != null) ? CatchCleanupDeferLint.findInProgram(file, errorProgram) : [];
			var unsafeCasts = (checkNoUnsafeCast && !off.exists("no-unsafe-cast")
				&& errorProgram != null) ? NoUnsafeCastLint.findInProgram(errorProgram) : [];
			var dynamicTypes = (checkNoDynamic && !off.exists("no-dynamic")
				&& errorProgram != null) ? NoDynamicLint.findInProgram(errorProgram) : [];
			var untypedUses = checkNoUntyped && !off.exists("no-untyped")
				? NoUntypedLint.find(path, source, errorProgram, code) : [];
			var nullSafetyOffs = (checkNoNullSafetyOff && !off.exists("no-null-safety-off")
				&& errorProgram != null) ? NoNullSafetyOffLint.findInProgram(errorProgram) : [];
			var missingDisposables = (checkDisposableInterface && !off.exists("disposable-interface")
				&& errorProgram != null) ? DisposableInterfaceLint.findInProgram(file, errorProgram) : [];
			var nanComparisons = (checkNanComparison && !off.exists("nan-comparison")
				&& errorProgram != null) ? NanComparisonLint.findInProgram(errorProgram) : [];
			var duplicateBranches = (checkDuplicateBranch && !off.exists("duplicate-branch")
				&& errorProgram != null) ? DuplicateBranchLint.findInProgram(errorProgram) : [];
			var mathRoundOverflows = (checkMathRoundOverflow && !off.exists("math-round-overflow")
				&& errorProgram != null) ? MathRoundOverflowLint.findInProgram(errorProgram) : [];
			var nullIdioms = (errorProgram != null && ((checkNullCoalesce && !off.exists("prefer-null-coalesce"))
				|| (checkSafeNav && !off.exists("prefer-safe-navigation"))))
				? NullIdiomsLint.findInProgram(file, errorProgram,
				checkNullCoalesce && !off.exists("prefer-null-coalesce"),
				checkSafeNav && !off.exists("prefer-safe-navigation"))
				: {coalesce: [], safeNav: []};
			var nullCoalesces = nullIdioms.coalesce;
			var safeNavs = nullIdioms.safeNav;
			var singleVars = (checkSingleVar && !off.exists("single-declarator-per-var")
				&& code != null) ? StyleIdiomsLint.findSingleDeclaratorPerVar(code, source) : [];
			var modernFnTypes = (checkModernFnType && !off.exists("modern-function-type")
				&& code != null) ? StyleIdiomsLint.findModernFunctionType(code, source) : [];
			var inlineFinals = (checkInlineFinal && !off.exists("prefer-inline-final")
				&& code != null) ? StyleIdiomsLint.findPreferInlineFinal(code) : [];
			var redundantOptParams = (checkRedundantOptParam && !off.exists("redundant-optional-param")
				&& code != null) ? StyleIdiomsLint.findRedundantOptionalParam(code, source) : [];
			var samePkgImports = (checkSamePkgImport && !off.exists("redundant-same-package-import")
				&& code != null) ? StyleIdiomsLint.findRedundantSamePackageImports(code, source, path) : [];
			var qualifiedNames = (checkQualifiedName && !off.exists("redundant-qualified-name")
				&& code != null) ? StyleIdiomsLint.findRedundantQualifiedNames(code, source) : [];
			var redundantElses = (checkRedundantElse && !off.exists("redundant-else-after-jump")
				&& code != null) ? StyleIdiomsLint.findRedundantElseAfterJump(code, source) : [];
			var stdlibWalk = (errorProgram != null && ((checkStdlibMethods && !compatHaxe
				&& !off.exists("prefer-stdlib-methods"))
				|| (checkArrayPredicates && !off.exists("prefer-array-predicate-helpers"))
				|| (checkStdComparison && !off.exists("prefer-std-comparison"))
				|| (checkMapKvIter && !off.exists("prefer-map-key-value-iter"))
				|| (checkMapDoubleLookup && !off.exists("map-double-lookup"))
				|| (checkMathSqrt && !off.exists("prefer-math-sqrt"))
				|| (checkInlineArrayContains && !off.exists("inline-array-contains"))))
				? StdlibIdiomsLint.findInProgram(file, errorProgram,
				checkStdlibMethods && !compatHaxe && !off.exists("prefer-stdlib-methods"),
				checkArrayPredicates && !off.exists("prefer-array-predicate-helpers"),
				checkStdComparison && !off.exists("prefer-std-comparison"),
				checkMapKvIter && !off.exists("prefer-map-key-value-iter"),
				checkMathSqrt && !off.exists("prefer-math-sqrt"),
				checkInlineArrayContains && !off.exists("inline-array-contains"),
				checkMapDoubleLookup && !off.exists("map-double-lookup"))
				: null;
			var stdlibMethods = stdlibWalk != null ? stdlibWalk.stdlibFindings : [];
			var arrayPredicates = stdlibWalk != null ? stdlibWalk.predicateFindings : [];
			var stdComparisons = stdlibWalk != null ? stdlibWalk.comparisonFindings : [];
			var mapKvIters = stdlibWalk != null ? stdlibWalk.mapKvFindings : [];
			var mapDoubleLookups = stdlibWalk != null ? stdlibWalk.mapDoubleLookupFindings : [];
			var mathSqrts = stdlibWalk != null ? stdlibWalk.sqrtFindings : [];
			var inlineArrayContains = stdlibWalk != null ? stdlibWalk.inlineContainsFindings : [];
			var orphanedDocs = checkOrphanedDoc && !off.exists("orphaned-doc-comment")
				? BugPreventionLint.findOrphanedDocComments(path, source) : [];
			var unusedParams = (checkUnusedParam && !off.exists("unused-parameter")
				&& errorProgram != null) ? BugPreventionLint.findUnusedParameters(errorProgram, file) : [];
			var bugWalk = (errorProgram != null
				&& ((checkMutateIter && !off.exists("mutate-collection-during-iteration"))
				|| (checkIdentityTernary && !off.exists("identity-ternary"))
				|| (checkMixedLogical && !off.exists("mixed-logical-operators"))))
				? BugPreventionLint.findInProgram(file, errorProgram,
				checkMutateIter && !off.exists("mutate-collection-during-iteration"),
				checkIdentityTernary && !off.exists("identity-ternary"),
				checkMixedLogical && !off.exists("mixed-logical-operators"))
				: {mutateIter: [], identityTernary: [], mixedLogical: []};
			var mutateIters = bugWalk.mutateIter;
			var identityTernaries = bugWalk.identityTernary;
			var mixedLogicals = bugWalk.mixedLogical;
			var controlBraces = (checkControlBraces && !off.exists("consistent-control-braces")
				&& code != null) ? BugPreventionLint.findConsistentControlBraces(code, source) : [];
			var noPrivateAccesses = (checkNoPrivateAccess && !off.exists("no-private-access")
				&& code != null) ? PolicyAndMaintainabilityLint.findNoPrivateAccess(code) : [];
			var noAccessEscapes = (checkNoAccessEscape && !off.exists("no-access-escape")
				&& code != null) ? PolicyAndMaintainabilityLint.findNoAccessEscape(code) : [];
			var noAllowEscapes = (checkNoAllowEscape && !off.exists("no-allow-escape")
				&& code != null) ? PolicyAndMaintainabilityLint.findNoAllowEscape(code) : [];
			var listSymbols:(String) -> Null<Map<String, String>> = pkg -> command.listPackageSymbols(roots, pkg);
			var noWildcardImports = (checkNoWildcardImport && !off.exists("no-wildcard-import")
				&& code != null) ? PolicyAndMaintainabilityLint.findNoWildcardImport(code, fix ? source : null,
				fix ? listSymbols : null) : [];
			var policyWalk = (errorProgram != null && ((checkNoUnwrap && !off.exists("no-unwrap"))
				|| (checkNoCheckedCast && !off.exists("no-checked-cast"))
				|| (checkNoNestedTernary && !off.exists("no-nested-ternary"))
				|| (checkNoChainedAssign && !off.exists("no-chained-assignment"))
				|| (checkMaxParams && !off.exists("max-parameters"))
				|| (checkMaxFnLines && !off.exists("max-function-lines"))
				|| (checkMaxNesting && !off.exists("max-nesting-depth"))
				|| (checkSentinelExtrema && !off.exists("sentinel-extrema-literal"))))
				? PolicyAndMaintainabilityLint.findInProgram(file, errorProgram,
				checkNoUnwrap && !off.exists("no-unwrap"),
				checkNoCheckedCast && !off.exists("no-checked-cast"),
				checkNoNestedTernary && !off.exists("no-nested-ternary"),
				checkNoChainedAssign && !off.exists("no-chained-assignment"),
				checkMaxParams && !off.exists("max-parameters"),
				checkSentinelExtrema && !off.exists("sentinel-extrema-literal"),
				checkMaxFnLines && !off.exists("max-function-lines"),
				checkMaxNesting && !off.exists("max-nesting-depth"))
				: null;
			var noUnwraps = policyWalk != null ? policyWalk.unwraps : [];
			var noCheckedCasts = policyWalk != null ? policyWalk.checkedCasts : [];
			var noNestedTernaries = policyWalk != null ? policyWalk.nestedTernaries : [];
			var noChainedAssigns = policyWalk != null ? policyWalk.chainedAssigns : [];
			var maxParamsFindings = policyWalk != null ? policyWalk.maxParams : [];
			var maxFnLinesFindings = policyWalk != null ? policyWalk.maxFunctionLines : [];
			var maxNestingFindings = policyWalk != null ? policyWalk.maxNestingDepth : [];
			var sentinelExtremas = policyWalk != null ? policyWalk.sentinelExtremas : [];
			var bindings = ((checkFinals && !off.exists("prefer-final"))
				|| (checkShadows && !off.exists("shadowed-local")))
				? LocalBindingLint.find(path, source, fix && checkShadows) : null;
			var finals = checkFinals && !off.exists("prefer-final") && bindings != null ? bindings.finals : [],
				shadows = checkShadows && !off.exists("shadowed-local") && bindings != null ? bindings.shadows : [],
				renames = checkShadows && !off.exists("shadowed-local") && bindings != null ? bindings.renames : [];
			if (unused.length == 0 && unordered.length == 0 && redundant.length == 0 && lambdas.length == 0
				&& emptied.length == 0 && booleans.length == 0 && initializers.length == 0 && statics.length == 0
				&& classViews.length == 0 && legacyProperties.length == 0 && redundantNews.length == 0
				&& escapingMetas.length == 0
				&& objectInitShorthands.length == 0 && constructorParams.length == 0 && singleArmSwitches.length == 0
				&& resultTrySwitches.length == 0 && catchExceptions.length == 0 && catchStrings.length == 0
				&& unwrapInTries.length == 0 && silentCatches.length == 0 && catchCleanupDefers.length == 0
				&& unsafeCasts.length == 0 && dynamicTypes.length == 0 && untypedUses.length == 0
				&& nullSafetyOffs.length == 0 && missingDisposables.length == 0 && nanComparisons.length == 0
				&& duplicateBranches.length == 0 && mathRoundOverflows.length == 0
				&& nullCoalesces.length == 0 && safeNavs.length == 0 && singleVars.length == 0
				&& modernFnTypes.length == 0 && inlineFinals.length == 0 && redundantOptParams.length == 0
				&& samePkgImports.length == 0 && qualifiedNames.length == 0 && redundantElses.length == 0
				&& stdlibMethods.length == 0
				&& arrayPredicates.length == 0 && stdComparisons.length == 0 && mapKvIters.length == 0
				&& mapDoubleLookups.length == 0
				&& mathSqrts.length == 0 && inlineArrayContains.length == 0 && orphanedDocs.length == 0
				&& unusedParams.length == 0 && mutateIters.length == 0 && identityTernaries.length == 0
				&& mixedLogicals.length == 0 && controlBraces.length == 0 && noPrivateAccesses.length == 0
				&& noAccessEscapes.length == 0 && noAllowEscapes.length == 0 && noWildcardImports.length == 0
				&& noUnwraps.length == 0
				&& noCheckedCasts.length == 0 && noNestedTernaries.length == 0 && noChainedAssigns.length == 0
				&& maxParamsFindings.length == 0 && maxFnLinesFindings.length == 0 && maxNestingFindings.length == 0
				&& sentinelExtremas.length == 0
				&& finals.length == 0 && shadows.length == 0)
				continue;
			var fixableCatchStrings = [for (item in catchStrings) if (item.edits != null) item];
			var unfixableCatchStrings = catchStrings.length - fixableCatchStrings.length;
			var fixableDisposables = [for (item in missingDisposables) if (item.insertAt >= 0) item],
				fixableShadows = [for (rename in renames) if (rename.edits.length > 0) rename],
				fixableMapKvIters = [for (item in mapKvIters) if (item.replacement != null) item],
				fixableInlineContains = [for (item in inlineArrayContains) if (item.replacement != null) item],
				fixableMixedLogicals = [for (item in mixedLogicals) if (item.replacement != null) item],
				fixableControlBraces = [for (item in controlBraces) if (item.edits.length > 0) item],
				fixableWildcards = [for (item in noWildcardImports) if (item.replacement != null) item],
				fixableChainedAssigns = [for (item in noChainedAssigns) if (item.replacement != null) item];
			found += unused.length + unordered.length + redundant.length + lambdas.length + emptied.length
				+ booleans.length + initializers.length + statics.length + classViews.length + legacyProperties.length
				+ redundantNews.length + escapingMetas.length + objectInitShorthands.length
				+ constructorParams.length + singleArmSwitches.length + resultTrySwitches.length
				+ catchExceptions.length + catchStrings.length + unwrapInTries.length + silentCatches.length
				+ catchCleanupDefers.length + unsafeCasts.length + dynamicTypes.length + untypedUses.length
				+ nullSafetyOffs.length + missingDisposables.length + nanComparisons.length
				+ duplicateBranches.length + mathRoundOverflows.length + nullCoalesces.length + safeNavs.length
				+ singleVars.length + modernFnTypes.length + inlineFinals.length + redundantOptParams.length
				+ samePkgImports.length + qualifiedNames.length + redundantElses.length + stdlibMethods.length
				+ arrayPredicates.length + stdComparisons.length + mapKvIters.length + mapDoubleLookups.length
				+ mathSqrts.length + inlineArrayContains.length + orphanedDocs.length
				+ unusedParams.length + mutateIters.length + identityTernaries.length + mixedLogicals.length
				+ controlBraces.length + noPrivateAccesses.length + noAccessEscapes.length + noAllowEscapes.length
				+ noWildcardImports.length
				+ noUnwraps.length + noCheckedCasts.length + noNestedTernaries.length + noChainedAssigns.length
				+ maxParamsFindings.length + maxFnLinesFindings.length + maxNestingFindings.length
				+ sentinelExtremas.length + finals.length + shadows.length;
			unfixableFound += statics.length + classViews.length + (shadows.length - fixableShadows.length)
				+ unwrapInTries.length
				+ silentCatches.length + catchCleanupDefers.length + unsafeCasts.length + dynamicTypes.length
				+ untypedUses.length + nullSafetyOffs.length
				+ (missingDisposables.length - fixableDisposables.length) + nanComparisons.length
				+ duplicateBranches.length + mathRoundOverflows.length + unfixableCatchStrings
				+ (mapKvIters.length - fixableMapKvIters.length)
				+ mapDoubleLookups.length + (inlineArrayContains.length - fixableInlineContains.length)
				+ orphanedDocs.length + unusedParams.length + mutateIters.length + identityTernaries.length
				+ (mixedLogicals.length - fixableMixedLogicals.length)
				+ (controlBraces.length - fixableControlBraces.length) + noPrivateAccesses.length
				+ noAccessEscapes.length + noAllowEscapes.length
				+ (noWildcardImports.length - fixableWildcards.length)
				+ noUnwraps.length + noCheckedCasts.length
				+ noNestedTernaries.length + (noChainedAssigns.length - fixableChainedAssigns.length)
				+ maxParamsFindings.length + maxFnLinesFindings.length + maxNestingFindings.length
				+ sentinelExtremas.length;
			for (item in unused)
				Sys.println('$path:${file.lineAt(item.start)}: unused import ${item.path}');
			for (block in unordered)
				Sys.println('$path:${file.lineAt(block.start)}: imports not in order');
			for (item in redundant)
				Sys.println('$path:${file.lineAt(item.start)}: argument "${item.name}: ${item.name}" is "${item.name}:"');
			for (call in emptied)
				Sys.println('$path:${file.lineAt(call.start)}: "resize(0)" empties the array; it is written "truncate(0)"');
			for (item in booleans)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in initializers)
				Sys.println('$path:${file.lineAt(item.start)}: "${item.name}" has ${item.count} field assignments after new; write an object initializer');
			for (shared in statics)
				Sys.println('$path:${file.lineAt(shared.start)}: static ${shared.kind} ${shared.name} can keep state from one job '
					+ 'for the next: move it into an object the job owns, or say why it may be shared with '
					+ '@:processWide("reason") or @:threadScoped("reason")');
			for (item in classViews)
				Sys.println('$path:${file.lineAt(item.start)}: ${classViewMessage(item)}');
			for (prop in legacyProperties)
				Sys.println('$path:${file.lineAt(prop.start)}: legacy property "${prop.name}(${prop.read}, ${prop.write})"; ${prop.suggestion}');
			for (item in redundantNews)
				Sys.println('$path:${file.lineAt(item.start)}: redundant "new" before "${item.typeName}"; omit "new"');
			for (item in escapingMetas)
				Sys.println('$path:${file.lineAt(item.start)}: "@:escaping" on parameter "${item.paramName}" is written "escaping"');
			for (item in objectInitShorthands)
				Sys.println('$path:${file.lineAt(item.start)}: object initializer field "${item.field} = ${item.field}" is written "${item.field}"');
			for (item in constructorParams)
				Sys.println('$path:${file.lineAt(item.start)}: field "${item.field}" assigned in constructor can be a constructor parameter "${item.suggestion}"');
			for (item in singleArmSwitches)
				Sys.println('$path:${file.lineAt(item.start)}: single-arm switch can be written "if (${item.condition})"');
			for (item in resultTrySwitches)
				Sys.println('$path:${file.lineAt(item.start)}: Result propagation switch can be written "${item.replacement}"');
			for (item in catchExceptions)
				Sys.println('$path:${file.lineAt(item.start)}: catch (${item.binding}:Dynamic) catches Dynamic; catch ${item.replacement} instead');
			for (item in catchStrings) {
				var detail = item.unsafeReason != null
					? '; cannot auto-fix (${item.unsafeReason})'
					: '';
				Sys.println('$path:${file.lineAt(item.start)}: catch (${item.binding}:String) is unreachable outside compat = ["haxe"] because thrown Strings are wrapped in Exception; catch ${item.replacement} instead$detail');
			}
			for (item in unwrapInTries)
				Sys.println('$path:${file.lineAt(item.start)}: Avoid calling .unwrap() inside try/catch; match the Result with switch or unwrapOr() instead');
			for (item in silentCatches)
				Sys.println('$path:${file.lineAt(item.start)}: Empty catch block silently swallows exceptions; log, handle, rethrow, or add a comment explaining why ignoring is safe');
			for (item in catchCleanupDefers)
				Sys.println('$path:${file.lineAt(item.start)}: Duplicate cleanup in try/catch-rethrow (${item.preview}) can be replaced with defer');
			for (item in unsafeCasts)
				Sys.println('$path:${file.lineAt(item.start)}: Unchecked untyped cast; use the checked cast(expr, Type), expr as? Type or explicit typing instead');
			for (item in dynamicTypes)
				Sys.println('$path:${file.lineAt(item.start)}: Avoid explicit Dynamic type annotation; use a concrete type, type parameter, or interface instead');
			for (item in untypedUses)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in nullSafetyOffs)
				Sys.println('$path:${file.lineAt(item.start)}: Avoid ${item.form}; keep null safety enabled and handle nullable values explicitly');
			for (item in missingDisposables)
				Sys.println('$path:${file.lineAt(item.start)}: Class "${item.className}" declares public function dispose():Void without implementing std.Disposable');
			for (item in nanComparisons)
				if (item.selfName != null)
					Sys.println('$path:${file.lineAt(item.start)}: Self-comparison "${item.selfName} ${item.op} ${item.selfName}" '
						+ '(if testing Float NaN, use ${item.op == "!=" ? '${item.selfName}.isNaN()' : '!${item.selfName}.isNaN()'} or .isFinite(); otherwise this is a bug)');
				else
					Sys.println('$path:${file.lineAt(item.start)}: Comparing with Math.NaN using "${item.op}" is always ${item.op == "==" ? "false" : "true"}; use ${item.op == "==" ? "Math.isNaN(x)" : "!Math.isNaN(x)"} instead');
			for (item in duplicateBranches)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in mathRoundOverflows)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in nullCoalesces)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in safeNavs)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in singleVars)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in modernFnTypes)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in inlineFinals)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in redundantOptParams)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in samePkgImports)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in qualifiedNames)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in redundantElses)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in stdlibMethods)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in arrayPredicates)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in stdComparisons)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in mapKvIters)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in mapDoubleLookups)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in mathSqrts)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in inlineArrayContains)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in orphanedDocs)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in unusedParams)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in mutateIters)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in identityTernaries)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in mixedLogicals)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in controlBraces)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in noPrivateAccesses)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in noAccessEscapes)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in noAllowEscapes)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in noWildcardImports)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in noUnwraps)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in noCheckedCasts)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in noNestedTernaries)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in noChainedAssigns)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in maxParamsFindings)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in maxFnLinesFindings)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in maxNestingFindings)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in sentinelExtremas)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (candidate in finals)
				Sys.println('$path:${file.lineAt(candidate.start)}: '
					+ (candidate.names.length == 1
					? 'local "${candidate.names[0]}" is never reassigned; declare it final'
					: 'locals ${[for (name in candidate.names) '"$name"'].join(", ")} are never reassigned; declare them final'));
			for (index in 0...shadows.length) {
				var shadow = shadows[index], reason = index < renames.length ? renames[index].unsafeReason : null;
				Sys.println('$path:${file.lineAt(shadow.start)}: ${shadow.what} "${shadow.name}" shadows the ${shadow.outerWhat} '
					+ 'declared on line ${file.lineAt(shadow.outerStart)}'
					+ (reason != null ? '; cannot auto-fix ($reason)' : ""));
			}
			for (lambda in lambdas)
				Sys.println('$path:${file.lineAt(lambda.start)}: lambda "function(...)" is written "(...) -> ..."'
					+ (lambda.proven ? ""
					: "; it ends in an expression an arrow would return, so --fix converts it where its types show that changes nothing"));
			if (fix) {
				var fixableCount = (redundant.length > 0 ? 1 : 0) + (unused.length > 0 ? 1 : 0)
					+ (emptied.length > 0 ? 1 : 0) + (booleans.length > 0 ? 1 : 0) + (initializers.length > 0 ? 1 : 0)
					+ (redundantNews.length > 0 ? 1 : 0) + (escapingMetas.length > 0 ? 1 : 0)
					+ (objectInitShorthands.length > 0 ? 1 : 0) + (constructorParams.length > 0 ? 1 : 0)
					+ (singleArmSwitches.length > 0 ? 1 : 0) + (resultTrySwitches.length > 0 ? 1 : 0)
					+ (catchExceptions.length > 0 ? 1 : 0) + (fixableCatchStrings.length > 0 ? 1 : 0)
					+ (legacyProperties.length > 0 ? 1 : 0) + (finals.length > 0 ? 1 : 0)
					+ (fixableDisposables.length > 0 ? 1 : 0) + (fixableShadows.length > 0 ? 1 : 0)
					+ (nullCoalesces.length > 0 ? 1 : 0) + (safeNavs.length > 0 ? 1 : 0)
					+ (singleVars.length > 0 ? 1 : 0) + (modernFnTypes.length > 0 ? 1 : 0)
					+ (inlineFinals.length > 0 ? 1 : 0) + (redundantOptParams.length > 0 ? 1 : 0)
					+ (samePkgImports.length > 0 ? 1 : 0) + (qualifiedNames.length > 0 ? 1 : 0)
					+ (redundantElses.length > 0 ? 1 : 0)
					+ (stdlibMethods.length > 0 ? 1 : 0) + (arrayPredicates.length > 0 ? 1 : 0)
					+ (stdComparisons.length > 0 ? 1 : 0) + (fixableMapKvIters.length > 0 ? 1 : 0)
					+ (mathSqrts.length > 0 ? 1 : 0)
					+ (fixableInlineContains.length > 0 ? 1 : 0) + (fixableMixedLogicals.length > 0 ? 1 : 0)
					+ (fixableControlBraces.length > 0 ? 1 : 0) + (fixableWildcards.length > 0 ? 1 : 0)
					+ (fixableChainedAssigns.length > 0 ? 1 : 0)
					+ (lambdas.length > 0 ? 1 : 0);
				if (fixableCount == 0 && unordered.length == 0)
					continue;
				var config = projects.forFile(path),
					wasFormatted = Formatter.format(source, config) == source,
					edited:String;
				// A propagation, single-arm switch, null idiom, or brace rewrite can nest, which step-by-step handles safely.
				if (fixableCount <= 1 && resultTrySwitches.length == 0 && singleArmSwitches.length == 0
					&& nullCoalesces.length == 0 && safeNavs.length == 0 && redundantElses.length == 0
					&& fixableControlBraces.length == 0 && stdlibMethods.length == 0
					&& fixableMapKvIters.length == 0
					&& fixableInlineContains.length == 0 && fixableMixedLogicals.length == 0
					&& !(singleVars.length > 0 && checkFinals)) {
					var edits = new SourceEdits(file);
					for (item in redundant)
						edits.replace(item.removeStart, item.removeEnd, "");
					for (item in unused)
						edits.removeStatement(item.start, item.end);
					for (call in emptied)
						edits.replace(call.start, call.end, "truncate");
					for (item in booleans)
						edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
					for (item in initializers)
						edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
					for (item in redundantNews)
						edits.replace(item.removeStart, item.removeEnd, "");
					for (item in escapingMetas)
						edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
					for (item in objectInitShorthands)
						edits.replace(item.removeStart, item.removeEnd, "");
					if (constructorParams.length > 0)
						ConstructorParamsLint.applyFixes(edits, constructorParams);
					for (item in catchExceptions)
						edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
					for (item in fixableCatchStrings)
						if (item.edits != null)
							for (edit in item.edits)
								edits.replace(edit.start, edit.end, edit.text);
					if (legacyProperties.length > 0 && code != null)
						LegacyPropertyLint.applyFixes(edits, code, source);
					for (candidate in finals)
						edits.replace(candidate.start, candidate.start + "var".length, "final");
					for (item in fixableDisposables)
						edits.replace(item.insertAt, item.insertAt, DisposableInterfaceLint.INSERTED);
					for (rename in fixableShadows)
						for (edit in rename.edits)
							edits.replace(edit.start, edit.end, edit.text);
					for (item in singleVars)
						for (edit in item.edits)
							edits.replace(edit.start, edit.end, edit.text);
					for (item in modernFnTypes)
						for (edit in item.edits)
							edits.replace(edit.start, edit.end, edit.text);
					for (item in inlineFinals)
						for (edit in item.edits)
							edits.replace(edit.start, edit.end, edit.text);
					for (item in redundantOptParams)
						for (edit in item.edits)
							edits.replace(edit.start, edit.end, edit.text);
					for (item in samePkgImports)
						for (edit in item.edits)
							edits.removeStatement(edit.start, edit.end);
					for (item in qualifiedNames)
						for (edit in item.edits)
							edits.replace(edit.start, edit.end, edit.text);
					for (item in arrayPredicates)
						if (item.replacement != null)
							edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
					for (item in stdComparisons)
						if (item.replacement != null)
							edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
					for (item in mathSqrts)
						if (item.replacement != null)
							edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
					for (item in fixableWildcards)
						if (item.replaceStart != null && item.replaceEnd != null && item.replacement != null) {
							if (item.replacement == "")
								edits.removeStatement(item.replaceStart, item.replaceEnd);
							else
								edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
						}
					for (item in fixableChainedAssigns)
						if (item.replaceStart != null && item.replaceEnd != null && item.replacement != null)
							edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
					for (lambda in lambdas)
						if (lambda.proven)
							FunctionLambdas.convert(edits, lambda);
					if (lambdas.filter(lambda -> !lambda.proven).length > 0)
						typedLambdaFiles.push(path);
					edited = edits.apply();
				} else {
					// Apply multiple fixable syntax rules sequentially in outer-to-inner order so edits never overlap.
					edited = applyMultiRuleFixes(path, source, selected, off, compatHaxe, resolve, listSymbols,
						typedLambdaFiles);
				}
				// Sorted after the removal, which can join two runs or empty one.
				if (checkOrder && !off.exists("import-order")) {
					var nextOrderTokens:Null<Array<compiler.syntax.Token>> = try ImportOrder.tokens(path, edited)
						catch (_:haxe.Exception) null;
					if (nextOrderTokens != null)
						edited = ImportOrder.sort(edited, nextOrderTokens, resolve);
				}
				if (wasFormatted) {
					var formatted = Formatter.format(edited, config);
					if (formatted != null)
						edited = formatted;
				}
				File.saveContent(path, edited);
			}
		}
		// The lambdas only a type can show agree, once the edits above are written and the files read again.
		var typedStatus = 0;
		if (typedLambdaFiles.length > 0 && typedRules != null) {
			var status = runTyped(typedRules, "function-lambda", typedLambdaFiles, true);
			if (status != 0)
				typedStatus = status;
		}
		var typedOrder = fix ? TYPED_RULES_FIX_ORDER : TYPED_RULES_ORDER;
		for (rule in typedOrder) {
			var ruleFiles = [for (path in files) if ((rulesForFile.get(path) ?? []).exists(rule)) path];
			if (ruleFiles.length == 0)
				continue;
			if (projectRules != null && WORKSPACE_TYPED_RULES.indexOf(rule) >= 0) {
				var checked = projectRules(rule, ruleFiles);
				if (checked.status != 0)
					typedStatus = 1;
				ruleFiles = checked.rest;
				if (ruleFiles.length == 0)
					continue;
			}
			if (typedRules == null) {
				if (rule == "shared-mutable-static")
					continue;
				throw new InternalError('Rule "$rule" needs the typed lint tool');
			}
			var status = runTyped(typedRules, rule, ruleFiles, fix && rule == "missing-import");
			if (status != 0)
				typedStatus = 1;
		}
		if (typedStatus != 0)
			return 1;
		if (fix)
			return unfixableFound > 0 ? 1 : 0;
		return found > 0 ? 1 : 0;
	}

	/** The most characters of file paths one typed run is given: its process takes them as arguments, which Windows limits to 32767. */
	static inline final TYPED_ARGUMENTS = 24000;

	/** Runs the typed `rule` on `files`, in as many runs as their paths need (`TYPED_ARGUMENTS`), and returns 1 when one fails. */
	static function runTyped(typedRules:(rule:String, files:Array<String>, fix:Bool) -> Int, rule:String,
			files:Array<String>, fix:Bool):Int {
		var status = 0, batch:Array<String> = [], length = 0;
		for (file in files) {
			if (batch.length > 0 && length + file.length + 3 > TYPED_ARGUMENTS) {
				if (typedRules(rule, batch, fix) != 0)
					status = 1;
				batch = [];
				length = 0;
			}
			batch.push(file);
			length += file.length + 3;
		}
		if (batch.length > 0 && typedRules(rule, batch, fix) != 0)
			status = 1;
		return status;
	}

	static function splitRuleList(option:String, raw:String):Array<String> {
		var parts = raw.split(",");
		for (part in parts)
			if (part.length == 0)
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

	/** What rule `class-view` says of a class description. */
	public static function classViewMessage(item:ClassView):String
		return 'class "${item.name}" implements ${item.implemented}: a description is a struct, whose '
			+ 'equality is synthesized from the types of its fields';

	static function throwIfUnfixable(rule:String):Void {
		switch rule {
			case "class-view":
				throw new InternalError('Rule "class-view" has no fix: make each class it names a struct, its fields typed '
					+ 'by how they compare (Child, Shared, Handler, Builder)');
			case "shared-mutable-static":
				throw new InternalError('Rule "shared-mutable-static" has no fix: move each static it names into an object '
					+ 'the job owns, or say why it may be shared with @:processWide("reason") or @:threadScoped("reason")');
			case "unbound-local":
				throw new InternalError('Rule "unbound-local" has no fix: give each local it names a type');
			case "throw-non-exception":
				throw new InternalError('Rule "throw-non-exception" has no fix: throw a haxe.Exception subclass at each throw it names');
			case "unreachable":
				throw new InternalError('Rule "unreachable" has no fix: remove each function it names, or call it');
			case "integer-text":
				throw new InternalError('Rule "integer-text" has no fix: read the text through TextIndex, a view or a search');
			case "no-typedef-mutation":
				throw new InternalError('Rule "no-typedef-mutation" has no fix: convert the typedef to a class or struct, or return a new value instead of mutating in place');
			case "discarded-result":
				throw new InternalError('Rule "discarded-result" has no fix: handle each Result or drop it explicitly with "_ = value;"');
			case "unclosed-disposable":
				throw new InternalError('Rule "unclosed-disposable" has no fix: add "defer x.dispose();" or transfer ownership of each Disposable local');
			case "undisposed-field":
				throw new InternalError('Rule "undisposed-field" has no fix: dispose of each field it names in dispose(), or mark it @:borrowed if another owner does');
			case "module-namespace":
				throw new InternalError('Rule "module-namespace" has no fix: import each member it names, or write it in full');
			case "unwrap-in-try":
				throw new InternalError('Rule "unwrap-in-try" has no fix: match the Result with switch or unwrapOr() instead of unwrapping inside try/catch');
			case "silent-catch":
				throw new InternalError('Rule "silent-catch" has no fix: log, handle, rethrow, or add a comment explaining why ignoring the exception is safe');
			case "catch-cleanup-defer":
				throw new InternalError('Rule "catch-cleanup-defer" has no fix: replace the duplicated try/catch-rethrow cleanup with defer');
			case "no-unsafe-cast":
				throw new InternalError('Rule "no-unsafe-cast" has no fix: replace the untyped cast with cast(expr, Type), expr as? Type or proper typing');
			case "no-dynamic":
				throw new InternalError('Rule "no-dynamic" has no fix: replace explicit Dynamic annotations with concrete types, type parameters, or interfaces');
			case "no-untyped":
				throw new InternalError('Rule "no-untyped" has no fix: replace untyped/Reflect usage with typed APIs or interfaces');
			case "no-null-safety-off":
				throw new InternalError('Rule "no-null-safety-off" has no fix: remove @:nullSafety(Off) and handle nullable values explicitly');
			case "nan-comparison":
				throw new InternalError('Rule "nan-comparison" has no fix: replace Math.NaN comparisons with Math.isNaN(x)');
			case "duplicate-branch":
				throw new InternalError('Rule "duplicate-branch" has no fix: remove or fix the duplicate condition, branch body, or self-assignment');
			case "math-round-overflow":
				throw new InternalError('Rule "math-round-overflow" has no fix: use Float.roundTo(places), Math.fround(...), or x.round().toInt64()');
			case "mutex-defer-release":
				throw new InternalError('Rule "mutex-defer-release" has no fix: add "defer <receiver>.release();" after acquire()');
			case "map-double-lookup":
				throw new InternalError('Rule "map-double-lookup" has no fix: bind "final v = map.get(k);" and check null instead of exists + get');
			case "orphaned-doc-comment":
				throw new InternalError('Rule "orphaned-doc-comment" has no fix: move the orphaned doc comment to its declaration or remove it');
			case "unused-parameter":
				throw new InternalError('Rule "unused-parameter" has no fix: remove each unused parameter or prefix its name with "_"');
			case "mutate-collection-during-iteration":
				throw new InternalError('Rule "mutate-collection-during-iteration" has no fix: snapshot keys or elements before mutating the collection');
			case "identity-ternary":
				throw new InternalError('Rule "identity-ternary" has no fix: remove the tautological ternary or fix its condition');
			case "no-private-access":
				throw new InternalError('Rule "no-private-access" has no fix: replace @:privateAccess with internal visibility or typed accessors');
			case "no-access-escape":
				throw new InternalError('Rule "no-access-escape" has no fix: replace @:access(...) with internal visibility or typed public APIs');
			case "no-allow-escape":
				throw new InternalError('Rule "no-allow-escape" has no fix: replace @:allow(...) with "internal" and [package] friends or an explicit public/narrow interface');
			case "no-unwrap":
				throw new InternalError('Rule "no-unwrap" has no fix: handle or propagate the Result instead of calling .unwrap()');
			case "no-checked-cast":
				throw new InternalError('Rule "no-checked-cast" has no fix: replace cast(expr, Type) with typed abstractions, "as?", or "is"');
			case "no-nested-ternary":
				throw new InternalError('Rule "no-nested-ternary" has no fix: rewrite nested ternaries with if/else, switch, or ??');
			case "max-parameters":
				throw new InternalError('Rule "max-parameters" has no fix: group related parameters into an options struct or typedef');
			case "max-function-lines":
				throw new InternalError('Rule "max-function-lines" has no fix: extract smaller helper functions');
			case "max-nesting-depth":
				throw new InternalError('Rule "max-nesting-depth" has no fix: flatten deeply nested control flow with early returns or helpers');
			case "sentinel-extrema-literal":
				throw new InternalError('Rule "sentinel-extrema-literal" has no fix: replace magic extrema literals with Math.POSITIVE_INFINITY / Math.NEGATIVE_INFINITY');
			default:
		}
	}

	/**
	 * Applies multiple fixable syntax rules sequentially in outer-to-inner order, re-lexing only when an earlier rule
	 * modified the source so token offsets stay exact and edits never overlap.
	 */
	static function applyMultiRuleFixes(path:String, source:String, selected:Map<String, Bool>, off:Map<String, Bool>,
			compatHaxe:Bool, resolve:(String) -> Null<ImportTarget>,
			@:escaping listSymbols:(String) -> Null<Map<String, String>>, typedLambdaFiles:Array<String>):String {
		var edited = source;
		function applyStep(apply:(file:SourceFile, code:Null<Array<compiler.formatter.FormatToken>>,
			edits:SourceEdits) -> Bool, needsCode:Bool):Bool {
			var file = new SourceFile(path, edited);
			var code:Null<Array<compiler.formatter.FormatToken>> = needsCode
				? (try FormatTokenTools.code(path, edited) catch (_:haxe.Exception) null) : null;
			if (needsCode && code == null)
				return false;
			var edits = new SourceEdits(file);
			if (!apply(file, code, edits))
				return false;
			edited = edits.apply();
			return true;
		}
		if (selected.exists("object-initializer") && !off.exists("object-initializer"))
			applyStep((_, code, edits) -> {
				var items = code == null ? [] : ObjectInitializers.find(code, edited);
				for (item in items)
					edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
				return items.length > 0;
			}, true);
		if (selected.exists("single-arm-switch") && !off.exists("single-arm-switch"))
			// Each pass rewrites the outermost switches, so one nested in another is found by the next.
			while (applyStep((_, code, edits) -> {
				var items = code == null
					? [] : SingleArmSwitchLint.outermost(SingleArmSwitchLint.find(path, edited, code));
				for (item in items)
					edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
				return items.length > 0;
			}, true)) {}
		if (selected.exists("result-try") && !off.exists("result-try"))
			// Each pass rewrites the outermost switches, so one inside another's subject is found by the next.
			while (applyStep((_, code, edits) -> {
				var items = code == null ? [] : ResultTryLint.find(path, edited, code);
				for (item in items)
					edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
				return items.length > 0;
			}, true)) {}
		if (selected.exists("constructor-params") && !off.exists("constructor-params"))
			applyStep((_, code, edits) -> {
				var items = code == null ? [] : ConstructorParamsLint.find(path, edited, code);
				if (items.length > 0)
					ConstructorParamsLint.applyFixes(edits, items);
				return items.length > 0;
			}, true);
		if (selected.exists("legacy-property") && !off.exists("legacy-property"))
			applyStep((_, code, edits) -> {
				var items = code == null ? [] : LegacyPropertyLint.find(code);
				if (items.length > 0 && code != null)
					LegacyPropertyLint.applyFixes(edits, code, edited);
				return items.length > 0;
			}, true);
		if (selected.exists("function-lambda") && !off.exists("function-lambda"))
			applyStep((_, _, edits) -> {
				var items = try FunctionLambdas.find(path, edited) catch (_:haxe.Exception) [];
				var converted = false;
				for (lambda in items)
					if (lambda.proven) {
						FunctionLambdas.convert(edits, lambda);
						converted = true;
					}
				if (items.filter(lambda -> !lambda.proven).length > 0 && typedLambdaFiles.indexOf(path) < 0)
					typedLambdaFiles.push(path);
				return converted;
			}, false);
		if (selected.exists("redundant-boolean") && !off.exists("redundant-boolean"))
			applyStep((_, code, edits) -> {
				var items = code == null ? [] : RedundantBooleans.find(code, edited);
				for (item in items)
					edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
				return items.length > 0;
			}, true);
		if (selected.exists("redundant-new") && !off.exists("redundant-new"))
			applyStep((_, code, edits) -> {
				var items = code == null ? [] : RedundantNewLint.find(code, edited);
				for (item in items)
					edits.replace(item.removeStart, item.removeEnd, "");
				return items.length > 0;
			}, true);
		if (selected.exists("object-init-shorthand") && !off.exists("object-init-shorthand"))
			applyStep((_, code, edits) -> {
				var items = code == null ? [] : ObjectInitShorthandLint.find(code, edited);
				for (item in items)
					edits.replace(item.removeStart, item.removeEnd, "");
				return items.length > 0;
			}, true);
		if (selected.exists("escaping-metadata") && !off.exists("escaping-metadata"))
			applyStep((_, code, edits) -> {
				var items = code == null ? [] : EscapingMetadataLint.find(code);
				for (item in items)
					edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
				return items.length > 0;
			}, true);
		if (selected.exists("catch-exception") && !off.exists("catch-exception"))
			applyStep((_, code, edits) -> {
				var items = code == null ? [] : CatchExceptionLint.find(code);
				for (item in items)
					edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
				return items.length > 0;
			}, true);
		if (selected.exists("catch-string") && !compatHaxe && !off.exists("catch-string"))
			applyStep((_, code, edits) -> {
				var items = code == null ? [] : CatchStringLint.find(path, edited, code);
				var applied = false;
				for (item in items)
					if (item.edits != null) {
						for (edit in item.edits)
							edits.replace(edit.start, edit.end, edit.text);
						applied = true;
					}
				return applied;
			}, true);
		if (selected.exists("redundant-argument-name") && !off.exists("redundant-argument-name"))
			applyStep((_, code, edits) -> {
				var items = code == null ? [] : RedundantArgumentNames.find(code);
				for (item in items)
					edits.replace(item.removeStart, item.removeEnd, "");
				return items.length > 0;
			}, true);
		if (selected.exists("resize-to-empty") && !off.exists("resize-to-empty"))
			applyStep((_, code, edits) -> {
				var items = code == null ? [] : ResizeToEmpty.find(code);
				for (call in items)
					edits.replace(call.start, call.end, "truncate");
				return items.length > 0;
			}, true);
		if (selected.exists("single-declarator-per-var") && !off.exists("single-declarator-per-var"))
			applyStep((_, code, edits) -> {
				var items = code == null ? [] : StyleIdiomsLint.findSingleDeclaratorPerVar(code, edited);
				for (item in items)
					for (edit in item.edits)
						edits.replace(edit.start, edit.end, edit.text);
				return items.length > 0;
			}, true);
		if (selected.exists("consistent-control-braces") && !off.exists("consistent-control-braces"))
			while (applyStep((_, code, edits) -> {
				var items = code == null ? [] : BugPreventionLint.findConsistentControlBraces(code, edited);
				var firstFixable:Null<BraceFinding> = null;
				for (item in items)
					if (item.edits.length > 0) {
						firstFixable = item;
						break;
					}
				if (firstFixable == null)
					return false;
				for (edit in firstFixable.edits)
					edits.replace(edit.start, edit.end, edit.text);
				return true;
			}, true)) {}
		if (selected.exists("redundant-else-after-jump") && !off.exists("redundant-else-after-jump"))
			while (applyStep((_, code, edits) -> {
				var items = code == null ? [] : StyleIdiomsLint.findRedundantElseAfterJump(code, edited);
				if (items.length == 0 || items[0].edits.length == 0)
					return false;
				for (edit in items[0].edits)
					edits.replace(edit.start, edit.end, edit.text);
				return true;
			}, true)) {}
		if (selected.exists("prefer-null-coalesce") && !off.exists("prefer-null-coalesce"))
			while (applyStep((file, _, edits) -> {
				var program = UnwrapInTryLint.parseProgram(file);
				var items = program == null ? [] : NullIdiomsLint.findInProgram(file, program, true, false).coalesce;
				if (items.length == 0)
					return false;
				var nonOverlapping = nonOverlappingNullIdioms(items);
				for (item in nonOverlapping)
					edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
				return nonOverlapping.length > 0;
			}, false)) {}
		if (selected.exists("prefer-safe-navigation") && !off.exists("prefer-safe-navigation"))
			while (applyStep((file, _, edits) -> {
				var program = UnwrapInTryLint.parseProgram(file);
				var items = program == null ? [] : NullIdiomsLint.findInProgram(file, program, false, true).safeNav;
				if (items.length == 0)
					return false;
				var nonOverlapping = nonOverlappingNullIdioms(items);
				for (item in nonOverlapping)
					edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
				return nonOverlapping.length > 0;
			}, false)) {}
		if (selected.exists("modern-function-type") && !off.exists("modern-function-type"))
			applyStep((_, code, edits) -> {
				var items = code == null ? [] : StyleIdiomsLint.findModernFunctionType(code, edited);
				for (item in items)
					for (edit in item.edits)
						edits.replace(edit.start, edit.end, edit.text);
				return items.length > 0;
			}, true);
		if (selected.exists("prefer-inline-final") && !off.exists("prefer-inline-final"))
			applyStep((_, code, edits) -> {
				var items = code == null ? [] : StyleIdiomsLint.findPreferInlineFinal(code);
				for (item in items)
					for (edit in item.edits)
						edits.replace(edit.start, edit.end, edit.text);
				return items.length > 0;
			}, true);
		if (selected.exists("redundant-optional-param") && !off.exists("redundant-optional-param"))
			applyStep((_, code, edits) -> {
				var items = code == null ? [] : StyleIdiomsLint.findRedundantOptionalParam(code, edited);
				for (item in items)
					for (edit in item.edits)
						edits.replace(edit.start, edit.end, edit.text);
				return items.length > 0;
			}, true);
		if (selected.exists("prefer-stdlib-methods") && !compatHaxe && !off.exists("prefer-stdlib-methods"))
			while (applyStep((file, _, edits) -> {
				var program = UnwrapInTryLint.parseProgram(file);
				var items = program == null ? [] : StdlibIdiomsLint.findInProgram(file, program, true, false, false,
					false, false, false).stdlibFindings;
				var applied = applyFirstNonOverlappingStdlib(items, edits);
				return applied;
			}, false)) {}
		if (selected.exists("prefer-array-predicate-helpers") && !off.exists("prefer-array-predicate-helpers"))
			applyStep((file, _, edits) -> {
				var program = UnwrapInTryLint.parseProgram(file);
				var items = program == null ? [] : StdlibIdiomsLint.findInProgram(file, program, false, true, false,
					false, false, false).predicateFindings;
				return applyFirstNonOverlappingStdlib(items, edits);
			}, false);
		if (selected.exists("prefer-std-comparison") && !off.exists("prefer-std-comparison"))
			applyStep((file, _, edits) -> {
				var program = UnwrapInTryLint.parseProgram(file);
				var items = program == null ? [] : StdlibIdiomsLint.findInProgram(file, program, false, false, true,
					false, false, false).comparisonFindings;
				return applyFirstNonOverlappingStdlib(items, edits);
			}, false);
		if (selected.exists("prefer-map-key-value-iter") && !off.exists("prefer-map-key-value-iter"))
			while (applyStep((file, _, edits) -> {
				var program = UnwrapInTryLint.parseProgram(file);
				var items = program == null ? [] : StdlibIdiomsLint.findInProgram(file, program, false, false, false,
					true, false, false).mapKvFindings;
				return applyFirstNonOverlappingStdlib(items, edits);
			}, false)) {}
		if (selected.exists("prefer-math-sqrt") && !off.exists("prefer-math-sqrt"))
			applyStep((file, _, edits) -> {
				var program = UnwrapInTryLint.parseProgram(file);
				var items = program == null ? [] : StdlibIdiomsLint.findInProgram(file, program, false, false, false,
					false, true, false).sqrtFindings;
				return applyFirstNonOverlappingStdlib(items, edits);
			}, false);
		if (selected.exists("inline-array-contains") && !off.exists("inline-array-contains"))
			while (applyStep((file, _, edits) -> {
				var program = UnwrapInTryLint.parseProgram(file);
				var items = program == null ? [] : StdlibIdiomsLint.findInProgram(file, program, false, false, false,
					false, false, true).inlineContainsFindings;
				return applyFirstNonOverlappingStdlib(items, edits);
			}, false)) {}
		if (selected.exists("mixed-logical-operators") && !off.exists("mixed-logical-operators"))
			while (applyStep((file, _, edits) -> {
				var program = UnwrapInTryLint.parseProgram(file);
				var items = program == null ? [] : BugPreventionLint.findInProgram(file, program, false, false,
					true).mixedLogical;
				var sorted:Array<{start:Int, end:Int, text:String}> = [];
				for (item in items)
					if (item.replaceStart != null && item.replaceEnd != null && item.replacement != null)
						sorted.push({start: item.replaceStart, end: item.replaceEnd, text: item.replacement});
				sorted.sort((a, b) -> a.start - b.start);
				var lastEnd = -1;
				var applied = false;
				for (edit in sorted)
					if (edit.start >= lastEnd) {
						edits.replace(edit.start, edit.end, edit.text);
						lastEnd = edit.end;
						applied = true;
					}
				return applied;
			}, false)) {}
		if (selected.exists("no-wildcard-import") && !off.exists("no-wildcard-import"))
			applyStep((_, code, edits) -> {
				var items = code == null ? [] : PolicyAndMaintainabilityLint.findNoWildcardImport(code, edited,
					listSymbols);
				var applied = false;
				for (item in items)
					if (item.replaceStart != null && item.replaceEnd != null && item.replacement != null) {
						if (item.replacement == "")
							edits.removeStatement(item.replaceStart, item.replaceEnd);
						else
							edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
						applied = true;
					}
				return applied;
			}, true);
		if (selected.exists("no-chained-assignment") && !off.exists("no-chained-assignment"))
			applyStep((file, _, edits) -> {
				var program = UnwrapInTryLint.parseProgram(file);
				var items = program == null ? [] : PolicyAndMaintainabilityLint.findInProgram(file, program, false,
					false, false, true, false, false).chainedAssigns;
				var applied = false;
				for (item in items)
					if (item.replaceStart != null && item.replaceEnd != null && item.replacement != null) {
						edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
						applied = true;
					}
				return applied;
			}, false);
		if (selected.exists("redundant-same-package-import") && !off.exists("redundant-same-package-import"))
			applyStep((_, code, edits) -> {
				var items = code == null ? [] : StyleIdiomsLint.findRedundantSamePackageImports(code, edited, path);
				for (item in items)
					for (edit in item.edits)
						edits.removeStatement(edit.start, edit.end);
				return items.length > 0;
			}, true);
		if (selected.exists("redundant-qualified-name") && !off.exists("redundant-qualified-name"))
			applyStep((_, code, edits) -> {
				var items = code == null ? [] : StyleIdiomsLint.findRedundantQualifiedNames(code, edited);
				for (item in items)
					for (edit in item.edits)
						edits.replace(edit.start, edit.end, edit.text);
				return items.length > 0;
			}, true);
		if (selected.exists("prefer-final") && !off.exists("prefer-final"))
			applyStep((_, _, edits) -> {
				var bindings = LocalBindingLint.find(path, edited);
				var items = bindings == null ? [] : bindings.finals;
				for (candidate in items)
					edits.replace(candidate.start, candidate.start + "var".length, "final");
				return items.length > 0;
			}, false);
		if (selected.exists("disposable-interface") && !off.exists("disposable-interface"))
			applyStep((_, _, edits) -> {
				var changed = false;
				for (item in DisposableInterfaceLint.find(path, edited))
					if (item.insertAt >= 0) {
						edits.replace(item.insertAt, item.insertAt, DisposableInterfaceLint.INSERTED);
						changed = true;
					}
				return changed;
			}, false);
		if (selected.exists("shadowed-local") && !off.exists("shadowed-local"))
			applyStep((_, _, edits) -> {
				var bindings = LocalBindingLint.find(path, edited, true), changed = false;
				if (bindings != null)
					for (rename in bindings.renames)
						for (edit in rename.edits) {
							edits.replace(edit.start, edit.end, edit.text);
							changed = true;
						}
				return changed;
			}, false);
		if (selected.exists("unused-imports") && !off.exists("unused-imports"))
			applyStep((file, _, edits) -> {
				var tokens:Null<Array<compiler.syntax.Token>> = try new Lexer(file).tokenize() catch (_:haxe.Exception)
					null;
				var items = tokens != null ? UnusedImports.find(compiler.syntax.TokenTable.ofTokens(tokens),
					resolve) : [];
				for (item in items)
					edits.removeStatement(item.start, item.end);
				return items.length > 0;
			}, false);
		return edited;
	}

	static function nonOverlappingNullIdioms(items:Array<NullIdiomFinding>):Array<NullIdiomFinding> {
		var sorted = items.copy();
		sorted.sort((a, b) -> a.replaceStart - b.replaceStart);
		var out:Array<NullIdiomFinding> = [];
		var lastEnd = -1;
		for (item in sorted) {
			if (item.replaceStart >= lastEnd) {
				out.push(item);
				lastEnd = item.replaceEnd;
			}
		}
		return out;
	}

	static function applyFirstNonOverlappingStdlib(items:Array<StdlibFinding>,
			edits:SourceEdits):Bool {
		var sorted = [for (item in items) if (item.replacement != null) item];
		sorted.sort((a, b) -> a.replaceStart - b.replaceStart);
		var lastEnd = -1;
		var applied = false;
		for (item in sorted) {
			if (item.replacement != null && item.replaceStart >= lastEnd) {
				edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
				lastEnd = item.replaceEnd;
				applied = true;
			}
		}
		return applied;
	}

	/**
	 * The rules a file turns off for itself, each with a line `// @lint:off RULE`, which may go on to say why (`: ...`): a test
	 * whose subject is the form a rule rewrites (a `function` lambda, say) keeps it. Only the syntax rules read it.
	 */
	static function rulesOff(source:String):Map<String, Bool> {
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

	static function pinWireIds(path:String, name:String):Void {
		var file = new SourceFile(path, File.getContent(path)),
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
		offsets.sort(Reflect.compare);
		var result = new StringBuf(), cursor = 0;
		for (offset in offsets) {
			result.add(file.slice(cursor, offset));
			result.add(edits.get(offset));
			cursor = offset;
		}
		result.add(file.slice(cursor, file.bytes.length));
		var edited = result.toString(), config = new ProjectFormat().forFile(path);
		if (Formatter.format(file.text, config) == file.text)
			edited = Formatter.format(edited, config) ?? edited;
		File.saveContent(path, edited);
	}

	/** The roots of its own `path` resolves against, before the shared ones: its package root, then its project's source roots. */
	function rootsFor(path:String, source:String):Array<LintRoot> {
		var roots:Array<LintRoot> = [],
			root = ModulePath.packageRoot(Path.directory(path), ModulePath.declaredPackage(source)),
			manifest = nearestManifest(path);
		if (root != null)
			roots.push({path: root, packagePrefix: null});
		if (manifest != null)
			for (projectRoot in manifestRoots(manifest, []))
				addTo(roots, projectRoot);
		return roots;
	}

	/** Whether the manifest at `manifestPath` enables `compat = ["haxe"]`. */
	static function isManifestCompatHaxe(manifestPath:String):Bool {
		try {
			var raw:Dynamic = PackageManifest.decode(manifestPath, File.getContent(manifestPath));
			var compat:Dynamic = raw == null ? null : raw.compat;
			if (compat is Array)
				for (entry in (cast compat:Array<Dynamic>))
					if (entry == "haxe")
						return true;
		} catch (_:haxe.Exception) {}
		return false;
	}

	/** The manifest (haxeon.toml) in the file's directory or the nearest one above it. */
	public static function nearestManifest(path:String):Null<String> {
		var directory = Path.directory(FileSystem.absolutePath(path));
		while (true) {
			var manifest = PackageManifest.find(directory);
			if (manifest != null)
				return manifest;
			var parent = Path.directory(directory);
			if (parent == directory || parent == "")
				return null;
			directory = parent;
		}
	}

	/** A manifest's source roots and, through its path dependencies, theirs. `visiting` stops a dependency cycle. */
	function manifestRoots(manifest:String, visiting:Array<String>):Array<LintRoot> {
		var key = FileSystem.absolutePath(manifest), cached = projectRoots.get(key);
		if (cached != null)
			return cached;
		if (visiting.indexOf(key) >= 0)
			return [];
		visiting.push(key);
		var roots:Array<LintRoot> = [], directory = Path.directory(key), raw:Dynamic = null;
		try
			raw = PackageManifest.decodeResolved(key, File.getContent(key))
		catch (_:haxe.Exception) {}
		if (raw != null) {
			var sourceRoots:Null<Array<String>> = raw.sourceRoots;
			var unscoped:Array<String> = (raw.unscopedSourceRoots is Array) ? cast raw.unscopedSourceRoots : [];
			var rootPackage:Null<String> = (raw.rootPackage is String) && (cast raw.rootPackage:String).length > 0
				? cast raw.rootPackage : null;
			for (sourceRoot in sourceRoots ?? ["src"]) {
				var prefix = rootPackage != null && unscoped.indexOf(sourceRoot) < 0 ? rootPackage : null;
				addTo(roots, {path: Path.join([directory, sourceRoot]), packagePrefix: prefix});
			}
			var dependencies:Dynamic = raw.dependencies;
			if (dependencies != null)
				for (name in Reflect.fields(dependencies)) {
					var location = PackageManifest.dependencyDirectory(Reflect.field(dependencies, name), name, key);
					if (location != null) {
						var dependencyManifest = PackageManifest.find(Path.isAbsolute(location) ? location : Path.join([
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
			var program = load(Path.join([base, module]));
			if (program == null && root.packagePrefix != null) {
				var prefixParts = root.packagePrefix.split(".");
				if (count > prefixParts.length && startsWithSegments(parts, prefixParts)) {
					var stripped = parts.slice(prefixParts.length, count).join("/") + ".hx";
					program = load(Path.join([base, stripped]));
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
					if (FileSystem.exists(dir) && FileSystem.isDirectory(dir)) {
						for (entry in FileSystem.readDirectory(dir)) {
							if (!StringTools.endsWith(entry, ".hx"))
								continue;
							var full = Path.join([dir, entry]);
							if (FileSystem.isDirectory(full))
								continue;
							var modName = entry.substr(0, entry.length - 3);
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
		var dirs:Array<String> = [Path.join([base, parts.join("/")])];
		if (root.packagePrefix != null) {
			var prefixParts = root.packagePrefix.split(".");
			if (parts.length >= prefixParts.length && startsWithSegments(parts, prefixParts)) {
				var stripped = parts.slice(prefixParts.length).join("/");
				var prefixedDir = stripped.length == 0 ? base : Path.join([base, stripped]);
				if (dirs.indexOf(prefixedDir) < 0)
					dirs.push(prefixedDir);
			}
		}
		return dirs;
	}

	static function addModuleExportedSymbols(program:AstProgram, moduleImportPath:String,
			primaryName:Null<String>, out:Map<String, String>, includeMembers:Bool):Void {
		inline function regType(name:String):Void {
			if (name == null || name.length == 0)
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
		if (FileSystem.exists(path) && !FileSystem.isDirectory(path))
			try
				program = new Parser(new Lexer(new SourceFile(path, File.getContent(path))).tokenize()).parseProgram()
			catch (_:haxe.Exception) {}
		programs.set(path, program);
		return program;
	}
}
