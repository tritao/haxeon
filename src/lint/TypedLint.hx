package lint;

import build.BuildEnvironment;
import build.BuildEnvironment.BuildProfile;
import build.LiveEntryPoints;
import build.WorkspaceManifest;
import compiler.Compiler;
import compiler.Compiler.AnalysisResult;
import compiler.backend.BackendTargets;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.driver.CompilerServerProtocol;
import compiler.driver.CompilerServerProtocol.LintedFile;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.formatter.Formatter;
import compiler.formatter.ProjectFormat;
import compiler.modules.ModulePath;
import compiler.semantic.AliasTable.ModuleNamespaceUse;
import compiler.service.FunctionLambdas;
import compiler.service.LanguageService;
import compiler.service.SharedMutableStatics;
import compiler.service.SourceEdits;
import compiler.service.TypedSharedMutableStatics;
import compiler.service.UndisposedFields;
import compiler.service.UnreachableFunctions.UnreachableAnalysis;
import compiler.types.TypedAst.DiscardedResult;
import compiler.types.TypedAst.IntegerTextUse;
import compiler.types.TypedAst.LambdaTrailingValue;
import compiler.types.TypedAst.MutexDeferRelease;
import compiler.types.TypedAst.NonExceptionThrow;
import compiler.types.TypedAst.TypedefMutation;
import compiler.types.TypedAst.UnboundLocal;
import compiler.types.TypedAst.UnclosedDisposable;
import compiler.types.typing.TypingFailure;
import compiler.core.Paths;
import lint.SharedLint.LintMember;
import lint.SharedLint.ModuleMentions;
import lint.SharedLint.UnreachableMemberSpec;
import lint.WorkspaceProjects.LintedProject;
import platform.Target;
import platform.TargetLayout;
import project.PackageManifest;
import project.ProjectDiscovery;
import project.ResolvedPackage;
import project.ResolvedProject;
import sys.FileSystem;
import sys.io.File;
import workspace.EditorSources;
import workspace.ProjectWorkspace;
import workspace.ProjectWorkspace.HaxeProjectConfiguration;
import workspace.WorkspaceFiles;

/** One thing a typed rule reports: where, and what it says there. */
typedef TypedFinding = {
	final span:SourceSpan;
	final message:String;

	/** Optional deduplication key (e.g. symbol name) combined with `(file, line)` when set. */
	final ?dedupKey:String;
}

/** What a typed rule found: its lines, in file order and then source order, and whether a file's program did not type. */
typedef TypedLintReport = {
	final lines:Array<String>;
	final failed:Bool;

	/** Of a workspace: the projects typed with others and found to have nothing to report (`SharedLint`). */
	final ?cleared:Array<String>;

	/** Of a workspace: the errors that are not findings, as `cannot type` lines; already printed when no server lints it. */
	final ?errors:Array<String>;
}

/** What `TypedLint.findProjects` typed. */
private typedef ProjectsReport = {
	/** The lines of a rule that makes its own; null when they are to be read from what was collected. */
	final lines:Null<Array<String>>;

	final linted:Array<String>;
	final skipped:Array<String>;
	final failed:Bool;
	final cleared:Array<String>;
}

/**
 * The lint rules that need the compiler's analysis, one per run:
 *
 * - `unbound-local`: each local whose type nothing fixes (`var x;` never assigned, `var list = []` never used with a type), which
 *   therefore settles to Dynamic, as in Haxe. The compiler gives no warning for one; this names them, so code can be audited.
 * - `module-namespace`: each module-level variable or function named through its module's name (`Settings.hits` with
 *   `import pack.Settings`), a Haxeon extension Haxe rejects (AliasTable.ModuleNamespaceUse). Haxe's forms are an import of the
 *   member or its full path, so code that must also compile with Haxe can find each use.
 * - `throw-non-exception`: each `throw` whose value's static type is not Exception or a subclass of it (a String, Dynamic, an
 *   enum), which a catch of Exception sees wrapped in a ValueException. Code that throws only exceptions never needs the wrap.
 * - `function-lambda`, a fix rather than a report: `haxeon lint --fix` reports and writes as arrows the `function` lambdas whose
 *   syntax shows an arrow means the same (FunctionLambdas), and hands the files with the others here. Each of those ends in an
 *   expression, which an arrow returns, so it is written as an arrow only when every typing of it shows that changes nothing:
 *   its type returns Void, or the expression is Void (`TypedProgram.lambdaTrailingValues`). A lambda no analysis typed keeps its
 *   form.
 * - `integer-text`: each use of String's integer positions and sizes (`length`, `charCodeAt`, `charAt`, `substr`,
 *   `substring`, integer `indexOf` and `lastIndexOf`, `StringBuf.addSub`), which ADR 0012 moves to the compatibility package
 *   in its step 5. Code that should not depend on them (`std`, `packages/ui`) is held to `TextIndex` and the views by this rule.
 *   The files of one project are typed in one analysis with every file's module a root, which finds the uses in the program's
 *   bodies and in those it types for their errors alone, such as an abstract's member nothing calls
 *   (`AnalysisResult.integerTextUses`).
 * - `no-typedef-mutation`: each in-place field mutation (`x.field = ...`, `x.field += ...`, `x.field++`, `--x.field`) on an
 *   anonymous structural `typedef` (`TAnonymous`), which emits structural field dispatch on HashLink (`AnalysisResult.typedefMutations`).
 * - `discarded-result`: each `std.Result` (or `Null<std.Result>`) discarded in statement position or as a contextual-void
 *   lambda body (`AnalysisResult.discardedResults`). Also converts E1033 diagnostics for `std.Result` into lint findings.
 * - `unclosed-disposable`: each local initialized from a freshly constructed/owned `std.Disposable` value that is never
 *   disposed (`dispose()` / `close()`, including inside `defer` or `scoped var`) and never escapes
 *   (`AnalysisResult.unclosedDisposables`).
 * - `undisposed-field`: each stored field of a `std.Disposable` class that holds a `Disposable` (or a `Null`, `Array` or `Map`
 *   of one) and that the class's own `dispose()` never mentions, directly or through the methods it calls on `this`, unless
 *   the field is marked `@:borrowed` (`UndisposedFields`).
 * - `mutex-defer-release`: each zero-argument `<receiver>.acquire()` call on a `std.thread.Mutex` instance receiver with
 *   no matching `<receiver>.release()` call in the same function or lambda body (`AnalysisResult.mutexDeferReleases`).
 * - `shared-mutable-static`: each `static var` (or module-level `var`) with storage and each `static final` (or module-level
 *   `final`) whose resolved type transitively holds mutable state (`TypedSharedMutableStatics`), merged with token-based
 *   `SharedMutableStatics` for inactive `#if` branches and deduplicated per `(file, line, name)`.
 * - `unreachable`: each function of a project that its program never runs (`UnreachableFunctions`). In an executable
 *   project (`entry` set), reachability starts from the entry point(s), live host hooks, `@:keep`/`@:expose`/`@:native`/
 *   `@:test`, and `__init__`. In a library project (no `entry`), every `public` declaration of the library is treated as a
 *   reachability root while unused `private`/`internal` helpers are reported. Dependency library modules are never flagged as
 *   unreachable merely because a downstream executable does not call them.
 * - `missing-import`: each name that does not resolve and that an import would bring in, with the imports that would (a type
 *   declared beside its module's own type, named from another module). With `--fix` a name that one import brings in gets it, in
 *   order among the file's imports, and the files are typed again until no import is added: an analysis stops at the first errors
 *   it meets. A name several imports could bring in is left for the author to choose.
 *
 * The rules read the analysis where the editor does: each file's project is found and configured by `ProjectWorkspace` (the nearest
 * haxeon.toml or .hxml) and analyzed by `LanguageService.analyze`, with the file's module as the entry. The typer records the locals it
 * settles (`TypedProgram.unboundLocals`) and the throws of a non-exception (`TypedProgram.nonExceptionThrows`), and only for bodies
 * that typed: a body whose typing failed is not reported, though the analysis that fails with it still reports the other bodies'
 * (`TypingFailure`). The language service keeps a session, whose modules keep each unit's facts, so an analysis reports those of
 * the bodies an earlier one typed too (`AnalysisResult.unboundLocals`). Module-namespace uses come from the
 * canonical code of the analyzed modules, which a failed analysis does not give. `haxeon lint` runs these in a tool of its own
 * (`LintMain`), since the command line does not link the compiler.
 *
 * The read-only rules of a project's files are read from a compile server's session instead (`findInSession`) when the command
 * line reaches one: the warm compiler `haxeon check` keeps for the project, whose modules and bodies are not typed again.
 */
class TypedLint {
	/** The language service the files are typed through (`service`), made on first use: a session's lint has its compiler. */
	var languageService:Null<LanguageService> = null;

	/** The sources of the projects the workspace found, which the language service is given before it types (`service`). */
	final sources = new EditorSources();

	/**
	 * The compiler of the server session a lint reads (`findInSession`), whose spans name their files on disk; null for a lint
	 * through the language service, whose spans name the workspace's compiler paths.
	 */
	final session:Null<Compiler>;

	final workspace = new ProjectWorkspace();
	final stdlib:String;
	final stdlibRoot:String;

	/** The typed rules, by name. */
	public static final RULES = [
		"unbound-local",
		"module-namespace",
		"throw-non-exception",
		"function-lambda",
		"integer-text",
		"no-typedef-mutation",
		"discarded-result",
		"unclosed-disposable",
		"undisposed-field",
		"mutex-defer-release",
		"shared-mutable-static",
		"unreachable",
		"missing-import"
	];

	final rule:String;

	/** The findings so far, by the absolute path of the file they are in, and the places already listed. */
	final found:Map<String, Array<TypedFinding>> = [];

	final seen:Map<String, Bool> = [];

	/** The modules typed so far, by configuration: a file whose module an earlier analysis typed is not analyzed again. */
	final typed:Map<String, Bool> = [];

	final reportedErrors:Map<String, Bool> = [];

	/** The errors that are not findings, as `cannot type` lines in the order met; printed as met unless `quiet`. */
	final errorLines:Array<String> = [];

	var quiet = false;

	/** True when `findWorkspace` drives `Compiler` instances directly so spans map straight via `physicalPath`. */
	var workspaceDirect = false;

	/** For `missing-import`: each unresolved name of a linted file, by the file's absolute path, with the imports that would bring it in. */
	final missingImports:Map<String, Array<{span:SourceSpan, candidates:Array<String>}>> = [];

	/** The absolute paths of the files being linted. */
	final linted:Map<String, Bool> = [];

	/** Whether each file a finding was in turns this run's rule off (`turnedOff`), by its absolute path. */
	final off:Map<String, Bool> = [];

