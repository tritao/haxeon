package project;

import compiler.NullSafetyRule;
import compiler.NullSafetyRule.NullSafetyMode;
import compiler.core.Paths;
import compiler.core.UsageError;
import platform.HostFiles;
import project.ManifestSchema.ManifestObject;
import std.json.JsonObject;
import std.json.JsonValue;
import std.regex.Regex;

typedef NativeManifest = project.manifest.PackageManifestTypes.NativeManifest;
typedef NativeCargoManifest = project.manifest.PackageManifestTypes.NativeCargoManifest;
typedef NativeVariant = project.manifest.PackageManifestTypes.NativeVariant;
typedef NativeHxonManifest = project.manifest.PackageManifestTypes.NativeHxonManifest;
typedef NativeCMakeManifest = project.manifest.PackageManifestTypes.NativeCMakeManifest;
typedef FfiInterfaceEntry = project.manifest.PackageManifestTypes.FfiInterfaceEntry;
typedef FfiAuditManifest = project.manifest.PackageManifestTypes.FfiAuditManifest;
typedef FfiManifest = project.manifest.PackageManifestTypes.FfiManifest;
typedef PublishManifest = project.manifest.PackageManifestTypes.PublishManifest;
typedef AppManifest = project.manifest.PackageManifestTypes.AppManifest;
typedef InstrumentManifest = project.manifest.PackageManifestTypes.InstrumentManifest;
typedef WorkspaceDefaults = project.manifest.PackageManifestTypes.WorkspaceDefaults;
typedef WorkspaceContext = project.manifest.PackageManifestTypes.WorkspaceContext;
typedef LintManifest = project.manifest.PackageManifestTypes.LintManifest;
typedef GenerateManifest = project.manifest.PackageManifestTypes.GenerateManifest;
typedef ClosureParameters = project.manifest.PackageManifestTypes.ClosureParameters;

/**
 * Parsed package metadata, from a project's haxeon.toml (legacy haxeon.json files can be converted via `haxeon migrate`,
 * docs/reference/MANIFEST.md). Paths remain package-relative until acquisition.
 */
class PackageManifest {
	public final version:Int;
	public final packageName:String;
	public final packageId:PackageId;

	/**
	 * `package.friends`: the packages that may use this package's `internal` declarations as its own code does, such as its
	 * tests built as a project of their own. The package names them, so no other package can grant itself the access.
	 */
	public final friends:Array<String>;

	/**
	 * `package.documentation = "required"`: every public declaration of the package has a doc comment, which `haxeon check` and
	 * `haxeon doc` of the package enforce (`CompileOptions.requireDocumentation`). A package that depends on it is not checked
	 * for it.
	 */
	public final documentationRequired:Bool;

	public final entry:Null<String>;

	/** Explicit seed source files (`sources = [...]`); when non-empty, only these files and their imports are compiled. */
	public final sources:Array<String>;

	public final sourceRoots:Array<String>;

	/** Source roots intentionally outside this package's namespace, even when scoped roots are enabled. */
	public final unscopedSourceRoots:Array<String>;

	public final scopeSourceRoots:Bool;

	/** Optional dotted Haxe package prefix for this package's source roots (e.g. `"haxeon.ui"`). */
	public final rootPackage:Null<String>;

	public final workspace:Array<String>;
	public final target:String;
	public final defines:Array<String>;

	/** Explicit project choice; `false` builds with `--no-inline`, null keeps the default (inlining on). */
	public final inlineEnabled:Null<Bool>;

	/** The package's null-safety mode (`nullSafety`): Strict when a Haxeon manifest says nothing; Off for legacy Haxelib/program manifests. */
	public final nullSafety:NullSafetyMode;

	/**
	 * Rules stated beside the package's mode, as a Haxe command line's `--macro nullSafety(...)` states them; only a program's
	 * manifest made in memory (`program`) has any.
	 */
	public final nullSafetyRules:Array<NullSafetyRule>;

	/**
	 * Whether the package's function-typed parameters may be kept past the call unless marked (`closureParameters`, ADR 0015):
	 * `Escaping` when the manifest says nothing, so a program's code needs no `@:escaping`; `Borrowed` checks the rule, as the
	 * standard library always does, which lets callers rely on what a parameter's declaration says.
	 */
	public final closureParameters:ClosureParameters;