	/** For `function-lambda`: whether every typing of each lambda ending in an expression agrees with its arrow, by file and offset. */
	final voidLambdas:Map<String, Map<Int, Bool>> = [];

	function new(rule:String, stdlib:String, ?session:Compiler) {
		if (RULES.indexOf(rule) < 0)
			throw new InternalError('Unknown typed lint rule "$rule"');
		this.rule = rule;
		this.stdlib = stdlib;
		this.session = session;
		this.stdlibRoot = absolute(stdlib);
		this.workspace.materializeGenerators = true;
	}

	function service():LanguageService {
		var made = languageService;
		if (made == null) {
			made = new LanguageService(stdlib);
			made.recordsLambdaTrailingValues = rule == "function-lambda";
			languageService = made;
		}
		sources.flush(made);
		return made;
	}

	static function absolute(path:String):String
		return Paths.normalize(Paths.isAbsolute(path) ? path : Paths.join([Sys.getCwd(), path]));

	/**
	 * Reports what `rule` finds in `paths` (relative ones against `base`), one line each as `path:line: ...` with the path as given,
	 * and returns 1 when it found anything or a file's program did not type, else 0. The programs are typed with the standard library
	 * at `stdlib`.
	 */
	public static function run(rule:String, paths:Array<String>, base:String, stdlib:String = "stdlib",
			fix = false):Int {
		if (rule == "function-lambda")
			return fixFunctionLambdas(paths, base, stdlib);
		if (rule == "missing-import" && fix)
			return fixMissingImports(paths, base, stdlib);
		var report = find(rule, paths, base, stdlib);
		for (line in report.lines)
			Sys.println(line);
		return report.lines.length > 0 || report.failed ? 1 : 0;
	}

	/** `run` for files of a workspace's projects, which are typed together where they can be (`findFiles`). */
	public static function runFiles(rule:String, paths:Array<String>, base:String, stdlib:String = "stdlib"):Int {
		var report = findFiles(rule, [for (path in paths) {
			display: path,
			absolute: Paths.normalize(Paths.isAbsolute(path) ? path : Paths.join([base, path]))
		}], stdlib);
		for (line in report.lines)
			Sys.println(line);
		return report.lines.length > 0 || report.failed ? 1 : 0;
	}

	/** The lines `run` prints, in file order and then source order, and whether a file's program did not type. */
	public static function find(rule:String, paths:Array<String>, base:String,
			stdlib:String = "stdlib"):TypedLintReport {
		var lint = new TypedLint(rule, stdlib), failed = false;
		var files:Array<LintedFile> = [for (path in paths) {
			display: path,
			absolute: Paths.normalize(Paths.isAbsolute(path) ? path : Paths.join([base, path]))
		}];
		for (file in files)
			lint.linted.set(file.absolute, true);
		if (rule == "unreachable")
			failed = !lint.findUnreachable([for (file in files) file.absolute]);
		else if (rule == "missing-import") {
			lint.analyzeEach([for (file in files) file.absolute]);
		} else
			failed = !lint.analyzeTogether([for (file in files) file.absolute]);
		// An analysis that failed only on names an import brings in (or dropped Results) failed on this rule's findings.
		if (rule == "missing-import" || rule == "discarded-result")
			failed = lint.errorLines.length > 0;
		return {lines: lint.lines(files), failed: failed};
	}

	/**
	 * Runs a read-only typed lint rule (`CompilerServerProtocol.PROJECT_LINT_RULES`) across every project declared in
	 * `workspaceFile`, printing findings sorted by file and line, and returns 1 when any finding or typing error occurred.
	 */
	public static function runWorkspace(rule:String, workspaceFile:String, filterPaths:Array<String>, base:String,
			stdlib:String = "stdlib", ?policyFile:String):Int {
		var report = findWorkspace(rule, workspaceFile, filterPaths, base, stdlib, policyFile);
		for (line in report.lines)
			Sys.println(line);
		return report.lines.length > 0 || report.failed ? 1 : 0;
	}

	/**
	 * Runs a read-only typed lint rule across a workspace's resolved project graph. Each non-excluded `.hx` source file
	 * (respecting `[lint]` `exclude` and `excludeFiles`, and `[lint.excludeFilesByRule]` for this rule, from `policyFile` /
	 * `workspaceFile` and optional `filterPaths`) is assigned to a single
	 * owning project (preferring its root package, otherwise the smallest project whose transitive dependencies include it),
	 * and each project with owned files is analyzed once with full transitive dependencies, package scoping, generated sources,
	 * and FFI declarations. The projects are first typed together, which clears those with nothing to report (`SharedLint`); only
	 * the others get a compiler of their own, as every one does without `shareTyping`, which reports the same. A compile server
	 * gives the compilers it kept of the last lint as `warm`; with it the errors are left to the report's `errors`.
	 */
	public static function findWorkspace(rule:String, workspaceFile:String, filterPaths:Array<String>, base:String,
			stdlib:String = "stdlib", ?policyFile:String, shareTyping = true, ?warm:LintCompilers):TypedLintReport {
		if (CompilerServerProtocol.PROJECT_LINT_RULES.indexOf(rule) < 0)
			throw new InternalError('Rule "$rule" does not support --workspace (supported: ${CompilerServerProtocol.PROJECT_LINT_RULES.join(", ")})');
		var lint = new TypedLint(rule, stdlib);
		lint.quiet = warm != null;
		var workspace = WorkspaceManifest.load(workspaceFile),
			workspaceFiles = WorkspaceFiles.load(workspaceFile, policyFile);
		var normalizedFilters = [
			for (raw in filterPaths)
				Paths.removeTrailingSlashes(Paths.normalize(Paths.isAbsolute(raw) ? raw : Paths.join([base, raw])))
		];
		function matchesFilters(path:String):Bool {
			if (normalizedFilters.length == 0)
				return true;
			var normalized = Paths.removeTrailingSlashes(Paths.normalize(path));
			for (filter in normalizedFilters)
				if (normalized == filter || StringTools.startsWith(normalized, Paths.addTrailingSlash(filter)))
					return true;
			return false;
		}
		var report = lint.findProjects(WorkspaceProjects.of(rule, workspace, workspaceFiles),
			path -> !workspaceFiles.excludes(path) && workspaceFiles.excludedRules(path).indexOf(rule) < 0
			&& matchesFilters(path),
			shareTyping, warm, workspaceFiles);
		return {
			lines: report.lines ?? lint.lines([for (path in report.linted) {display: path, absolute: path}]),
			failed: report.failed,
			cleared: report.cleared,
			errors: lint.errorLines
		};
	}

	/**
	 * What `rule` finds in `files`, sources of a workspace's projects: the files of each project are typed as those of a project the
	 * workspace lists are (`findProjects`), so that projects share what they type, with each other and through a compile server's `warm`
	 * with the lint before, and one whose own program types is linted, whatever `find` makes of its files. A
	 * file's project is that of its nearest haxeon.toml, as `ProjectWorkspace` finds it; the files of another kind of project, of none
	 * and of one that does not resolve are typed as `find` types them. So are, for `missing-import`, those of the projects with an
	 * error, since an analysis stops at the first errors it meets; the others name nothing an import would bring in.
	 */
	public static function findFiles(rule:String, files:Array<LintedFile>, stdlib:String,
			?warm:LintCompilers):TypedLintReport {
		if (CompilerServerProtocol.WORKSPACE_LINT_RULES.indexOf(rule) < 0)
			throw new InternalError('Rule "$rule" is not one a server lints across projects');
		// It judges a file by every project that owns it, so each is typed whole.
		if (rule == "unreachable")
			return findUnreachableIn(files, stdlib, warm != null);
		var lint = new TypedLint(rule, stdlib),
			projects:Array<LintedProject> = [],
			wanted:Map<String, Bool> = [],
			canonical:Map<String, String> = [],
			manifests:Map<String, Null<String>> = [],
			known:Map<String, Bool> = [];
		lint.quiet = warm != null;
		for (file in files) {
			if (lint.stdlibRelative(file.absolute) != null)
				continue;
			var directory = Paths.directory(file.absolute);
			if (!manifests.exists(directory))
				manifests.set(directory, soleManifest(directory));
			var manifest = manifests.get(directory);
			if (manifest == null)
				continue;
			var path = canonicalPath(file.absolute);
			canonical.set(file.absolute, path);
			wanted.set(path, true);
			if (!known.exists(manifest)) {
				known.set(manifest, true);
				projects.push({name: manifest, manifestPath: manifest});
			}
		}
		var report = lint.findProjects(projects, path -> wanted.exists(path), true, warm),
			typed:Map<String, Bool> = [for (path in report.linted) path => true],
			placed:Array<LintedFile> = [],
			rest:Array<String> = [];
		for (path in report.skipped)
			typed.remove(path);
		for (file in files) {
			var path = canonical.get(file.absolute);
			if (path != null && typed.exists(path))
				placed.push({absolute: path, display: file.display});
			else {
				placed.push(file);
				rest.push(file.absolute);
				lint.linted.set(file.absolute, true);
			}
		}
		var failed = report.failed;
		if (rest.length > 0) {
			lint.workspaceDirect = false;
			if (rule == "missing-import") {
				lint.analyzeEach(rest);
			} else if (!lint.analyzeTogether(rest))
				failed = true;
		}
		if (rule == "missing-import" || rule == "discarded-result")
			failed = lint.errorLines.length > 0;
		return {lines: lint.lines(placed), failed: failed, cleared: report.cleared, errors: lint.errorLines};
	}

	/** `find` for `unreachable`; `quiet` leaves the errors to the report's `errors`. */
	static function findUnreachableIn(files:Array<LintedFile>, stdlib:String, quiet:Bool):TypedLintReport {
		var lint = new TypedLint("unreachable", stdlib);
		lint.quiet = quiet;
		for (file in files)
			lint.linted.set(file.absolute, true);
		var failed = !lint.findUnreachable([for (file in files) file.absolute]);
		return {lines: lint.lines(files), failed: failed, errors: lint.errorLines};
	}

	/** The haxeon.toml that configures the files in `directory`, null when another file does or shares in it. */
	static function soleManifest(directory:String):Null<String> {
		var files = ProjectWorkspace.nearestConfigurations(directory);
		return files.length == 1 && PackageManifest.isManifestName(Paths.withoutDirectory(files[0])) ? files[0] : null;
	}