	/**
	 * The package's warning levels (`warnings`), as rules on every path: the build moves them onto the package's own paths
	 * (`CompilerInputs.warnings`). Empty when the manifest says nothing, so every warning is reported.
	 */
	public final warnings:Array<compiler.WarningRule>;

	/** Fail the compile/check when any non-suppressed warning is emitted (`warningsAsErrors = true`). */
	public final warningsAsErrors:Bool;

	public final outputDir:String;

	/** Shader module names mapped to named preprocessor define sets. */
	public final shaderVariants:Map<String, Map<String, Array<String>>>;

	public final dependencies:Map<String, PackageDependency>;
	public final native:Null<NativeManifest>;

	/**
	 * `nativeVariants`: for each package named, the variant of its native libraries this project is built with
	 * (`NativeManifest.variants`). Only the root project's choice applies.
	 */
	public final nativeVariants:Map<String, String>;

	/**
	 * `nativeFeatures`: for each package named, what this one uses of its native libraries (`NativeManifest.features`). A project
	 * is built with the smallest variant that has what all its packages use.
	 */
	public final nativeFeatures:Map<String, Array<String>>;

	public final ffi:Null<FfiManifest>;
	public final compatibility:PackageCompatibility;

	/** The instrumented build's scope; the defaults instrument everything. */
	public final instrument:InstrumentManifest;

	/** The `[app]` section, which makes the project an app; null for a program. */
	public final app:Null<AppManifest>;

	/** `package.version`, which publishing writes; null for a package that has not been published. */
	public final packageVersion:Null<String>;

	public final publish:PublishManifest;

	/**
	 * `[patch.REGISTRY]`: for each registry, the packages a project resolves from a local directory instead (`NAME = { path = ... }`,
	 * relative to the manifest), without changing the dependencies that name them. Only the root project's patches apply.
	 */
	public final patches:Map<String, Map<String, String>>;

	/** The `[lint]` section, or null when the manifest leaves lint configuration to defaults. */
	public final lint:Null<LintManifest>;

	/** Build-graph source generators declared via `[[generate]]`. */
	public final generators:Array<GenerateManifest>;

	public function new(version:Int, packageName:String, entry:Null<String>, sources:Array<String>,
			sourceRoots:Array<String>,
			unscopedSourceRoots:Array<String>, scopeSourceRoots:Bool, rootPackage:Null<String>, workspace:Array<String>,
			target:String,
			defines:Array<String>, outputDir:String,
			dependencies:Map<String, PackageDependency>, native:Null<NativeManifest>, ffi:Null<FfiManifest>,
			compatibility:PackageCompatibility, inlineEnabled:Null<Bool>,
			nullSafety:NullSafetyMode, nullSafetyRules:Array<NullSafetyRule>, ?instrument:InstrumentManifest,
			?app:AppManifest, ?packageVersion:String, ?publish:PublishManifest,
			?patches:Map<String, Map<String, String>>, ?shaderVariants:Map<String, Map<String, Array<String>>>,
			?friends:Array<String>, documentationRequired:Bool = false, ?warnings:Array<compiler.WarningRule>,
			?closureParameters:ClosureParameters, ?lint:LintManifest,
			?generators:Array<GenerateManifest>, warningsAsErrors:Bool = false,
			?nativeVariants:Map<String, String>, ?nativeFeatures:Map<String, Array<String>>) {
		this.version = version;
		this.closureParameters = closureParameters ?? ClosureParameters.Escaping;
		this.warnings = warnings == null ? [] : warnings.copy();
		this.warningsAsErrors = warningsAsErrors;
		this.packageName = packageName;
		this.friends = friends == null ? [] : friends.copy();
		this.documentationRequired = documentationRequired;
		this.packageId = new PackageId(packageName);
		this.entry = entry;
		this.sources = sources.copy();
		this.sourceRoots = sourceRoots.copy();
		this.unscopedSourceRoots = unscopedSourceRoots.copy();
		this.scopeSourceRoots = scopeSourceRoots;
		this.rootPackage = rootPackage;
		this.workspace = workspace.copy();
		this.target = target;
		this.defines = defines.copy();
		this.inlineEnabled = inlineEnabled;
		this.nullSafety = nullSafety;
		this.nullSafetyRules = nullSafetyRules.copy();
		this.outputDir = outputDir;
		this.shaderVariants = shaderVariants == null ? [] : shaderVariants;
		this.dependencies = dependencies;
		this.native = native;
		this.nativeVariants = nativeVariants == null ? [] : nativeVariants;
		this.nativeFeatures = nativeFeatures == null ? [] : nativeFeatures;
		this.ffi = ffi;
		this.compatibility = compatibility;
		this.instrument = instrument == null ? new InstrumentManifest() : instrument;
		this.app = app;
		this.packageVersion = packageVersion;
		this.publish = publish == null ? new PublishManifest(true) : publish;
		this.patches = patches == null ? [] : patches;
		this.lint = lint;
		this.generators = generators == null ? [] : generators.copy();
	}

	/**
	 * This manifest with `entry` as its entry and `root` (relative to the manifest's directory) as one more source root, which
	 * holds any package: the tests project `haxeon test` runs with the entry it writes (`cli.TestEntry`).
	 */
	public function withGeneratedEntry(entry:String, root:String):PackageManifest
		return new PackageManifest(version, packageName, entry, sources, sourceRoots.concat([root]),
			unscopedSourceRoots.concat([root]), scopeSourceRoots, rootPackage, workspace, target, defines, outputDir,
			dependencies,
			native, ffi,
			compatibility, inlineEnabled, nullSafety, nullSafetyRules, instrument, app, packageVersion, publish,
			patches,
			shaderVariants, friends, documentationRequired, warnings, closureParameters, lint, generators,
			warningsAsErrors, nativeVariants, nativeFeatures);

	/** This manifest with `native` as its native libraries: the variant of them the project is built with. */
	public function withNative(native:NativeManifest):PackageManifest
		return new PackageManifest(version, packageName, entry, sources, sourceRoots, unscopedSourceRoots,
			scopeSourceRoots, rootPackage, workspace, target, defines, outputDir, dependencies, native, ffi,
			compatibility, inlineEnabled, nullSafety, nullSafetyRules, instrument, app, packageVersion, publish,
			patches, shaderVariants, friends, documentationRequired, warnings, closureParameters, lint,
			generators, warningsAsErrors, nativeVariants, nativeFeatures);

	/** This manifest with inlining on or off, as `inline` sets it. */
	public function withInlining(enabled:Bool):PackageManifest
		return new PackageManifest(version, packageName, entry, sources, sourceRoots, unscopedSourceRoots,
			scopeSourceRoots, rootPackage, workspace, target, defines, outputDir, dependencies, native, ffi,
			compatibility, enabled,
			nullSafety, nullSafetyRules, instrument, app, packageVersion, publish, patches, shaderVariants, friends,
			documentationRequired, warnings, closureParameters, lint, generators, warningsAsErrors,
			nativeVariants, nativeFeatures);

	/** The manifest `haxeon create` writes and every lookup prefers. */
	public static inline final TOML_NAME = "haxeon.toml";

	/** Legacy manifest format, kept only for `haxeon migrate`. */
	public static inline final JSON_NAME = "haxeon.json";

	/** The modes a manifest's `nullSafety` names. */
	public static final NULL_SAFETY_VALUES = ["strict", "strict-threaded", "off"];

	/** Where a project's builds go when its manifest names no `outputDir`. */
	static inline final DEFAULT_OUTPUT_DIR = "build";

	/**
	 * The variant an alternate manifest's file name gives: `checks` for `haxeon.checks.toml` and `haxeon-checks.toml` (or their
	 * legacy `.json`). Null for haxeon.toml, haxeon.json, an SDK's description (`Sdk.MANIFEST`) and any other name.
	 */
	public static function variantOf(path:String):Null<String> {
		var name = Paths.withoutDirectory(path),
			pattern = Regex.compile("^haxeon[.-]([A-Za-z0-9_][A-Za-z0-9_.-]*)\\.(toml|json)$").unwrap();
		var found = name == Sdk.MANIFEST ? null : pattern.find(name);
		return found == null ? null : found.group(1);
	}

	/**
	 * The `outputDir` of the manifest at `path` when it names none: `build`, or `build/VARIANT` for an alternate manifest
	 * (`variantOf`), so projects that share a directory can build side by side.
	 */
	public static function defaultOutputDir(path:String):String {
		var variant = variantOf(path);
		return variant == null ? DEFAULT_OUTPUT_DIR : DEFAULT_OUTPUT_DIR + "/" + variant;
	}

	/** Whether a file named `name` is a project manifest. */
	public static function isManifestName(name:String):Bool
		return name == TOML_NAME;