	/**
	 * Types the files of `projects` that `takes` accepts, by their canonical paths, and collects what the rule finds in them
	 * (`lines`): each file as a source of one project. `linted` are those files, sorted. Without `workspaceFiles`,
	 * the caller types the files that are left some other way: those of a project that does not resolve are not among them, and
	 * `skipped` are those this did not judge. `unreachable` reads `workspaceFiles` and answers with its own `lines`.
	 */
	function findProjects(projects:Array<LintedProject>, takes:(path:String) -> Bool, shareTyping:Bool,
			?warm:LintCompilers, ?workspaceFiles:WorkspaceFiles):ProjectsReport {
		var lint = this;
		workspaceDirect = true;
		var members:Array<{
			name:String,
			project:ResolvedProject,
			target:Target,
			layout:TargetLayout,
			sources:Array<{path:String, pkg:ResolvedPackage, isRoot:Bool}>
		}> = [];
		var ownerByFile:Map<String, {index:Int, isEntry:Bool, isRoot:Bool, depCount:Int, pkg:ResolvedPackage}> = [];
		var resolver = new project.PackageResolver(ProjectDiscovery.sourceAcquirer(false), true);
		var fileCache:Map<String, String> = [];
		var canonCache:Map<String, String> = [];
		inline function cachedCanon(path:String):String {
			var cached = canonCache.get(path);
			if (cached != null)
				return cached;
			var resolved = Paths.normalize(FileSystem.exists(path) ? FileSystem.fullPath(path) : path);
			canonCache.set(path, resolved);
			return resolved;
		}
		for (member in projects) {
			var project:Null<ResolvedProject> = try ProjectDiscovery.resolveWith(resolver, member.manifestPath, null,
				null,
				false) catch (error:haxe.Exception) {
					if (workspaceFiles != null)
						throw error;
					null;
				};
			if (project == null)
				continue;
			var target = Target.parse(project.manifest.target),
				layout = new TargetLayout(BuildEnvironment.ofProject(project, BuildProfile.Debug, target)),
				depCount = project.packages.packages.length,
				entryModule = project.manifest.entry,
				memberIndex = members.length,
				candidates:Array<{path:String, pkg:ResolvedPackage, isRoot:Bool}> = [];
			function consider(pkg:ResolvedPackage, isRoot:Bool):Void {
				for (src in pkg.sources) {
					if (!StringTools.endsWith(src, ".hx"))
						continue;
					var abs = cachedCanon(src);
					if (!takes(abs))
						continue;
					var isEntry = false;
					var currentEntry = entryModule;
					if (isRoot && currentEntry != null) {
						var base = Paths.withoutExtension(Paths.withoutDirectory(abs));
						var entryLeaf = compiler.core.QualifiedName.last(currentEntry);
						if (base == entryLeaf)
							isEntry = projectFileInfo(abs, pkg, true, null, currentEntry, fileCache).module
								== currentEntry;
					}
					candidates.push({path: abs, pkg: pkg, isRoot: isRoot});
					var existing = ownerByFile.get(abs);
					if (existing == null
						|| (isEntry && !existing.isEntry)
						|| (isEntry == existing.isEntry && isRoot && !existing.isRoot)
						|| (isEntry == existing.isEntry && isRoot == existing.isRoot && depCount < existing.depCount))
						ownerByFile.set(abs,
							{index: memberIndex, isEntry: isEntry, isRoot: isRoot, depCount: depCount, pkg: pkg});
				}
			}
			consider(project.rootPackage, true);
			for (pkg in project.packages.packages)
				consider(pkg, false);
			members.push({
				name: member.name,
				project: project,
				target: target,
				layout: layout,
				sources: candidates
			});
		}
		var ownedByMember:Array<Array<{path:String, pkg:ResolvedPackage, isRoot:Bool}>> = [for (_ in members) []];
		var allLintedPaths:Array<String> = [];
		for (abs => owner in ownerByFile) {
			ownedByMember[owner.index].push({path: abs, pkg: owner.pkg, isRoot: owner.isRoot});
			lint.linted.set(abs, true);
			allLintedPaths.push(abs);
		}
		allLintedPaths.sort(Reflect.compare);
		if (rule == "unreachable" && workspaceFiles != null) {
			var report = findWorkspaceUnreachable(lint, members, ownedByMember, allLintedPaths, workspaceFiles, stdlib,
				shareTyping, fileCache, canonCache, warm);
			return {
				lines: report.lines,
				linted: allLintedPaths,
				skipped: [],
				failed: report.failed,
				cleared: report.cleared ?? []
			};
		}
		function prepare(memberIndex:Int):LintMember {
			var entry = members[memberIndex], project = entry.project, owned = ownedByMember[memberIndex];
			return new LintMember(entry.name, project, entry.layout, inputs -> [for (item in owned) {
				var info = projectFileInfo(item.path, item.pkg, item.isRoot, inputs.packageRoots,
					project.manifest.entry, fileCache);
				{
					path: item.path, relPath: info.relPath, source: info.source, module: info.module,
					dependency: !item.isRoot
				};
			}], fileCache);
		}
		var failed = false,
			prepared:Map<Int, LintMember> = [];
		for (memberIndex in 0...members.length) {
			var owned = ownedByMember[memberIndex];
			owned.sort((left, right) -> Reflect.compare(left.path, right.path));
			if (owned.length > 0)
				try
					prepared.set(memberIndex, prepare(memberIndex))
				catch (_:haxe.Exception) {
					// Reported below, when the member's turn comes.
				}
		}
		var clean = !shareTyping ? [] : SharedLint.clean([for (memberIndex in 0...members.length) {
			var member = prepared.get(memberIndex);
			if (member != null) member;
		}], stdlib, (compiler, result) -> [for (finding in lint.findings(compiler, result)) {
			var path = lint.diskPathOf(finding.span.file);
			if (lint.linted.exists(path)) path;
		}], warm);
		var skipped:Array<String> = [];
		for (memberIndex in 0...members.length) {
			if (ownedByMember[memberIndex].length == 0)
				continue;
			var known = prepared.get(memberIndex);
			if (known != null && clean.indexOf(known) >= 0)
				continue;
			// The per-file analyses of the rule, or of a project whose inputs are not whole, tell what is wrong.
			if (workspaceFiles == null && (known == null || rule == "missing-import")) {
				for (item in ownedByMember[memberIndex])
					skipped.push(item.path);
				continue;
			}
			var member = known ?? prepare(memberIndex);
			try {
				var typed = typeMember(member, warm);
				lint.collect(lint.findings(typed.compiler, typed.result));
			} catch (failure:TypingFailure) {
				lint.collectFailed(failure);
				lint.reportErrors(failure);
				failed = true;
			} catch (error:CompileError) {
				lint.reportErrors(error);
				failed = true;
			}
		}
		if (rule == "discarded-result")
			failed = lint.errorLines.length > 0;
		return {
			lines: null,
			linted: allLintedPaths,
			skipped: skipped,
			failed: failed,
			cleared: [for (member in clean) member.name]
		};
	}

	/**
	 * Types `member` with a compiler of its own. An analysis that fails tells only of the bodies it typed itself (`TypingFailure`), not
	 * of those an earlier one did, so a kept compiler is not used for a program that fails: the member is typed with a new one, and
	 * neither is kept.
	 */
	function typeMember(member:LintMember, warm:Null<LintCompilers>):{compiler:Compiler, result:AnalysisResult} {
		if (warm != null) {
			var kept = member.compiler(stdlib, warm), isNew = warm.isNew(kept);
			try
				return {compiler: kept, result: LintMember.analyze(kept, member.modules)}
			catch (error:CompileError) {
				warm.discard(kept);
				if (isNew)
					throw error;
			}
		}
		var made = member.compiler(stdlib);
		return {compiler: made, result: LintMember.analyze(made, member.modules)};
	}

	/** Derives the relative path, source text, and compiler module identity for `absPath` within `pkg`. */
	static function projectFileInfo(absPath:String, pkg:ResolvedPackage, isRoot:Bool,
			?packageRoots:Array<project.CompilerInputs.PackageSourceRoot>, ?entry:String,
			?fileCache:Map<String, String>):{
				relPath:String,
				source:String,
				module:String
			} {
		var normalized = Paths.normalize(absPath),
			cached = fileCache == null ? null : fileCache.get(normalized),
			source = cached != null ? cached : File.getContent(normalized),
			bestRoot:Null<String> = null,
			bestRel:Null<String> = null;
		if (fileCache != null && cached == null)
			fileCache.set(normalized, source);
		for (sourceRoot in pkg.sourceRoots) {
			var normRoot = Paths.removeTrailingSlashes(Paths.normalize(FileSystem.exists(sourceRoot)
				? FileSystem.fullPath(sourceRoot) : sourceRoot));
			if (StringTools.startsWith(normalized, Paths.addTrailingSlash(normRoot)))
				if (bestRoot == null || normRoot.byteLength() > bestRoot.byteLength()) {
					bestRoot = normRoot;
					bestRel = normalized.removePrefix(Paths.addTrailingSlash(normRoot));
				}
		}
		var relPath = bestRel ?? Paths.withoutDirectory(normalized),
			relative = ModulePath.fromFile(relPath);
		if (bestRoot == null)
			return {relPath: relPath, source: source, module: relative};
		if (packageRoots != null) {
			for (pkgRoot in packageRoots) {
				var normPkgRoot = Paths.removeTrailingSlashes(Paths.normalize(FileSystem.exists(pkgRoot.path)
					? FileSystem.fullPath(pkgRoot.path) : pkgRoot.path));
				if (normPkgRoot == bestRoot) {
					var declared = ModulePath.declaredPackage(source);
					return {
						relPath: relPath,
						source: source,
						module: ModulePath.inPackageRoot(relative, pkgRoot.packageName, declared)
					};
				}
			}
			return {relPath: relPath, source: source, module: relative};
		}
		for (unscoped in pkg.unscopedSourceRoots)
			if (Paths.removeTrailingSlashes(Paths.normalize(FileSystem.exists(unscoped)
				? FileSystem.fullPath(unscoped) : unscoped)) == bestRoot)
				return {relPath: relPath, source: source, module: relative};
		var prefix = project.CompilerInputs.sourceRootPackage(pkg, isRoot, entry);
		if (prefix == null)
			return {relPath: relPath, source: source, module: relative};
		var declared = ModulePath.declaredPackage(source);
		return {relPath: relPath, source: source, module: ModulePath.inPackageRoot(relative, prefix, declared)};
	}