	/**
	 * The manifest in `directory`: its haxeon.toml, or null when it has none. A directory with both haxeon.toml and haxeon.json
	 * is a usage error, and a directory with only the legacy haxeon.json is a usage error pointing to `haxeon migrate`.
	 */
	public static function find(directory:String):Null<String> {
		var toml = Paths.join([directory, TOML_NAME]),
			json = Paths.join([directory, JSON_NAME]),
			hasToml = HostFiles.exists(toml),
			hasJson = HostFiles.exists(json);
		if (hasToml && hasJson)
			throw new UsageError('$directory has both $TOML_NAME and $JSON_NAME; remove $JSON_NAME');
		if (hasJson)
			throw new UsageError('$json: $JSON_NAME is no longer supported directly; run "haxeon migrate" to convert it to $TOML_NAME');
		return hasToml ? toml : null;
	}

	/**
	 * The manifest in `directory` for `haxeon migrate`: its haxeon.toml or its legacy haxeon.json, or null when it has neither.
	 * A directory with both is a usage error.
	 */
	public static function findForMigration(directory:String):Null<String> {
		var toml = Paths.join([directory, TOML_NAME]),
			json = Paths.join([directory, JSON_NAME]),
			hasToml = HostFiles.exists(toml),
			hasJson = HostFiles.exists(json);
		if (hasToml && hasJson)
			throw new UsageError('$directory has both $TOML_NAME and $JSON_NAME; remove $JSON_NAME');
		return hasToml ? toml : hasJson ? json : null;
	}

	/** `find`, else where a new project's manifest goes (its haxeon.toml), the path a missing project is reported at. */
	public static function pathIn(directory:String):String {
		var found = find(directory);
		return found != null ? found : Paths.join([directory, TOML_NAME]);
	}

	/** The table a manifest holds: TOML for a `.toml` file, else JSON. Syntax errors say where. */
	public static function decode(path:String, content:String):JsonObject
		return PackageManifestParser.decode(path, content);

	public static function isToml(path:String):Bool
		return PackageManifestParser.isToml(path);

	/** A manifest's table (`decode`, or made by `haxeon create`) as a haxeon.toml's text. */
	public static function toToml(raw:JsonObject):String
		return PackageManifestParser.toToml(raw);

	/**
	 * The haxeon.toml that says what the haxeon.json at `path` says. The result is checked: it must read back to the same values
	 * (a JSON null, which TOML cannot write, means what a missing key means) and to a manifest the loader accepts.
	 */
	public static function migrateToToml(path:String, content:String):String
		return PackageManifestParser.migrateToToml(path, content);

	public static function parse(path:String, content:String):PackageManifest
		return PackageManifestParser.parse(path, content);

	/**
	 * Parses and validates only the lint configuration of a manifest file: its `[lint]` section with the enclosing workspace's
	 * `[defaults.lint]`, or null when neither exists.
	 */
	public static function parseLint(path:String, content:String):Null<LintManifest>
		return PackageManifestParser.parseLint(path, content);

	/** Parses and validates only the module boundaries of a manifest file: its `[[boundaries]]`. */
	public static function parseBoundaries(path:String, content:String):Array<ModuleBoundary>
		return PackageManifestParser.parseBoundaries(path, content);

	/**
	 * The manifest of a program the CLI builds with no manifest file of its own (a script, a Haxe command line's compilation,
	 * the standard library's description): a host project with these sources, source roots (absolute) and defines, built into
	 * `build` beside where it is resolved. `scopeSourceRoots: false` lets its roots hold any package, as Haxe's class paths do.
	 * `documentationRequired` is what `package.documentation = "required"` states for a package.
	 */
	public static function program(name:String, entry:Null<String>, sources:Array<String>, sourceRoots:Array<String>,
			scopeSourceRoots:Bool, defines:Array<String>, inlineEnabled:Null<Bool>,
			dependencies:Map<String, project.sources.PackageSource>, ?nullSafetyRules:Array<NullSafetyRule>,
			documentationRequired:Bool = false,
			?nullSafety:NullSafetyMode):PackageManifest {
		var declared:Map<String, PackageDependency> = [];
		for (dependency => source in dependencies)
			declared.set(dependency, new PackageDependency(new PackageId(dependency), source));
		return new PackageManifest(1, name, entry, sources, sourceRoots, [], scopeSourceRoots, null, [], "host",
			defines,
			"build",
			declared, null, null, new PackageCompatibility(), inlineEnabled,
			nullSafety == null ? NullSafetyMode.Off : nullSafety,
			nullSafetyRules == null ? [] : nullSafetyRules, null, null, null, null, null, null, null,
			documentationRequired);
	}

	/** Parses and validates an optional `[defaults]` table from a workspace manifest document. */
	public static function parseWorkspaceDefaults(document:ManifestObject, path:String):Null<WorkspaceDefaults>
		return PackageManifestWorkspace.parseWorkspaceDefaults(document, path);

	/** The `[defaults]` the manifest at `path` inherits, from the nearest enclosing workspace file, or null without any. */
	public static function inheritedDefaults(path:String):Null<WorkspaceDefaults>
		return PackageManifestWorkspace.inheritedDefaults(path);

	/** Where the builds of the workspace file `document`, in the directory `root`, go: its `buildDir`, or the default. */
	public static function workspaceBuildRoot(document:ManifestObject, root:String):String
		return PackageManifestWorkspace.workspaceBuildRoot(document, root);

	/** The build root of the nearest workspace file enclosing the manifest at `path`, or null without a readable one. */
	public static function enclosingBuildRoot(path:String):Null<String>
		return PackageManifestWorkspace.enclosingBuildRoot(path);

	/** Parses and validates an optional `[dependencies]` table from a workspace manifest document. */
	public static function parseWorkspaceDependencies(document:ManifestObject,
			path:String):Map<String, project.sources.PackageSource>
		return PackageManifestWorkspace.parseWorkspaceDependencies(document, path);

	/**
	 * Parses a manifest `[dependencies]` entry, resolving `{ workspace = true }` against the nearest enclosing
	 * `*.workspace.toml` `[dependencies]` table. Path sources from the workspace are rewritten to relative
	 * `PackageSource.Workspace(...)` paths from `manifestPath`'s directory so all downstream tools resolve them uniformly.
	 */
	public static function resolveDependencySource(rawDependency:Null<JsonValue>, name:String, manifestPath:String,
			?wsContext:WorkspaceContext):project.sources.PackageSource
		return PackageManifestWorkspace.resolveDependencySource(rawDependency, name, manifestPath, wsContext);

	/**
	 * `decode`, with the manifest's `${workspace}/` paths made relative to its directory, for tools that read a manifest's
	 * fields instead of a `PackageManifest`.
	 */
	public static function decodeResolvedTable(path:String, content:String):JsonObject
		return PackageManifestParser.decodeResolvedTable(path, content);

	/**
	 * The manifest table `raw` with its short forms written out: a top-level `name` as `package.name`, and an array of
	 * `dependencies` as a table that takes each from the workspace.
	 */
	public static function expandShorthand(raw:JsonObject, path:String):JsonObject
		return PackageManifestWorkspace.expandShorthand(raw, path);

	/** Whether the manifest table `raw` (`decode`) describes a package: it has a `[package]` section, or its short form `name`. */
	public static function declaresPackage(raw:JsonObject):Bool
		return PackageManifestParser.declaresPackage(raw);

	/**
	 * The directory the entry `raw` of a manifest's dependencies names, relative to the manifest's, or null when it comes from
	 * elsewhere or does not resolve: for tools that read a manifest which may have errors.
	 */
	public static function dependencyDirectoryOf(raw:Null<JsonValue>, name:String, manifestPath:String):Null<String>
		return PackageManifestWorkspace.dependencyDirectoryOf(raw, name, manifestPath);

	/**
	 * The manifest table `raw` of the file at `path` with the settings it inherits from its workspace's `[defaults]`, for a
	 * copy that is read outside the workspace. The lint configuration, which only the package's own development uses, stays out.
	 */
	public static function withInheritedDefaults(raw:JsonObject, path:String):JsonObject
		return PackageManifestWorkspace.withInheritedDefaults(raw, path);

	/** The workspace file (`*.workspace.toml`) whose `[defaults]` the manifest at `manifestPath` inherits; null for a package in no workspace. */
	public static function workspaceFileOf(manifestPath:String):Null<String>
		return PackageManifestWorkspace.workspaceFileOf(manifestPath);

	/** `[test] inputs` as paths relative to the manifest at `path`, with `${workspace}` replaced. */
	public static function resolveTestInputs(inputs:Array<String>, path:String):Array<String>
		return PackageManifestWorkspace.resolveTestInputs(inputs, path);

	/** Relative path from normalized absolute directory `fromDir` to normalized absolute path `toPath`. */
	public static function relativePath(fromDir:String, toPath:String):String
		return PackageManifestWorkspace.relativePath(fromDir, toPath);
}