	/**
	 * What `find` reports for `rule`, one a compile server lints (`CompilerServerProtocol.LINT_RULES`), over `files`, sources of
	 * the program in `session`: the warm compiler of a server's session (`CompilerSession`), prepared as a check of the files'
	 * project prepares it, so what that check typed is not typed again. One analysis types the program from its `entry` with each
	 * file's module a root, as `analyzeTogether` types a configuration's files, and requires the entry as the check does, so it is
	 * the check's own analysis, off the editor's fast paths (`AnalysisTransaction.tryFastAnalysis`). The lint facts of what it does
	 * not type again are those the session's modules keep (`AnalysisResult.unboundLocals`). Each error that is not a finding goes to
	 * `error` as met, as a `cannot type` line. Null, without an analysis, when a file is not a source of the session's program.
	 */
	public static function findInSession(session:Compiler, entry:String, rule:String, files:Array<LintedFile>,
			error:(String) -> Void):Null<TypedLintReport> {
		var lint = new TypedLint(rule, "", session);
		lint.quiet = true;
		var byPath:Map<String, String> = [];
		for (name => state in session.modules)
			byPath.set(absolute(state.source.physicalPath), name);
		var roots:Array<String> = [];
		for (file in files) {
			var module = byPath.get(file.absolute);
			if (module == null)
				return null;
			lint.linted.set(file.absolute, true);
			if (roots.indexOf(module) < 0)
				roots.push(module);
		}
		var failed = false;
		try {
			// No semantic models: the rules read none, and the modules the check parsed kept no tokens to build them from.
			lint.collect(lint.findings(session, session.analyze(entry, null, {
				requireEntry: true,
				roots: roots,
				repairsSyntax: true,
				indexSemantics: false
			})));
		} catch (failure:TypingFailure) {
			lint.collectFailed(failure);
			lint.reportErrors(failure);
			failed = true;
		} catch (failure:CompileError) {
			lint.reportErrors(failure);
			failed = true;
		}
		if (rule == "discarded-result")
			failed = lint.errorLines.length > 0;
		for (line in lint.errorLines)
			error(line);
		return {lines: lint.lines(files), failed: failed};
	}

	/** The lines of the findings in `files`, in their order and then in source order. */
	function lines(files:Array<LintedFile>):Array<String> {
		var lines:Array<String> = [];
		for (file in files) {
			var findings = found.get(file.absolute);
			if (findings == null)
				continue;
			found.remove(file.absolute);
			findings.sort((left, right) -> left.span.start - right.span.start);
			for (finding in findings)
				lines.push('${file.display}:${finding.span.file.lineColumnAt(finding.span.start).line}: ${finding.message}');
		}
		return lines;
	}

	/**
	 * Writes as arrows the `function` lambdas of `paths` that FunctionLambdas finds and that syntax or the typer shows an arrow
	 * writes the same, reformatting a file that was formatted before; 1 when a file's program did not type, which is left as it is.
	 */
	static function fixFunctionLambdas(paths:Array<String>, base:String, stdlib:String):Int {
		var lint = new TypedLint("function-lambda", stdlib), failed = false, projects = new ProjectFormat();
		for (path in paths) {
			var absolute = Paths.normalize(Paths.isAbsolute(path) ? path : Paths.join([base, path]));
			if (!lint.analyze(absolute)) {
				failed = true;
				continue;
			}
			var source = File.getContent(absolute), proven = lint.voidLambdas.get(absolute) ?? [];
			if (LintSuppressions.rulesOff(source).exists("function-lambda"))
				continue;
			var edits = new SourceEdits(new compiler.core.Source.SourceFile(absolute, source)), converted = 0;
			for (lambda in FunctionLambdas.find(absolute, source))
				if (lambda.proven || proven.get(lambda.start) == true) {
					FunctionLambdas.convert(edits, lambda);
					converted++;
				}
			if (converted == 0)
				continue;
			var config = projects.forFile(absolute), edited = edits.apply();
			if (Formatter.format(source, config) == source)
				edited = Formatter.format(edited, config) ?? edited;
			File.saveContent(absolute, edited);
		}
		return failed ? 1 : 0;
	}

	/**
	 * Adds to `paths` the import each name needs that one import brings in, and types the files again until none is added; prints
	 * what is left, names several imports could bring in and other errors, and returns 1 when anything is left.
	 */
	static function fixMissingImports(paths:Array<String>, base:String, stdlib:String):Int {
		var projects = new ProjectFormat(),
			absolutes = [for (path in paths) Paths.normalize(Paths.isAbsolute(path) ? path : Paths.join([base, path]))];
		// An import added once and still wanted did not resolve the name, so it is not added again and the passes end.
		var addedTo:Map<String, Array<String>> = [];
		while (true) {
			// Each pass starts afresh: the files it reads have changed.
			var lint = new TypedLint("missing-import", stdlib), added = 0;
			lint.quiet = true;
			for (path in absolutes)
				lint.linted.set(path, true);
			lint.analyzeEach(absolutes);
			for (path in absolutes) {
				var source = File.getContent(path),
					edited = source,
					imports:Array<String> = [],
					earlier = addedTo.get(path) ?? [];
				for (missing in lint.missingImports.get(path) ?? [])
					if (missing.candidates.length == 1 && imports.indexOf(missing.candidates[0]) < 0
						&& earlier.indexOf(missing.candidates[0]) < 0)
						imports.push(missing.candidates[0]);
				for (candidate in imports) {
					var insertion = compiler.service.ImportOrder.insertion(edited,
						compiler.service.ImportOrder.tokens(path, edited), candidate),
						edits = new SourceEdits(new SourceFile(path, edited));
					edits.replace(insertion.offset, insertion.offset, insertion.text);
					edited = edits.apply();
				}
				addedTo.set(path, earlier.concat(imports));
				if (imports.length == 0)
					continue;
				var config = projects.forFile(path);
				if (Formatter.format(source, config) == source)
					edited = Formatter.format(edited, config) ?? edited;
				File.saveContent(path, edited);
				added += imports.length;
			}
			if (added > 0)
				continue;
			var left = 0;
			for (path in paths) {
				var absolute = Paths.normalize(Paths.isAbsolute(path) ? path : Paths.join([base, path]));
				for (missing in lint.missingImports.get(absolute) ?? []) {
					Sys.println('$path:${missing.span.file.lineColumnAt(missing.span.start).line}: '
						+ 'one of these imports is needed: ${[for (candidate in missing.candidates) 'import $candidate;'].join(" ")}');
					left++;
				}
			}
			for (line in lint.errorLines)
				Sys.stderr().writeString(line + "\n");
			return left > 0 || lint.errorLines.length > 0 ? 1 : 0;
		}
	}

	/**
	 * Records the lambdas one analysis typed, by file. One typed more than once in it (a generic function's variants) is proven
	 * only if every typing agrees; a later analysis that types it again replaces what an earlier one said, which may have typed it
	 * around another file's error.
	 */
	function recordLambdas(lambdas:Array<LambdaTrailingValue>):Void {
		var analysis:Map<String, Map<Int, Bool>> = [];
		for (lambda in lambdas) {
			var path = workspace.diskPath(lambda.span.file.path), byStart = analysis.get(path);
			if (byStart == null)
				analysis.set(path, byStart = []);
			byStart.set(lambda.span.start, lambda.arrowAgrees && byStart.get(lambda.span.start) != false);
		}
		for (path => byStart in analysis) {
			var known = voidLambdas.get(path);
			if (known == null)
				voidLambdas.set(path, known = []);
			for (start => agrees in byStart)
				known.set(start, agrees);
		}
	}

	/** If `path` lies inside the configured `stdlib` directory, returns its relative path (e.g. `std/text/Storage.hx`, stripping `compat/`). */
	function stdlibRelative(path:String):Null<String> {
		var prefix = Paths.addTrailingSlash(stdlibRoot);
		if (!StringTools.startsWith(path, prefix))
			return null;
		var relative = path.removePrefix(prefix);
		return StringTools.startsWith(relative, "compat/") ? relative.removePrefix("compat/") : relative;
	}

	/** The normalized absolute disk path of a span's file, the key of `linted` and `found`. */
	function diskPathOf(file:SourceFile):String
		return session != null || workspaceDirect ? absolute(file.physicalPath) : normalizedDiskPath(file.path);

	/** Maps a compiler span file path back to the normalized absolute disk path used as keys in `linted` and `found`. */
	function normalizedDiskPath(compilerPath:String):String {
		var disk = workspace.diskPath(compilerPath);
		if (Paths.isAbsolute(disk))
			return Paths.normalize(disk);
		var inStdlib = Paths.normalize(Paths.join([stdlibRoot, disk]));
		if (sys.FileSystem.exists(inStdlib))
			return inStdlib;
		var inCompat = Paths.normalize(Paths.join([stdlibRoot, "compat", disk]));
		if (sys.FileSystem.exists(inCompat))
			return inCompat;
		return Paths.normalize(Paths.join([Sys.getCwd(), disk]));
	}

	/**
	 * Types the files of each configuration in one grouped analysis, every file's module a root, so each project is typed
	 * and scanned once. Files inside `stdlib/` are analyzed via the compiler's stdlib root instead of being injected as
	 * duplicate workspace documents. False when a configuration's program does not type.
	 */
	function analyzeTogether(paths:Array<String>):Bool {
		var groups:Map<String, Array<String>> = [], order:Array<String> = [], first:Map<String, Null<String>> = [];
		for (path in paths) {
			var stdRel = stdlibRelative(path), module:String, scope:String, configPath:Null<String>;
			if (stdRel != null) {
				service().update(stdRel, File.getContent(path), path);
				module = ModulePath.fromFile(stdRel);
				scope = "default";
				configPath = null;
			} else {
				workspace.includeDocument(path, File.getContent(path), sources, _ -> false);
				var refreshed = workspace.refresh(path, sources, false);
				if (refreshed == null)
					continue;
				module = ModulePath.fromFile(refreshed);
				var configuration = workspace.configurationFor(path);
				scope = configuration == null ? "default" : configuration.id;
				configPath = path;
			}
			var group = groups.get(scope);
			if (group == null) {
				group = [];
				groups.set(scope, group);
				order.push(scope);
				first.set(scope, configPath);
			}
			if (group.indexOf(module) < 0)
				group.push(module);
		}
		var typedAll = true;
		for (scope in order) {
			var modules = groups.get(scope);
			if (modules == null || modules.length == 0)
				continue;
			var sample = first.get(scope);
			if (sample == null)
				service().configure("default", "default", compiler.backend.BackendTargets.defines("hl"));
			else
				configureFor(sample);
			try {
				collect(findings(service().compiler, service().analyze(modules[0], null, modules)));
			} catch (failure:TypingFailure) {
				collectFailed(failure);
				reportErrors(failure);
				typedAll = false;
			} catch (error:CompileError) {
				reportErrors(error);
				typedAll = false;
			}
		}
		return typedAll;
	}

	/** What this run's rule finds in the bodies that typed of an analysis that failed. */
	function collectFailed(failure:TypingFailure):Void
		switch rule {
			case "unbound-local": collect(unbound(failure.unboundLocals));
			case "throw-non-exception": collect(nonExceptions(failure.nonExceptionThrows));
			case "no-typedef-mutation": collect(typedefMutations(failure.typedefMutations));
			case "discarded-result": collect(discardedResults(failure.discardedResults));
			case "unclosed-disposable": collect(unclosedDisposables(failure.unclosedDisposables));
			case "mutex-defer-release": collect(mutexDeferReleases(failure.mutexDeferReleases));
			default:
		}

	function configureFor(path:String):Void {
		var configuration = workspace.configurationFor(path);
		if (configuration == null)
			service().configure("default", "default", compiler.backend.BackendTargets.defines("hl"));
		else
			service().configure(configuration.id, configuration.scopeId, configuration.defines.copy(),
				configuration.ffi,
				configuration.ffiIdentity, configuration.nullSafety.copy(), null, null, null,
				configuration.escapingClosures.copy(), null, null, configuration.compatHaxe);
	}

	/**
	 * Types the program of `modules`, the first its entry, for its errors alone, as `LanguageService.analyze` finds them, but without
	 * what an editor reads of it: the semantic models, and after a failure the syntax of each module it met.
	 */
	function errorsOf(modules:Array<String>):AnalysisResult
		return service().compiler.analyze(modules[0], null, {
			roots: modules,
			repairsSyntax: true,
			indexSemantics: false,
			auditsNoGc: true
		});

	/** By file: the errors `typeTogether` found in it, when they are all its own analysis would find that no other file's does. */
	final ownErrors:Map<String, Array<compiler.core.Diagnostic>> = [];

	/** How many times `typeTogether` types what is left of a configuration's files together before it leaves them to `analyze`. */
	static inline final JOINT_ANALYSES = 12;

	/**
	 * `analyze` for each of `paths`, for `missing-import`, with as few analyses as tell the same: one by one, a project's files take one
	 * each, over much the same modules.
	 */
	function analyzeEach(paths:Array<String>):Void {
		var others = typeTogether(paths);
		for (path in paths) {
			var own = ownErrors.get(path);
			if (own == null)
				analyze(path);
			else
				reportErrors(new CompileError(own[0], own.slice(1)));
		}
		// Those in files not among `paths`, which the analysis of a file that reads them would report.
		if (others.length > 0)
			reportErrors(new CompileError(others[0], others.slice(1)));
	}

	/**
	 * Types `paths` together, a configuration at a time, and gives the errors met in other files. Only two outcomes tell what
	 * the analyses of single files would. One without an error has typed them all (`typed`). One whose bodies failed
	 * (`TypingFailure`) typed every body, and met nothing before that would have stopped it, so a file with an error in it is answered
	 * (`ownErrors`). The files that may read one with an error are left to analyses of their own, since what is checked after the bodies
	 * may stop those, and the rest is typed together again.
	 */
	function typeTogether(paths:Array<String>):Array<compiler.core.Diagnostic> {
		var groups:Map<String, Map<String, String>> = [],
			order:Array<String> = [],
			others:Array<compiler.core.Diagnostic> = [];
		for (path in paths) {
			workspace.includeDocument(path, File.getContent(path), sources, _ -> false);
			var compilerPath = workspace.refresh(path, sources, false);
			if (compilerPath == null)
				continue;
			var configuration = workspace.configurationFor(path),
				scope = configuration == null ? "default" : configuration.id,
				group = groups.get(scope);
			if (group == null) {
				groups.set(scope, group = []);
				order.push(scope);
			}
			group.set(ModulePath.fromFile(compilerPath), path);
		}
		for (scope in order) {
			var pathOf = groups.get(scope) ?? [],
				pending = [for (module in pathOf.keys()) module],
				later:Array<String> = [],
				mentions:Null<ModuleMentions> = null;
			if (pending.length < 2)
				continue;
			pending.sort(Reflect.compare);
			configureFor(pathOf.get(pending[0]) ?? "");
			for (_ in 0...JOINT_ANALYSES) {
				if (pending.length < 2) {
					// What was left out may still be answered together, once those it was left out for are.
					pending = pending.concat(later);
					later = [];
					if (pending.length < 2)
						break;
				}
				try {
					for (name in errorsOf(pending).moduleNames)
						typed.set(scope + ":" + name, true);
					pending = later;
					later = [];
				} catch (error:CompileError) {
					var compiler = service().compiler, broken:Array<String> = [], bodies = error is TypingFailure;
					for (diagnostic in error.diagnostics) {
						var state = compiler.moduleForPath(diagnostic.span.file.path),
							path = state == null ? null : pathOf.get(state.name);
						if (state != null && broken.indexOf(state.name) < 0)
							broken.push(state.name);
						if (!bodies)
							continue;
						if (path == null)
							others.push(diagnostic);
						else {
							var own = ownErrors.get(path);
							if (own == null)
								ownErrors.set(path, own = []);
							own.push(diagnostic);
						}
					}
					var known = mentions ?? new ModuleMentions(compiler);
					mentions = known;
					var apart = known.apartFrom(pending, broken);
					if (apart.length == pending.length)
						break;
					if (!bodies)
						for (module in pending)
							if (broken.indexOf(module) < 0 && apart.indexOf(module) < 0)
								later.push(module);
					pending = apart;
				}
			}
		}
		return others;
	}

	/** Types the program of the file at `path` unless an earlier analysis did; false when it does not type. */
	function analyze(path:String):Bool {
		workspace.includeDocument(path, File.getContent(path), sources, _ -> false);
		var compilerPath = workspace.refresh(path, sources, false);
		if (compilerPath == null)
			return false;
		var configuration = workspace.configurationFor(path),
			scope = configuration == null ? "default" : configuration.id,
			module = ModulePath.fromFile(compilerPath);
		configureFor(path);
		if (typed.exists(scope + ":" + module))
			return true;
		try {
			var result = rule == "missing-import" ? errorsOf([module]) : service().analyze(module);
			// An analysis types the bodies its entry reaches, so a fix that needs every lambda of a file analyzes that file's own
			// module, whatever an earlier one reached.
			if (rule == "function-lambda") {
				typed.set(scope + ":" + module, true);
				recordLambdas(result.lambdaTrailingValues);
			} else {
				for (name in result.moduleNames)
					typed.set(scope + ":" + name, true);
				collect(findings(service().compiler, result));
			}
			return true;
		} catch (failure:TypingFailure) {
			switch rule {
				case "unbound-local": collect(unbound(failure.unboundLocals));
				case "throw-non-exception": collect(nonExceptions(failure.nonExceptionThrows));
				case "no-typedef-mutation": collect(typedefMutations(failure.typedefMutations));
				case "discarded-result": collect(discardedResults(failure.discardedResults));
				case "unclosed-disposable": collect(unclosedDisposables(failure.unclosedDisposables));
				case "mutex-defer-release": collect(mutexDeferReleases(failure.mutexDeferReleases));
				// Its bodies that typed are kept for the next analysis, which types them no more: their lambdas count now.
				case "function-lambda": recordLambdas(failure.lambdaTrailingValues);
				default:
			}
			reportErrors(failure);
		} catch (error:CompileError) {
			reportErrors(error);
		}
		return false;
	}

	/**
	 * Runs library-aware `unreachable` analysis across the resolved workspace members owning `allLintedPaths`.
	 *
	 * Phase 1 analyzes every workspace member that owns at least one linted file: library members (no `entry`) root all
	 * `public` APIs and member-level `@:allow(...)` exports; executable members (`entry` set) root from their entry point
	 * and live host hooks.
	 *
	 * Phase 2 runs lazily only when at least one linted candidate remains unreached after Phase 1: it checks unanalyzed
	 * workspace manifests that share a source root with (multi-entry apps) or depend directly/transitively on an
	 * unresolved owner (e.g. `[[projects]]` test harnesses using `@:privateAccess`/`@:access`, class-level `@:allow`, or
	 * cross-package subclasses), recording only `globalReached` without judging or reporting errors on those extra
	 * manifests.
	 */
	static function findWorkspaceUnreachable(lint:TypedLint, members:Array<{
		name:String,
		project:ResolvedProject,
		target:Target,
		layout:TargetLayout,
		sources:Array<{path:String, pkg:ResolvedPackage, isRoot:Bool}>
	}>, ownedByMember:Array<Array<{
		path:String,
		pkg:ResolvedPackage,
		isRoot:Bool
	}>>, allLintedPaths:Array<String>,
			workspaceFiles:WorkspaceFiles, stdlib:String, shareTyping:Bool = true,
			?fileCache:Map<String, String>, ?canonCache:Map<String, String>, ?warm:LintCompilers):TypedLintReport {
		var filesCache = fileCache ?? new Map<String, String>(),
			pathCache = canonCache ?? new Map<String, String>(),
			failed = false,
			globalReached:Map<String, Bool> = [],
			analyzedMembers:Map<Int, Bool> = [],
			clearedNames:Array<String> = [],
			candidates:Map<String, {
				fn:compiler.service.UnreachableFunctions.UnreachableFunction,
				isLibrary:Bool,
				entries:Array<String>,
				owners:Array<Int>
			}> = [];

		inline function cachedCanonical(path:String):String {
			var cached = pathCache.get(path);
			if (cached != null)
				return Paths.removeTrailingSlashes(cached);
			var resolved = canonicalPath(path);
			pathCache.set(path, resolved);
			return resolved;
		}

		function recordResult(memberIndex:Int, entryModule:Null<String>,
				found:compiler.service.UnreachableFunctions.UnreachableAnalysis, recordCandidates:Bool,
				sharedWithOwners:Null<Map<Int, Bool>>):Void {
			for (name in found.reached.keys())
				globalReached.set(name, true);
			if (entryModule == null) {
				if (recordCandidates)
					for (unreachedFunction in found.unreached) {
						var existing = candidates.get(unreachedFunction.name);
						if (existing == null)
							candidates.set(unreachedFunction.name, {
								fn: unreachedFunction,
								isLibrary: true,
								entries: [],
								owners: [memberIndex]
							});
						else if (existing.owners.indexOf(memberIndex) < 0)
							existing.owners.push(memberIndex);
					}
			} else if (recordCandidates) {
				for (unreachedFunction in found.unreached) {
					var existing = candidates.get(unreachedFunction.name);
					if (existing == null)
						candidates.set(unreachedFunction.name, {
							fn: unreachedFunction,
							isLibrary: false,
							entries: [entryModule],
							owners: [memberIndex]
						});
					else {
						if (!existing.isLibrary && existing.entries.indexOf(entryModule) < 0)
							existing.entries.push(entryModule);
						if (existing.owners.indexOf(memberIndex) < 0)
							existing.owners.push(memberIndex);
					}
				}
			} else if (sharedWithOwners != null) {
				for (name => candidate in candidates) {
					if (candidate.isLibrary || globalReached.exists(name)
						|| candidate.entries.indexOf(entryModule) >= 0)
						continue;
					for (ownerIndex in candidate.owners)
						if (sharedWithOwners.exists(ownerIndex)) {
							candidate.entries.push(entryModule);
							break;
						}
				}
			}
		}

		function collectMemberFiles(memberIndex:Int, extraOwned:Array<{
			path:String,
			pkg:ResolvedPackage,
			isRoot:Bool
		}>):Array<{
			path:String,
			pkg:ResolvedPackage,
			isRoot:Bool
		}> {
			var project = members[memberIndex].project,
				memberFiles:Array<{path:String, pkg:ResolvedPackage, isRoot:Bool}> = [],
				fileSeen:Map<String, Bool> = [];
			function addMemberFile(path:String, pkg:ResolvedPackage, isRoot:Bool):Void {
				if (!fileSeen.exists(path)) {
					fileSeen.set(path, true);
					memberFiles.push({path: path, pkg: pkg, isRoot: isRoot});
				}
			}
			for (src in project.rootPackage.sources) {
				if (!StringTools.endsWith(src, ".hx"))
					continue;
				var abs = cachedCanonical(src);
				if (workspaceFiles.excludes(abs))
					continue;
				addMemberFile(abs, project.rootPackage, true);
			}
			for (item in extraOwned)
				addMemberFile(item.path, item.pkg, item.isRoot);
			memberFiles.sort((left, right) -> Reflect.compare(left.path, right.path));
			return memberFiles;
		}

		function buildLintMember(memberIndex:Int, memberFiles:Array<{
			path:String,
			pkg:ResolvedPackage,
			isRoot:Bool
		}>):LintMember {
			var entry = members[memberIndex], project = entry.project;
			return new LintMember(entry.name, project, entry.layout, inputs -> [for (item in memberFiles) {
				var info = projectFileInfo(item.path, item.pkg, item.isRoot, inputs.packageRoots,
					project.manifest.entry, filesCache);
				{
					path: item.path, relPath: info.relPath, source: info.source, module: info.module,
					dependency: !item.isRoot
				};
			}], filesCache);
		}

		function rootsFor(member:LintMember, entryModule:Null<String>):Array<String> {
			if (entryModule != null)
				return [entryModule];
			var libModules:Array<String> = [], modSeen:Map<String, Bool> = [];
			for (src in member.sources)
				if (!src.dependency && !modSeen.exists(src.module)) {
					modSeen.set(src.module, true);
					libModules.push(src.module);
				}
			return libModules.length > 0 ? libModules : member.modules.copy();
		}

		function analyzeMember(memberIndex:Int, extraOwned:Array<{
			path:String,
			pkg:ResolvedPackage,
			isRoot:Bool
		}>, recordCandidates:Bool, sharedWithOwners:Null<Map<Int, Bool>>, ?prepared:LintMember):Void {
			analyzedMembers.set(memberIndex, true);
			var entry = members[memberIndex],
				project = entry.project,
				entryModule = project.manifest.entry;

			var compiler:Null<Compiler> = null;
			try {
				var member:LintMember;
				if (prepared != null) {
					member = prepared;
				} else {
					var memberFiles = collectMemberFiles(memberIndex, extraOwned);
					if (memberFiles.length == 0)
						return;
					member = buildLintMember(memberIndex, memberFiles);
				}
				var roots = rootsFor(member, entryModule),
					key = warm == null ? "" : "unreachable member\n"
						+ member.reachabilityKey(stdlib, entryModule, roots, recordCandidates),
					known = warm == null ? null : warm.recall(key, member.readFile),
					answer:Null<UnreachableAnalysis> = known == null ? null : known.found[0];
				if (answer != null) {
					recordResult(memberIndex, entryModule, answer, recordCandidates, sharedWithOwners);
					return;
				}
				compiler = member.compiler(stdlib);
				if (entryModule == null) {
					var libModules = roots;
					if (libModules.length > 0) {
						var libModuleMap:Map<String, Bool> = [for (name in libModules) name => true];
						var analysis = compiler.analyze(compiler.modules.ModuleReachability.NO_ENTRY, null, {
							requireEntry: false,
							roots: libModules,
							repairsSyntax: true,
							indexSemantics: false,
							readsBodies: true
						});
						var found = compiler.service.UnreachableFunctions.findInTyped(compiler, analysis,
							recordCandidates ? libModules : [], libModuleMap);
						answer = found;
						recordResult(memberIndex, null, found, recordCandidates, sharedWithOwners);
					}
				} else {
					var exported = [for (point in LiveEntryPoints.ALL) entryModule + "." + point];
					compiler.setExportedFunctions(exported);
					var analysis = compiler.analyze(entryModule, null, {
						requireEntry: true,
						repairsSyntax: true,
						indexSemantics: false,
						readsBodies: true
					});
					var ownInGraph:Array<String> = [];
					if (recordCandidates)
						for (name in analysis.moduleNames) {
							var state = compiler.modules.get(name);
							if (state != null && !state.packageCode && !state.source.isStandardLibrarySource)
								ownInGraph.push(name);
						}
					var found = compiler.service.UnreachableFunctions.findInTyped(compiler, analysis, ownInGraph, null,
						entryModule, exported);
					answer = found;
					recordResult(memberIndex, entryModule, found, recordCandidates, sharedWithOwners);
				}
				if (warm != null && answer != null) {
					var texts:Map<String, String> = [];
					member.addTexts(texts);
					warm.remember(key, {found: [answer], failed: []}, compiler, texts);
				}
			} catch (error:CompileError) {
				if (recordCandidates) {
					lint.reportErrors(error);
					failed = true;
				}
			} catch (_:haxe.Exception) {
				if (recordCandidates)
					failed = true;
			}
			if (compiler != null) {
				compiler.retireSources();
				compiler.close();
			}
		}

		// Phase 1: analyze every workspace member owning at least one linted file, sharing typing across compatible members.
		var phase1Indices:Array<Int> = [];
		for (memberIndex in 0...members.length)
			if (ownedByMember[memberIndex].length > 0)
				phase1Indices.push(memberIndex);

		var preparedPhase1:Map<Int, LintMember> = [];
		if (shareTyping && phase1Indices.length >= 2) {
			var specs:Array<UnreachableMemberSpec> = [];
			for (memberIndex in phase1Indices) {
				var memberFiles = collectMemberFiles(memberIndex, ownedByMember[memberIndex]);
				if (memberFiles.length == 0) {
					analyzedMembers.set(memberIndex, true);
					continue;
				}
				try {
					var member = buildLintMember(memberIndex, memberFiles),
						entryModule = members[memberIndex].project.manifest.entry,
						roots = rootsFor(member, entryModule);
					preparedPhase1.set(memberIndex, member);
					if (roots.length > 0)
						specs.push({
							index: memberIndex,
							member: member,
							entryModule: entryModule,
							roots: roots,
							recordCandidates: true
						});
				} catch (_:haxe.Exception) {
					// Reported below via standalone fallback.
				}
			}
			if (specs.length >= 2) {
				var answered = SharedLint.analyzeUnreachable(specs, stdlib, (spec, found) -> {
					recordResult(spec.index, spec.entryModule, found, true, null);
				}, warm);
				for (memberIndex in answered) {
					analyzedMembers.set(memberIndex, true);
					clearedNames.push(members[memberIndex].name);
				}
			}
		}

		for (memberIndex in phase1Indices) {
			if (analyzedMembers.exists(memberIndex))
				continue;
			analyzeMember(memberIndex, ownedByMember[memberIndex], true, null, preparedPhase1.get(memberIndex));
		}

		// Phase 2: lazily check unanalyzed sibling/dependent workspace manifests when linted candidates remain.
		function unresolvedOwners():Map<Int, Bool> {
			var owners:Map<Int, Bool> = [];
			for (name => candidate in candidates) {
				if (globalReached.exists(name))
					continue;
				if (!lint.linted.exists(lint.diskPathOf(candidate.fn.span.file)))
					continue;
				for (ownerIndex in candidate.owners)
					owners.set(ownerIndex, true);
			}
			return owners;
		}

		function hasAnyOwner(owners:Map<Int, Bool>):Bool {
			for (_ in owners.keys())
				return true;
			return false;
		}

		var remaining = unresolvedOwners();
		if (hasAnyOwner(remaining)) {
			var ownerInfo:Map<Int, {
				root:String,
				sourceRoots:Array<String>,
				sourceFiles:Map<String, Bool>,
				friends:Array<String>,
				isExecutable:Bool,
				tokens:Array<String>
			}> = [];
			function currentTokensFor(ownerIndex:Int):Array<String> {
				var tokenSeen:Map<String, Bool> = [], tokens:Array<String> = [];
				for (name => candidate in candidates)
					if (!globalReached.exists(name) && candidate.owners.indexOf(ownerIndex) >= 0)
						for (token in candidateTriggerTokens(name))
							if (!tokenSeen.exists(token)) {
								tokenSeen.set(token, true);
								tokens.push(token);
							}
				return tokens;
			}

			for (ownerIndex in remaining.keys()) {
				var ownerProject = members[ownerIndex].project;
				var srcFiles:Map<String, Bool> = [];
				for (src in ownerProject.rootPackage.sources)
					if (StringTools.endsWith(src, ".hx"))
						srcFiles.set(cachedCanonical(src), true);
				ownerInfo.set(ownerIndex, {
					root: cachedCanonical(ownerProject.root),
					sourceRoots: [for (r in ownerProject.rootPackage.sourceRoots) cachedCanonical(r)],
					sourceFiles: srcFiles,
					friends: ownerProject.manifest.friends,
					isExecutable: ownerProject.manifest.entry != null,
					tokens: currentTokensFor(ownerIndex)
				});
			}

			function fileMentionsAny(path:String, tokens:Array<String>):Bool {
				var abs = cachedCanonical(path);
				if (workspaceFiles.excludes(abs))
					return false;
				var cached = filesCache.get(abs);
				var text:String;
				if (cached == null) {
					text = FileSystem.exists(abs) ? File.getContent(abs) : "";
					filesCache.set(abs, text);
				} else {
					text = cached;
				}
				for (token in tokens)
					if (text.contains(token))
						return true;
				return false;
			}

			function memberMentionsAny(otherIndex:Int, ownerRoot:String, tokens:Array<String>):Bool {
				if (tokens.length == 0)
					return false;
				var otherProject = members[otherIndex].project;
				for (src in otherProject.rootPackage.sources)
					if (StringTools.endsWith(src, ".hx") && fileMentionsAny(src, tokens))
						return true;
				// Also scan intermediate executable dependencies (e.g. an example harness run by a test project).
				for (dep in otherProject.packages.packages) {
					if (dep.manifest.entry == null || cachedCanonical(dep.root) == ownerRoot)
						continue;
					for (src in dep.sources)
						if (StringTools.endsWith(src, ".hx") && fileMentionsAny(src, tokens))
							return true;
				}
				return false;
			}

			var phase2Queue:Array<{
				index:Int,
				tier:Int,
				depCount:Int,
				forOwners:Array<Int>,
				sharedOwners:Map<Int, Bool>
			}> = [];
			for (otherIndex in 0...members.length) {
				if (analyzedMembers.exists(otherIndex))
					continue;
				var otherProject = members[otherIndex].project;
				var otherSourceRoots = [for (r in otherProject.rootPackage.sourceRoots) cachedCanonical(r)];
				var otherDepRoots:Map<String, String> = [];
				for (dep in otherProject.packages.packages)
					otherDepRoots.set(cachedCanonical(dep.root), dep.name);

				var bestTier = 3,
					forOwners:Array<Int> = [],
					sharedOwners:Map<Int, Bool> = [];
				for (ownerIndex => info in ownerInfo) {
					var sharesRoot = false;
					for (otherRoot in otherSourceRoots)
						if (info.sourceRoots.indexOf(otherRoot) >= 0) {
							sharesRoot = true;
							break;
						}
					if (!sharesRoot)
						for (src in otherProject.rootPackage.sources)
							if (StringTools.endsWith(src, ".hx") && info.sourceFiles.exists(cachedCanonical(src))) {
								sharesRoot = true;
								break;
							}
					if (sharesRoot) {
						bestTier = 0;
						forOwners.push(ownerIndex);
						sharedOwners.set(ownerIndex, true);
						continue;
					}
					var depName = otherDepRoots.get(info.root);
					if (depName == null)
						continue;
					var isDirect = otherProject.rootPackage.dependencies.indexOf(depName) >= 0;
					var tier = isDirect ? 1 : 2;
					var needsTokenMatch = !info.isExecutable
						&& info.friends.indexOf(otherProject.rootPackage.name) < 0;
					if (!needsTokenMatch || memberMentionsAny(otherIndex, info.root, info.tokens)) {
						if (tier < bestTier)
							bestTier = tier;
						forOwners.push(ownerIndex);
					}
				}
				if (forOwners.length > 0)
					phase2Queue.push({
						index: otherIndex,
						tier: bestTier,
						depCount: otherProject.packages.packages.length,
						forOwners: forOwners,
						sharedOwners: sharedOwners
					});
			}

			phase2Queue.sort((left, right) -> {
				if (left.tier != right.tier)
					return left.tier - right.tier;
				if (left.depCount != right.depCount)
					return left.depCount - right.depCount;
				return left.index - right.index;
			});

			function itemStillNeeded(item:{
				index:Int,
				tier:Int,
				depCount:Int,
				forOwners:Array<Int>,
				sharedOwners:Map<Int, Bool>
			}):Bool {
				var otherName = members[item.index].project.rootPackage.name;
				for (ownerIndex in item.forOwners) {
					if (!remaining.exists(ownerIndex))
						continue;
					if (item.sharedOwners.exists(ownerIndex))
						return true;
					var info = ownerInfo.get(ownerIndex);
					if (info == null || info.isExecutable || info.friends.indexOf(otherName) >= 0
						|| memberMentionsAny(item.index, info.root, currentTokensFor(ownerIndex)))
						return true;
				}
				return false;
			}

			// Probe the cheapest candidate(s) lazily first so a single direct test/sibling hit exits immediately;
			// batch any larger remaining Phase 2 set via SharedLint when `shareTyping` is enabled.
			var probeLimit = shareTyping ? 2 : phase2Queue.length,
				probed = 0,
				queuePos = 0;
			while (queuePos < phase2Queue.length && probed < probeLimit) {
				var item = phase2Queue[queuePos++];
				if (!itemStillNeeded(item))
					continue;
				probed++;
				analyzeMember(item.index, [], false, item.sharedOwners);
				remaining = unresolvedOwners();
				if (!hasAnyOwner(remaining))
					break;
			}

			if (hasAnyOwner(remaining) && queuePos < phase2Queue.length) {
				var batchItems:Array<{
					index:Int,
					tier:Int,
					depCount:Int,
					forOwners:Array<Int>,
					sharedOwners:Map<Int, Bool>
				}> = [];
				while (queuePos < phase2Queue.length) {
					var item = phase2Queue[queuePos++];
					if (itemStillNeeded(item))
						batchItems.push(item);
				}
				if (batchItems.length >= 2 && shareTyping) {
					var specs:Array<UnreachableMemberSpec> = [],
						preparedPhase2:Map<Int, LintMember> = [],
						sharedByIndex:Map<Int, Map<Int, Bool>> = [];
					for (item in batchItems) {
						sharedByIndex.set(item.index, item.sharedOwners);
						var memberFiles = collectMemberFiles(item.index, []);
						if (memberFiles.length == 0) {
							analyzedMembers.set(item.index, true);
							continue;
						}
						try {
							var member = buildLintMember(item.index, memberFiles),
								entryModule = members[item.index].project.manifest.entry,
								roots = rootsFor(member, entryModule);
							preparedPhase2.set(item.index, member);
							if (roots.length > 0)
								specs.push({
									index: item.index,
									member: member,
									entryModule: entryModule,
									roots: roots,
									recordCandidates: false
								});
						} catch (_:haxe.Exception) {}
					}
					if (specs.length >= 2) {
						var answered = SharedLint.analyzeUnreachable(specs, stdlib, (spec, found) -> {
							recordResult(spec.index, spec.entryModule, found, false, sharedByIndex.get(spec.index));
						}, warm);
						for (memberIndex in answered)
							analyzedMembers.set(memberIndex, true);
						remaining = unresolvedOwners();
					}
					if (hasAnyOwner(remaining))
						for (item in batchItems) {
							if (analyzedMembers.exists(item.index) || !itemStillNeeded(item))
								continue;
							analyzeMember(item.index, [], false, item.sharedOwners, preparedPhase2.get(item.index));
							remaining = unresolvedOwners();
							if (!hasAnyOwner(remaining))
								break;
						}
				} else {
					for (item in batchItems) {
						if (!itemStillNeeded(item))
							continue;
						analyzeMember(item.index, [], false, item.sharedOwners);
						remaining = unresolvedOwners();
						if (!hasAnyOwner(remaining))
							break;
					}
				}
			}
		}

		lint.collect([
			for (name => candidate in candidates)
				if (!globalReached.exists(name))
				{
					span: candidate.fn.span,
					message: candidate.isLibrary
						? 'function $name is never run from any public API'
						: 'function $name is never run from ${describeEntries(candidate.entries)}'
				}
		]);
		var files:Array<LintedFile> = [for (path in allLintedPaths) {display: path, absolute: path}];
		return {lines: lint.lines(files), failed: failed, cleared: clearedNames, errors: lint.errorLines};
	}

	static function canonicalPath(path:String):String
		return Paths.removeTrailingSlashes(Paths.normalize(FileSystem.exists(path) ? FileSystem.fullPath(path) : path));

	/** Identifier tokens that a cross-package caller must mention to reach an unreached library candidate `name`. */
	static function candidateTriggerTokens(name:String):Array<String> {
		var tokens:Array<String> = [];
		var parts = name.splitOnceLast(".");
		var member = parts != null ? parts.after : name;
		var ownerFull = parts != null ? parts.before : "";
		var ownerParts = ownerFull.splitOnceLast(".");
		var ownerShort = ownerParts != null ? ownerParts.after : ownerFull;
		if (member == "new") {
			if (!ownerShort.isEmpty())
				tokens.push(ownerShort);
		} else {
			if (!member.isEmpty())
				tokens.push(member);
			if ((StringTools.startsWith(member, "get_") || StringTools.startsWith(member, "set_"))
				&& member.byteLength() > 4)
				tokens.push(member.removePrefix(StringTools.startsWith(member, "get_") ? "get_" : "set_"));
			if (!ownerShort.isEmpty() && (StringTools.startsWith(ownerFull, "_") || ownerFull.contains("._")))
				tokens.push(ownerShort);
		}
		return tokens;
	}

	static function describeEntries(entries:Array<String>):String
		return entries.length == 1 ? 'the entry (${entries[0]})' : 'any entry (${entries.join(", ")})';

	/**
	 * The `unreachable` rule over `paths`:
	 * - Executable projects (`entries.length > 0`) are analyzed from each entry (plus live host entry points) and judge
	 *   only their own modules (not dependency libraries), while recording all functions they reach.
	 * - Library projects (`entries.length == 0`) are analyzed over all of their own modules with every `public` API
	 *   declaration treated as a reachability root, catching unused `private`/`internal` helpers cleanly.
	 * A function is reported only when no analyzed project reaches it.
	 */
	function findUnreachable(paths:Array<String>):Bool {
		var configurations:Array<HaxeProjectConfiguration> = [], ids:Map<String, Bool> = [], failed = false;
		for (path in paths) {
			workspace.includeDocument(path, File.getContent(path), sources, _ -> false);
			workspace.refresh(path, sources, false);
			for (configuration in workspace.configurationsOwning(path))
				if (!ids.exists(configuration.id)) {
					ids.set(configuration.id, true);
					configurations.push(configuration);
				}
		}
		var globalReached:Map<String, Bool> = [],
			candidates:Map<String, {
				fn:compiler.service.UnreachableFunctions.UnreachableFunction,
				isLibrary:Bool,
				entries:Array<String>
			}> = [];
		for (configuration in configurations) {
			service().configure(configuration.id, configuration.scopeId, configuration.defines.copy(),
				configuration.ffi,
				configuration.ffiIdentity, configuration.nullSafety.copy(), configuration.sourcePackages.copy(),
				configuration.documentedPackage, null,
				configuration.escapingClosures.copy(), configuration.classPaths.copy(), null,
				configuration.compatHaxe);
			var compiler = service().compiler;
			try {
				if (configuration.entries.length == 0) {
					var ownModules:Array<String> = [];
					for (name => state in compiler.modules) {
						if (state.source.isStandardLibrarySource)
							continue;
						var disk = workspace.diskPath(state.source.path);
						if (configuration.ownsDirectly(disk))
							ownModules.push(name);
					}
					ownModules.sort(Reflect.compare);
					if (ownModules.length == 0)
						continue;
					var libModuleMap:Map<String, Bool> = [for (name in ownModules) name => true];
					var analysis = compiler.analyze(compiler.modules.ModuleReachability.NO_ENTRY, null, {
						requireEntry: false,
						roots: ownModules,
						repairsSyntax: true,
						indexSemantics: false,
						readsBodies: true
					});
					var found = compiler.service.UnreachableFunctions.findInTyped(compiler, analysis, ownModules,
						libModuleMap);
					for (name in found.reached.keys())
						globalReached.set(name, true);
					for (unreachedFunction in found.unreached)
						if (!candidates.exists(unreachedFunction.name))
							candidates.set(unreachedFunction.name, {
								fn: unreachedFunction,
								isLibrary: true,
								entries: []
							});
				} else {
					for (entry in configuration.entries) {
						// The live host calls these by name; a live build exports them, so they are roots here too.
						var exported = [for (point in LiveEntryPoints.ALL) entry + "." + point];
						compiler.setExportedFunctions(exported);
						var analysis = compiler.analyze(entry, null, {
							requireEntry: true,
							repairsSyntax: true,
							indexSemantics: false,
							readsBodies: true
						});
						var ownInGraph:Array<String> = [];
						for (name in analysis.moduleNames) {
							var state = compiler.modules.get(name);
							if (state == null || state.source.isStandardLibrarySource)
								continue;
							var disk = workspace.diskPath(state.source.path);
							if (configuration.ownsDirectly(disk))
								ownInGraph.push(name);
						}
						var found = compiler.service.UnreachableFunctions.findInTyped(compiler, analysis, ownInGraph,
							null, entry, exported);
						for (name in found.reached.keys())
							globalReached.set(name, true);
						for (unreachedFunction in found.unreached) {
							var existing = candidates.get(unreachedFunction.name);
							if (existing == null)
								candidates.set(unreachedFunction.name, {
									fn: unreachedFunction,
									isLibrary: false,
									entries: [entry]
								});
							else if (!existing.isLibrary && existing.entries.indexOf(entry) < 0)
								existing.entries.push(entry);
						}
					}
				}
			} catch (error:CompileError) {
				reportErrors(error);
				failed = true;
			}
			compiler.setExportedFunctions([]);
		}
		collect([
			for (name => candidate in candidates)
				if (!globalReached.exists(name))
				{
					span: candidate.fn.span,
					message: candidate.isLibrary
						? 'function $name is never run from any public API'
						: 'function $name is never run from ${describeEntries(candidate.entries)}'
				}
		]);
		return !failed;
	}

	/** What this run's rule finds in `result`. */
	function findings(compiler:Compiler, result:AnalysisResult):Array<TypedFinding>
		return switch rule {
			case "unbound-local": unbound(result.unboundLocals);
			case "throw-non-exception": nonExceptions(result.nonExceptionThrows);
			case "integer-text": integerText(result.integerTextUses);
			case "no-typedef-mutation": typedefMutations(result.typedefMutations);
			case "discarded-result": discardedResults(result.discardedResults);
			case "unclosed-disposable": unclosedDisposables(result.unclosedDisposables);
			case "undisposed-field": [
				for (field in UndisposedFields.find(compiler, result)) {
					span: field.span,
					message: UndisposedFields.message(field)
				}
			];
			case "mutex-defer-release": mutexDeferReleases(result.mutexDeferReleases);
			case "shared-mutable-static": sharedMutableStatics(compiler, result);
			case "module-namespace": namespaceUses(result.moduleNamespaceUses);
			default: [];
		};

	/**
	 * Combines type-aware `TypedSharedMutableStatics` with token-based `SharedMutableStatics` (for inactive `#if`
	 * branches), deduplicated by `(file, line, name)` so each mutable static is reported once.
	 */
	function sharedMutableStatics(compiler:Compiler, result:AnalysisResult):Array<TypedFinding> {
		var out:Array<TypedFinding> = [];
		var reported:Map<String, Bool> = [];
		for (item in TypedSharedMutableStatics.find(compiler, result)) {
			var path = diskPathOf(item.span.file);
			var line = item.span.file.lineColumnAt(item.span.start).line;
			var key = '$path:$line:${item.name}';
			if (reported.exists(key))
				continue;
			reported.set(key, true);
			out.push({
				span: item.span,
				message: TypedSharedMutableStatics.message(item),
				dedupKey: item.name
			});
		}
		var scannedFiles:Map<String, Bool> = [];
		for (moduleName in result.moduleNames) {
			var state = compiler.modules.get(moduleName);
			if (state == null || state.source.isStandardLibrarySource)
				continue;
			var file = state.source;
			var path = diskPathOf(file);
			if (scannedFiles.exists(path))
				continue;
			scannedFiles.set(path, true);
			if (TypedSharedMutableStatics.isRuleDisabledInSource(file.text))
				continue;
			var code:Null<Array<compiler.formatter.FormatToken>> = try FormatTokenTools.code(file.path, file.text)
				catch (_:haxe.Exception) null;
			if (code == null)
				continue;
			for (shared in SharedMutableStatics.find(code)) {
				var line = file.lineColumnAt(shared.start).line;
				var key = '$path:$line:${shared.name}';
				if (reported.exists(key))
					continue;
				reported.set(key, true);
				out.push({
					span: new SourceSpan(file, shared.start, shared.start + shared.name.byteLength()),
					message: SharedMutableStatics.message(shared),
					dedupKey: shared.name
				});
			}
		}
		return out;
	}

	/** The uses of String's integer API in the analysis' program and in the bodies it checked alone (`AnalysisResult.integerTextUses`). */
	static function integerText(uses:Array<IntegerTextUse>):Array<TypedFinding>
		return [for (use in uses) {span: use.span, message: ModuleLint.integerText(use)}];

	static function unbound(locals:Array<UnboundLocal>):Array<TypedFinding>
		return [for (local in locals) {span: local.span, message: ModuleLint.unboundLocal(local)}];

	static function nonExceptions(throws:Array<NonExceptionThrow>):Array<TypedFinding>
		return [for (thrown in throws) {span: thrown.span, message: ModuleLint.nonException(thrown)}];

	static function typedefMutations(mutations:Array<TypedefMutation>):Array<TypedFinding>
		return [for (mutation in mutations) {span: mutation.span, message: ModuleLint.typedefMutation(mutation)}];

	static function discardedResults(results:Array<DiscardedResult>):Array<TypedFinding>
		return [for (result in results) {span: result.span, message: ModuleLint.discardedResult(result)}];

	static function unclosedDisposables(disposables:Array<UnclosedDisposable>):Array<TypedFinding>
		return [for (disposable in disposables) {
			span: disposable.span,
			message: ModuleLint.unclosedDisposable(disposable)
		}];

	static function mutexDeferReleases(releases:Array<MutexDeferRelease>):Array<TypedFinding>
		return [for (release in releases) {span: release.span, message: ModuleLint.mutexDeferRelease(release)}];

	static function namespaceUses(uses:Array<ModuleNamespaceUse>):Array<TypedFinding>
		return [for (use in uses)
			{
				span: use.span,
				message: '"${use.written}" names ${use.member} through its module\'s name, which Haxe rejects: '
					+ 'import ${use.member} or write it in full'
			}];

	/**
	 * Whether the file at `path` turns this run's rule off with `// @lint:off` (`LintSuppressions`), read of the disk, whose text
	 * `#if` has not blanked as it may have `file`'s.
	 */
	function turnedOff(path:String, file:SourceFile):Bool {
		var known = off.get(path);
		if (known == null) {
			var source = try File.getContent(path) catch (_:haxe.Exception) file.text;
			known = LintSuppressions.rulesOff(source).exists(rule);
			off.set(path, known);
		}
		return known;
	}

	function collect(findings:Array<TypedFinding>):Void
		for (finding in findings) {
			var path = diskPathOf(finding.span.file);
			if (turnedOff(path, finding.span.file))
				continue;
			var key = finding.dedupKey != null
				? '$path:${finding.span.file.lineColumnAt(finding.span.start).line}:${finding.dedupKey}'
				: '$path:${finding.span.start}:${finding.message}';
			if (seen.exists(key))
				continue;
			seen.set(key, true);
			var list = found.get(path);
			if (list == null)
				found.set(path, list = []);
			list.push(finding);
		}

	/**
	 * A program that does not type is not linted wholly: its errors go to standard error, each once. For `missing-import` an
	 * unresolved name of a linted file that an import would bring in is a finding instead.
	 */
	function reportErrors(error:CompileError):Void
		for (diagnostic in error.diagnostics) {
			if (rule == "missing-import" && diagnostic.importCandidates.length > 0) {
				var path = workspace.diskPath(diagnostic.span.file.path);
				if (linted.exists(path)) {
					recordMissingImport(path, diagnostic);
					continue;
				}
			}
			if (rule == "discarded-result" && diagnostic.code == compiler.core.DiagnosticCode.DROPPED_MUST_USE
				&& isDroppedResultMessage(diagnostic.message)) {
				var path = diskPathOf(diagnostic.span.file);
				if (linted.exists(path)) {
					collect([
						{
							span: diagnostic.span,
							message: 'discarded Result value: ${diagnostic.message}'
						}
					]);
					continue;
				}
			}
			var span = diagnostic.span,
				location = span.file.lineColumnAt(span.start),
				place = (session != null
					|| workspaceDirect) ? absolute(span.file.physicalPath) : workspace.diskPath(span.file.path),
				line = '$place:${location.line}:${location.column}: ${diagnostic.code}: ${diagnostic.message}';
			if (reportedErrors.exists(line))
				continue;
			reportedErrors.set(line, true);
			errorLines.push('haxeon lint: cannot type: $line');
			if (!quiet)
				Sys.stderr().writeString('haxeon lint: cannot type: $line\n');
		}

	static function isDroppedResultMessage(message:String):Bool
		return message.contains("of type Result<") || message.contains("of type Result ")
			|| message.contains("of type std.Result");

	function recordMissingImport(path:String, diagnostic:compiler.core.Diagnostic):Void {
		// Not even `--fix` adds an import to a file that turns the rule off.
		if (turnedOff(path, diagnostic.span.file))
			return;
		var list = missingImports.get(path);
		if (list == null)
			missingImports.set(path, list = []);
		for (known in list)
			if (known.span.start == diagnostic.span.start)
				return;
		list.push({span: diagnostic.span, candidates: diagnostic.importCandidates.copy()});
		// The dependency graph names an unresolved bare name with the module's package before it (`pack.Name`).
		var unresolved = diagnostic.unresolvedName,
			name = unresolved == null ? "the name" : compiler.core.QualifiedName.last(unresolved.name);
		collect([
			{
				span: diagnostic.span,
				message: '"$name" needs an import: '
					+ [for (candidate in diagnostic.importCandidates) 'import $candidate;'].join(" or ")
			}
		]);
	}
}
