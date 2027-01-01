package project;

import compiler.NullSafetyRule;
import compiler.NullSafetyRule.NullSafetyMode;
import compiler.core.DynamicJson;
import compiler.core.InternalError;
import compiler.core.JsonValues;
import compiler.core.Paths;
import compiler.core.TomlDocument;
import compiler.core.UsageError;
import platform.FileStatus;
import platform.HostFiles;
import platform.Target;
import project.ManifestSchema.ManifestObject;
import project.WorkspaceMembers.WorkspaceMember;
import project.sources.PackageSourceCodec;
import std.fs.Files;
import std.fs.Path;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.regex.Regex;
import std.time.Clock;

class NativeManifest {
	public final sources:Array<String>;
	public final includeDirs:Array<String>;

	/** Optional language standard for native C and C++ source compilation. */
	public final standard:Null<String>;

	public final cmake:Null<NativeCMakeManifest>;
	public final cargo:Null<NativeCargoManifest>;
	public final hxon:Null<NativeHxonManifest>;
	public final supportedTargets:Array<String>;

	/**
	 * Other builds of the package's libraries by name (`[native.variants.NAME]`), each with the same functions under the same
	 * library names, or with part of them. A root project picks one with `nativeVariants`.
	 */
	public final variants:Map<String, NativeVariant>;

	/** The names of what these libraries have that a dependent package can ask for (`nativeFeatures`). */
	public final features:Array<String>;

	public function new(sources:Array<String>, includeDirs:Array<String>, ?standard:String, ?cmake:NativeCMakeManifest,
			?supportedTargets:Array<String>, ?cargo:NativeCargoManifest,
			?variants:Map<String, NativeVariant>, ?features:Array<String>, ?hxon:NativeHxonManifest) {
		this.sources = sources.copy();
		this.includeDirs = includeDirs.copy();
		this.standard = standard;
		this.cmake = cmake;
		this.cargo = cargo;
		this.hxon = hxon;
		this.supportedTargets = supportedTargets == null ? ["host", "android"] : supportedTargets.copy();
		this.variants = variants == null ? [] : variants;
		this.features = features == null ? [] : features.copy();
	}

	/** These libraries as `variant` builds them. */
	public function withVariant(variant:NativeVariant):NativeManifest
		return new NativeManifest([], [], null, variant.cmake, supportedTargets, null, variants, features,
			variant.hxon);

	/**
	 * The name of the smallest variant built for `platform` that has every one of `needed`, or null when only the package's own
	 * build does. A variant that lists no features is only ever picked by name (`nativeVariants`).
	 */
	public function variantFor(needed:Array<String>, platform:String):Null<String> {
		var names = [for (name in variants.keys()) name],
			chosen:Null<String> = null,
			size = 0;
		std.Comparison.sort(names);
		for (name in names) {
			var variant = variants.get(name);
			if (variant == null || variant.features.length == 0
				|| (variant.platforms.length > 0 && variant.platforms.indexOf(platform) < 0)
				|| needed.any(feature -> variant.features.indexOf(feature) < 0))
				continue;
			if (chosen == null || variant.features.length < size) {
				chosen = name;
				size = variant.features.length;
			}
		}
		return chosen;
	}

	/** Whether this native provider declares support for `target` in `native.targets`. */
	public function supportsTarget(target:Target):Bool {
		for (supportedTarget in supportedTargets)
			try {
				if (Target.parse(supportedTarget).equals(target))
					return true;
			} catch (_:Exception) {
				// PackageManifest validates these values; keep this check defensive.
			}
		return false;
	}
}

class NativeCargoManifest {
	public final manifest:String;
	public final library:String;
	public final cratePackage:Null<String>;
	public final features:Array<String>;
	public final inputs:Array<String>;

	public function new(manifest:String, library:String, ?cratePackage:String, ?features:Array<String>,
			?inputs:Array<String>) {
		this.manifest = manifest;
		this.library = library;
		this.cratePackage = cratePackage;
		this.features = features == null ? [] : features.copy();
		this.inputs = inputs == null ? [] : inputs.copy();
	}
}

/** Another build of a package's native libraries (`[native.variants.NAME]`). */
class NativeVariant {
	public final cmake:Null<NativeCMakeManifest>;
	public final hxon:Null<NativeHxonManifest>;

	/** What it has of the package's `native.features`. */
	public final features:Array<String>;

	/** The platforms it builds for; every one when empty. */
	public final platforms:Array<String>;

	public function new(?cmake:NativeCMakeManifest, features:Array<String>, platforms:Array<String>,
			?hxon:NativeHxonManifest) {
		this.cmake = cmake;
		this.hxon = hxon;
		this.features = features.copy();
		this.platforms = platforms.copy();
	}
}

class NativeHxonManifest {
	public final file:String;
	public final target:String;
	public final inputs:Array<String>;
	public final library:Null<String>;
	public final libraries:Array<String>;
	public final staticTargets:Map<String, String>;

	public function new(file:String, target:String, ?inputs:Array<String>, ?library:String,
			?libraries:Array<String>, ?staticTargets:Map<String, String>) {
		this.file = file;
		this.target = target;
		this.inputs = inputs == null ? [] : inputs.copy();
		this.library = library;
		this.libraries = library != null ? [library] : libraries == null ? [] : libraries.copy();
		this.staticTargets = staticTargets == null ? [] : staticTargets;
	}
}

class NativeCMakeManifest {
	public final source:String;
	public final target:String;
	public final inputs:Array<String>;

	/** Name of a CMake shared-library target whose runtime file Haxeon exposes. */
	public final library:Null<String>;

	/** Required runtime library names produced by an aggregate CMake target. */
	public final libraries:Array<String>;

	/**
	 * For each of `libraries`, the CMake target a program compiled ahead of time links into its executable in its place, when the
	 * project is configured with `HAXEON_STATIC_LIBRARIES` on. Empty when the libraries can only be loaded.
	 */
	public final staticTargets:Map<String, String>;

	public function new(source:String, target:String, ?inputs:Array<String>, ?library:String,
			?libraries:Array<String>, ?staticTargets:Map<String, String>) {
		this.source = source;
		this.target = target;
		this.inputs = inputs == null ? [] : inputs.copy();
		this.library = library;
		this.libraries = library != null ? [library] : libraries == null ? [] : libraries.copy();
		this.staticTargets = staticTargets == null ? [] : staticTargets;
	}
}

/** One FFI interface file of a package, loaded on the `platforms` it names, or on all when it names none. */
typedef FfiInterfaceEntry = {
	final path:String;
	final platforms:Array<String>;
}

/**
 * One declarative cross-target C ABI audit recipe (`[[ffi.audit]]` in `haxeon.toml`), synced by `haxeon ffi sync`
 * and fast-checked during builds via its embedded `// @hxi-inputs-sha256:` stamp.
 */
class FfiAuditManifest {
	public static final PROFILES = ["portable", "portable-abi64", "portable-abi32"];

	public static final DEFAULT_TARGETS_PORTABLE = [
		"x86_64-linux-gnu",
		"x86_64-w64-windows-gnu",
		"x86_64-apple-darwin",
		"arm64-apple-darwin",
		"wasm32-unknown-wasi",
		"wasm32-unknown-emscripten"
	];

	public static final DEFAULT_TARGETS_ABI64 = [
		"x86_64-linux-gnu",
		"x86_64-w64-windows-gnu",
		"x86_64-apple-darwin",
		"arm64-apple-darwin"
	];

	public static final DEFAULT_TARGETS_ABI32 = ["wasm32-unknown-wasi", "wasm32-unknown-emscripten"];

	public final header:String;
	public final output:String;
	public final library:Null<String>;
	public final interfaceName:Null<String>;
	public final profile:String;
	public final targets:Array<String>;
	public final includes:Array<String>;
	public final excludeHeaders:Array<String>;
	public final depends:Array<String>;
	public final dependencyHxi:Array<String>;

	/** What the generated file says it was made from; `header` when the manifest does not say. */
	public final sourceLabel:String;

	public final defines:Array<String>;

	public function new(header:String, output:String, ?library:String, ?interfaceName:String,
			profile:String = "portable", ?targets:Array<String>, ?includes:Array<String>,
			?excludeHeaders:Array<String>, ?depends:Array<String>, ?dependencyHxi:Array<String>, ?sourceLabel:String,
			?defines:Array<String>) {
		this.header = header;
		this.output = output;
		this.library = library;
		this.interfaceName = interfaceName;
		this.profile = profile;
		this.targets = targets != null ? targets.copy() : defaultTargetsFor(profile);
		this.includes = includes == null ? [] : includes.copy();
		this.excludeHeaders = excludeHeaders == null ? [] : excludeHeaders.copy();
		this.depends = depends == null ? [] : depends.copy();
		this.dependencyHxi = dependencyHxi == null ? [] : dependencyHxi.copy();
		this.sourceLabel = sourceLabel ?? header;
		this.defines = defines == null ? [] : defines.copy();
	}

	public static function defaultTargetsFor(profile:String):Array<String>
		return switch profile {
			case "portable-abi64": DEFAULT_TARGETS_ABI64.copy();
			case "portable-abi32": DEFAULT_TARGETS_ABI32.copy();
			default: DEFAULT_TARGETS_PORTABLE.copy();
		};
}

class FfiManifest {
	public final imports:Array<String>;
	public final interfaces:Array<FfiInterfaceEntry>;
	public final projections:Array<String>;
	public final audits:Array<FfiAuditManifest>;

	public function new(imports:Array<String>, interfaces:Array<FfiInterfaceEntry>, projections:Array<String>,
			?audits:Array<FfiAuditManifest>) {
		this.imports = imports.copy();
		this.interfaces = interfaces.copy();
		this.projections = projections.copy();
		this.audits = audits == null ? [] : audits.copy();
	}

	/** The interface files a build for `platform` loads. */
	public function interfacesFor(platform:String):Array<String>
		return [
			for (entry in interfaces)
				if (entry.platforms.length == 0 || entry.platforms.contains(platform)) entry.path
		];
}

/**
 * How a package is published into a registry (`publish` in the manifest; RegistryPublisher): `publish = false` keeps it out of
 * registries, the haxeon registry of a checkout included. `exclude` names files and directories, relative to the published
 * package, that are left out, such as tests and the parts of vendored code that do not build; `vendor` names directories
 * outside the package, relative to it, that are copied into it under the given path, as `{ nativekit = "../../vendor/nativekit" }`.
 */
class PublishManifest {
	public final enabled:Bool;
	public final exclude:Array<String>;
	public final vendor:Map<String, String>;

	public function new(enabled:Bool, ?exclude:Array<String>, ?vendor:Map<String, String>) {
		this.enabled = enabled;
		this.exclude = exclude == null ? [] : exclude.copy();
		this.vendor = vendor == null ? [] : vendor.copy();
	}
}

/**
 * What makes a project an app: its `[app]` section. An app builds through its runner projects, one per platform it names;
 * a project without the section is a program (docs/design/PROJECT_BUILDS.md).
 */
class AppManifest {
	/** The platforms an app can name, each with a runner project of its own (docs/design/PROJECT_BUILDS.md). */
	public static final PLATFORMS = ["linux", "windows", "macos", "android", "web", "ios"];

	/** The web text backends an app can pick under `[app.web] text`: browser Canvas 2D (default) or full Skribidi. */
	public static final WEB_TEXT_BACKENDS = ["canvas", "skribidi"];

	/** The name people see: the window title, the launcher label, the page title. */
	public final name:String;

	/** The reverse-domain identifier: Android's applicationId, the macOS bundle identifier. */
	public final id:String;

	public final version:String;

	/** The icon's image, relative to the manifest, or null for the template's. */
	public final icon:Null<String>;

	/** The platforms the app builds for, each with its runner directory beside the manifest. */
	public final platforms:Array<String>;

	/** Web text backend ("canvas" or "skribidi"), used to pick the prebuilt web host profile. */
	public final webText:String;

	/** When true (and Emscripten is available), link an app-specific host.wasm exporting only main.wasm's imports. */
	public final webTrimHost:Bool;

	public function new(name:String, id:String, version:String, icon:Null<String>, platforms:Array<String>,
			webText:String = "canvas", webTrimHost:Bool = false) {
		this.name = name;
		this.id = id;
		this.version = version;
		this.icon = icon;
		this.platforms = platforms.copy();
		this.webText = webText;
		this.webTrimHost = webTrimHost;
	}
}

/**
 * What an instrumented build (`haxeon run --profile=instrument`) probes, from the project's `"instrument"` object.
 * Haxe patterns name functions (`Math`, `haxe.ds.*`); native patterns are globs over source paths relative to the
 * project (`**` crosses directories). Boundary hooks time calls into code the build does not compile.
 */
class InstrumentManifest {
	public final haxeInclude:Array<String>;
	public final haxeExclude:Array<String>;
	public final nativeInclude:Array<String>;
	public final nativeExclude:Array<String>;

	/** Which imported system calls are hooked: "blocking" (the curated set), "none", or that set plus `boundaryExtra`. */
	public final boundaryImports:String;

	/** Further imports to hook, as `module!function` (`kernel32.dll!Sleep`). */
	public final boundaryExtra:Array<String>;

	public final dxgi:Bool;
	public final d3d11:Bool;
	public final vulkan:Bool;

	/** Calls shorter than this many microseconds are dropped as they exit unless a call inside them is kept; 0 keeps every call. */
	public final minCallMicros:Float;

	public static inline final DEFAULT_MIN_CALL_MICROS = 1.0;

	public function new(?haxeInclude:Array<String>, ?haxeExclude:Array<String>, ?nativeInclude:Array<String>,
			?nativeExclude:Array<String>,
			boundaryImports:String = "blocking", ?boundaryExtra:Array<String>, dxgi:Bool = true, d3d11:Bool = true,
			vulkan:Bool = true,
			minCallMicros:Float = DEFAULT_MIN_CALL_MICROS) {
		this.haxeInclude = haxeInclude == null ? ["*"] : haxeInclude.copy();
		this.haxeExclude = haxeExclude == null ? [] : haxeExclude.copy();
		this.nativeInclude = nativeInclude == null ? ["**"] : nativeInclude.copy();
		this.nativeExclude = nativeExclude == null ? [] : nativeExclude.copy();
		this.boundaryImports = boundaryImports;
		this.boundaryExtra = boundaryExtra == null ? [] : boundaryExtra.copy();
		this.dxgi = dxgi;
		this.d3d11 = d3d11;
		this.vulkan = vulkan;
		this.minCallMicros = minCallMicros;
	}
}

/** Inheritable package defaults from a workspace manifest's `[defaults]` table. */
typedef WorkspaceDefaults = {
	final nullSafety:Null<NullSafetyMode>;
	final warningsAsErrors:Null<Bool>;
	final scopeSourceRoots:Null<Bool>;
	final target:Null<String>;
	final closureParameters:Null<ClosureParameters>;

	/** `[defaults.lint] preset`, which a package's own `[lint] preset` replaces. */
	final lintPreset:Null<String>;

	/** Rules and groups of `[defaults.lint] enable`, which every package's lint configuration adds to its own; null without the table. */
	final lintEnable:Null<Array<String>>;

	/** Rules and groups of `[defaults.lint] disable`, which are off in every package that does not enable them itself. */
	final lintDisable:Null<Array<String>>;
}

/**
 * Cached `buildDir`, `[defaults]`, `[dependencies]`, `members` and `exclude` from an enclosing `*.workspace.toml` / `*.workspace.json`.
 * `dependencies` holds those the file declares; the libraries its `members` match are looked for when a package names one.
 */
typedef WorkspaceContext = {
	final path:String;
	final root:String;

	/** Where the workspace's builds go (`workspaceBuildRoot`); null for a file that cannot be read. */
	final buildRoot:Null<String>;

	final defaults:Null<WorkspaceDefaults>;
	final dependencies:Map<String, project.sources.PackageSource>;
	final members:Array<String>;
	final exclude:Array<String>;
	final error:Null<String>;
}

/**
 * Project lint configuration from the `[lint]` section of `haxeon.toml`:
 *
 *   [lint]
 *   preset = "all" # "default" | "style" | "correctness" | "all" | "strict"
 *   enable = ["prefer-final"]
 *   disable = ["throw-non-exception"]
 */
class LintManifest {
	/** The 5 fast stock-Haxe-safe default syntax rules (projects opt into `style`/`all` via `[lint]` in `haxeon.toml`). */
	public static final DEFAULT_RULES = [
		"unused-imports",
		"import-order",
		"redundant-argument-name",
		"function-lambda",
		"resize-to-empty"
	];

	/** Idiomatic syntax and cleanup rules (`style` group; includes opt-in `prefer-final`). */
	public static final STYLE_RULES = [
		"legacy-property",
		"redundant-new",
		"constructor-params",
		"escaping-metadata",
		"object-init-shorthand",
		"single-arm-switch",
		"result-try",
		"prefer-final",
		"redundant-boolean"
	];

	/** Semantic / compiler-analyzed and binding correctness rules (`correctness` group). */
	public static final CORRECTNESS_RULES = [
		"unbound-local",
		"unreachable",
		"throw-non-exception",
		"missing-import",
		"shadowed-local"
	];

	/**
	 * What the `strict` group adds to `all`: the safety and idiom rules that need no choice from a project. Limits of size, and rules
	 * that follow from a project's own conventions, stay opt-in.
	 */
	public static final STRICT_RULES = [
		"no-unsafe-cast",
		"no-dynamic",
		"no-untyped",
		"no-null-safety-off",
		"disposable-interface",
		"catch-exception",
		"catch-string",
		"unwrap-in-try",
		"silent-catch",
		"catch-cleanup-defer",
		"duplicate-branch",
		"math-round-overflow",
		"nan-comparison",
		"mutate-collection-during-iteration",
		"identity-ternary",
		"redundant-else-after-jump",
		"prefer-math-sqrt",
		"no-wildcard-import",
		"no-private-access",
		"no-access-escape",
		"no-checked-cast",
		"orphaned-doc-comment",
		"prefer-std-comparison",
		"redundant-same-package-import",
		"redundant-optional-param",
		"modern-function-type",
		"prefer-inline-final",
		"prefer-array-predicate-helpers",
		"prefer-stdlib-methods",
		"prefer-null-coalesce",
		"prefer-safe-navigation",
		"redundant-qualified-name",
		"inline-array-contains",
		"mixed-logical-operators",
		"prefer-map-key-value-iter",
		"consistent-control-braces",
		"sentinel-extrema-literal",
		"object-initializer"
	];

	/** Opt-in rules not included in `all` (enabled by name, or by `strict` for those of `STRICT_RULES`). */
	public static final OPT_IN_RULES = [
		"module-namespace",
		"object-initializer",
		"shared-mutable-static",
		"class-view",
		"catch-exception",
		"catch-string",
		"unwrap-in-try",
		"silent-catch",
		"catch-cleanup-defer",
		"no-unsafe-cast",
		"no-dynamic",
		"no-untyped",
		"no-null-safety-off",
		"disposable-interface",
		"nan-comparison",
		"duplicate-branch",
		"math-round-overflow",
		"mutex-defer-release",
		"no-typedef-mutation",
		"discarded-result",
		"unclosed-disposable",
		"undisposed-field",
		"prefer-null-coalesce",
		"prefer-safe-navigation",
		"single-declarator-per-var",
		"modern-function-type",
		"prefer-stdlib-methods",
		"prefer-inline-final",
		"redundant-optional-param",
		"redundant-same-package-import",
		"redundant-qualified-name",
		"prefer-array-predicate-helpers",
		"prefer-std-comparison",
		"prefer-map-key-value-iter",
		"map-double-lookup",
		"redundant-else-after-jump",
		"prefer-math-sqrt",
		"inline-array-contains",
		"orphaned-doc-comment",
		"unused-parameter",
		"mutate-collection-during-iteration",
		"identity-ternary",
		"consistent-control-braces",
		"mixed-logical-operators",
		"no-private-access",
		"no-access-escape",
		"no-allow-escape",
		"no-unwrap",
		"no-checked-cast",
		"no-nested-ternary",
		"no-wildcard-import",
		"no-chained-assignment",
		"max-parameters",
		"max-function-lines",
		"max-nesting-depth",
		"sentinel-extrema-literal"
	];

	/** Workspace-only structural lint rules (require `--workspace FILE`, never enabled per-file). */
	public static final WORKSPACE_RULES = [
		"layering",
		"split-packages",
		"manifest-policy",
		"unused-dependencies",
		"undeclared-dependencies"
	];

	/** Rules that support `--fix` (every other file rule and all workspace rules are report-only). */
	public static final FIXABLE_RULES = [
		"unused-imports",
		"import-order",
		"redundant-argument-name",
		"function-lambda",
		"resize-to-empty",
		"legacy-property",
		"redundant-new",
		"constructor-params",
		"escaping-metadata",
		"object-init-shorthand",
		"single-arm-switch",
		"result-try",
		"prefer-final",
		"redundant-boolean",
		"missing-import",
		"shadowed-local",
		"object-initializer",
		"catch-exception",
		"catch-string",
		"disposable-interface",
		"prefer-null-coalesce",
		"prefer-safe-navigation",
		"single-declarator-per-var",
		"modern-function-type",
		"prefer-stdlib-methods",
		"prefer-inline-final",
		"redundant-optional-param",
		"redundant-same-package-import",
		"redundant-qualified-name",
		"prefer-array-predicate-helpers",
		"prefer-std-comparison",
		"prefer-map-key-value-iter",
		"redundant-else-after-jump",
		"prefer-math-sqrt",
		"inline-array-contains",
		"consistent-control-braces",
		"mixed-logical-operators",
		"no-wildcard-import",
		"no-chained-assignment"
	];

	/** Valid preset / group names. */
	public static final PRESETS = ["default", "style", "correctness", "all", "strict"];

	/** All file-level lint rules (excluding workspace-only `layering`). */
	public static final FILE_RULES = [
		"unused-imports",
		"import-order",
		"redundant-argument-name",
		"function-lambda",
		"resize-to-empty",
		"legacy-property",
		"redundant-new",
		"constructor-params",
		"escaping-metadata",
		"object-init-shorthand",
		"single-arm-switch",
		"result-try",
		"prefer-final",
		"redundant-boolean",
		"unbound-local",
		"unreachable",
		"throw-non-exception",
		"module-namespace",
		"missing-import",
		"shadowed-local",
		"object-initializer",
		"shared-mutable-static",
		"class-view",
		"catch-exception",
		"catch-string",
		"unwrap-in-try",
		"silent-catch",
		"catch-cleanup-defer",
		"no-unsafe-cast",
		"no-dynamic",
		"no-untyped",
		"no-null-safety-off",
		"disposable-interface",
		"nan-comparison",
		"duplicate-branch",
		"math-round-overflow",
		"mutex-defer-release",
		"no-typedef-mutation",
		"discarded-result",
		"unclosed-disposable",
		"undisposed-field",
		"prefer-null-coalesce",
		"prefer-safe-navigation",
		"single-declarator-per-var",
		"modern-function-type",
		"prefer-stdlib-methods",
		"prefer-inline-final",
		"redundant-optional-param",
		"redundant-same-package-import",
		"redundant-qualified-name",
		"prefer-array-predicate-helpers",
		"prefer-std-comparison",
		"prefer-map-key-value-iter",
		"map-double-lookup",
		"redundant-else-after-jump",
		"prefer-math-sqrt",
		"inline-array-contains",
		"orphaned-doc-comment",
		"unused-parameter",
		"mutate-collection-during-iteration",
		"identity-ternary",
		"consistent-control-braces",
		"mixed-logical-operators",
		"no-private-access",
		"no-access-escape",
		"no-allow-escape",
		"no-unwrap",
		"no-checked-cast",
		"no-nested-ternary",
		"no-wildcard-import",
		"no-chained-assignment",
		"max-parameters",
		"max-function-lines",
		"max-nesting-depth",
		"sentinel-extrema-literal"
	];

	public final preset:String;
	public final enable:Array<String>;
	public final disable:Array<String>;
	public final allowUnusedDependencies:Array<String>;
	public final allowUndeclaredDependencies:Array<String>;

	public function new(preset:String = "default", ?enable:Array<String>, ?disable:Array<String>,
			?allowUnusedDependencies:Array<String>, ?allowUndeclaredDependencies:Array<String>) {
		this.preset = preset;
		this.enable = enable == null ? [] : enable.copy();
		this.disable = disable == null ? [] : disable.copy();
		this.allowUnusedDependencies = allowUnusedDependencies == null ? [] : allowUnusedDependencies.copy();
		this.allowUndeclaredDependencies = allowUndeclaredDependencies == null
			? [] : allowUndeclaredDependencies.copy();
	}

	/** Expands a group name or single file rule name to its concrete rules, or returns null if unknown. */
	public static function expandRuleOrGroup(name:String):Null<Array<String>>
		return switch name {
			case "default": DEFAULT_RULES.copy();
			case "style": STYLE_RULES.copy();
			case "correctness": CORRECTNESS_RULES.copy();
			case "all":
				var all = DEFAULT_RULES.copy();
				for (rule in STYLE_RULES)
					if (all.indexOf(rule) < 0)
						all.push(rule);
				for (rule in CORRECTNESS_RULES)
					if (all.indexOf(rule) < 0)
						all.push(rule);
				all;
			case "strict": (expandRuleOrGroup("all") ?? []).concat(STRICT_RULES);
			default: FILE_RULES.indexOf(name) >= 0 ? [name] : null;
		};

	/** Resolves this manifest's effective set of enabled rules. */
	public function resolveRules():Map<String, Bool> {
		var selected:Map<String, Bool> = [];
		var presetRules = expandRuleOrGroup(preset);
		if (presetRules != null)
			for (rule in presetRules)
				selected.set(rule, true);
		for (name in enable) {
			var expanded = expandRuleOrGroup(name);
			if (expanded != null)
				for (rule in expanded)
					selected.set(rule, true);
		}
		for (name in disable) {
			var expanded = expandRuleOrGroup(name);
			if (expanded != null)
				for (rule in expanded)
					selected.remove(rule);
		}
		return selected;
	}
}

/**
 * A Tier-1 build-graph source generator entry declared as `[[generate]]` in `haxeon.toml`:
 *
 *   [[generate]]
 *   kind = "hxon-schema"
 *   input = "schemas/parametric.schema.hxon"
 *   package = "cadkit.parametric"
 *   name = "ParametricHxonGenerated"
 */
class GenerateManifest {
	public static final KINDS = ["hxon-schema"];

	public final kind:String;
	public final input:String;
	public final packageName:String;
	public final name:String;
	public final prefix:Null<String>;
	public final unitTypes:Map<String, String>;

	public function new(kind:String, input:String, packageName:String, name:String, ?prefix:String,
			?unitTypes:Map<String, String>) {
		this.kind = kind;
		this.input = input;
		this.packageName = packageName;
		this.name = name;
		this.prefix = prefix;
		this.unitTypes = unitTypes == null ? new Map() : unitTypes;
	}
}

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
	public final legacySources:Array<String>;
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

	function new(version:Int, packageName:String, entry:Null<String>, legacySources:Array<String>,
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
		this.legacySources = legacySources.copy();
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
		return new PackageManifest(version, packageName, entry, legacySources, sourceRoots.concat([root]),
			unscopedSourceRoots.concat([root]), scopeSourceRoots, rootPackage, workspace, target, defines, outputDir,
			dependencies,
			native, ffi,
			compatibility, inlineEnabled, nullSafety, nullSafetyRules, instrument, app, packageVersion, publish,
			patches,
			shaderVariants, friends, documentationRequired, warnings, closureParameters, lint, generators,
			warningsAsErrors, nativeVariants, nativeFeatures);

	/** This manifest with `native` as its native libraries: the variant of them the project is built with. */
	public function withNative(native:NativeManifest):PackageManifest
		return new PackageManifest(version, packageName, entry, legacySources, sourceRoots, unscopedSourceRoots,
			scopeSourceRoots, rootPackage, workspace, target, defines, outputDir, dependencies, native, ffi,
			compatibility, inlineEnabled, nullSafety, nullSafetyRules, instrument, app, packageVersion, publish,
			patches, shaderVariants, friends, documentationRequired, warnings, closureParameters, lint,
			generators, warningsAsErrors, nativeVariants, nativeFeatures);

	/** This manifest with inlining on or off, as `inline` sets it. */
	public function withInlining(enabled:Bool):PackageManifest
		return new PackageManifest(version, packageName, entry, legacySources, sourceRoots, unscopedSourceRoots,
			scopeSourceRoots, rootPackage, workspace, target, defines, outputDir, dependencies, native, ffi,
			compatibility, enabled,
			nullSafety, nullSafetyRules, instrument, app, packageVersion, publish, patches, shaderVariants, friends,
			documentationRequired, warnings, closureParameters, lint, generators, warningsAsErrors,
			nativeVariants, nativeFeatures);

	/** The manifest `haxeon create` writes and every lookup prefers. */
	public static inline final TOML_NAME = "haxeon.toml";

	/** Legacy manifest format, kept only for `haxeon migrate`. */
	public static inline final JSON_NAME = "haxeon.json";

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
	public static function decode(path:String, content:String):JsonObject {
		var raw:JsonValue;
		try {
			raw = isToml(path) ? TomlDocument.parse(content) : JsonValues.parse(content);
		} catch (error:Exception) {
			throw new InternalError('Could not parse $path: ${error}');
		}
		var table = JsonValues.table(raw);
		if (table == null)
			throw new InternalError('$path must contain a JSON object');
		return table;
	}

	public static function isToml(path:String):Bool
		return Paths.extension(path).toLowerCase() == "toml";

	/** The order a written manifest's keys take, the schema's (version, entry, sources, ...); other keys follow alphabetically. */
	static final FIELD_ORDER = [
		"version", "name", "entry", "sources", "sourceRoots", "unscopedSourceRoots", "scopeSourceRoots", "rootPackage",
		"workspace",
		"target",
		"defines", "inline", "nullSafety", "closureParameters", "warnings", "warningsAsErrors",
		"outputDir", "package", "app",
		"dependencies", "patch", "native", "nativeFeatures", "nativeVariants",
		"ffi",
		"generate",
		"test", "boundaries",
		"format", "lint", "compatibility", "publish", "instrument", "shaderVariants"
	];

	/** A manifest's table (`decode`, or made by `haxeon create`) as a haxeon.toml's text. */
	public static function toToml(raw:JsonObject):String
		return TomlDocument.print(JsonValue.Object(raw), FIELD_ORDER);

	/**
	 * The haxeon.toml that says what the haxeon.json at `path` says. The result is checked: it must read back to the same values
	 * (a JSON null, which TOML cannot write, means what a missing key means) and to a manifest the loader accepts.
	 */
	public static function migrateToToml(path:String, content:String):String {
		parse(path, content);
		var raw = decode(path, content), text = toToml(raw), tomlPath = Paths.withExtension(path, "toml");
		if (!ManifestSchema.sameValue(JsonValue.Object(raw), TomlDocument.parse(text)))
			throw new InternalError('$path cannot be written as TOML without changing it');
		parse(tomlPath, text);
		return text;
	}

	public static function parse(path:String, content:String):PackageManifest {
		var wsContext = findWorkspaceContext(path),
			raw = new ManifestObject(resolveWorkspacePaths(expandShorthand(decode(path, content), path), path,
				wsContext),
				path),
			version = raw.requireVersion(1, 1),
			wsDefaults = wsContext == null ? null : wsContext.defaults;
		var packageTable = parsePackageTable(raw, path),
			packageData = packageTable == null ? null : packageTable.within('$path package'),
			packageName = packageTable == null
				? Paths.withoutDirectory(Paths.directory(path)) : packageTable.requiredString("name"),
			entry = raw.optionalNullableString("entry"),
			legacySources = raw.stringArray("sources", []),
			sourceRoots = raw.stringArray("sourceRoots", ["src"]),
			unscopedSourceRoots = raw.stringArray("unscopedSourceRoots", []),
			defaultScopeSourceRoots = wsDefaults != null && wsDefaults.scopeSourceRoots != null
				? wsDefaults.scopeSourceRoots : true,
			scopeSourceRoots = raw.has("scopeSourceRoots") ? raw.optionalBool("scopeSourceRoots", true)
				: defaultScopeSourceRoots,
			rootPackage = raw.optionalNullableString("rootPackage"),
			workspace = raw.stringArray("workspace", []),
			target = raw.optionalString("target", wsDefaults != null && wsDefaults.target != null
				? wsDefaults.target : "host"),
			defines = raw.stringArray("defines", []),
			inlineEnabled:Null<Bool> = raw.has("inline") ? raw.optionalBool("inline", true) : null,
			outputDir = raw.optionalString("outputDir", defaultOutputDir(path)),
			compatibility = PackageCompatibility.parse(raw.get("compatibility"), path),
			dependencies:Map<String, PackageDependency> = new Map();
		ManifestSchema.validatePathSegment(packageName, '$path package name');
		if (rootPackage != null && !isDottedPackagePath(rootPackage))
			throw new InternalError('$path "rootPackage" must be a valid dotted Haxe package path, not "$rootPackage"');
		if (sourceRoots.length == 0)
			throw new InternalError('$path must list at least one path in "sourceRoots"');
		for (sourceRoot in unscopedSourceRoots)
			if (sourceRoots.indexOf(sourceRoot) < 0)
				throw new InternalError('$path "unscopedSourceRoots" must name roots listed in "sourceRoots"');
		try {
			Target.parse(target);
		} catch (error:Exception) {
			throw new InternalError('$path has an invalid target "$target": ${error}');
		}
		var rawDependencies = raw.optionalObject("dependencies");
		if (rawDependencies != null) {
			var dependencyNames = rawDependencies.keys();
			std.Comparison.sort(dependencyNames);
			for (name in dependencyNames) {
				var dependency = rawDependencies.get(name),
					dependencyPath = '$path dependency "$name"',
					source = resolveDependencySource(dependency, name, path, wsContext),
					// The source parsed, so a dependency that is not a version range is a table.
					platforms = dependency?.asText() != null ? [] : ManifestObject.of(dependency, dependencyPath)
						.stringArray("platforms", []);
				for (platform in platforms)
					if (!AppManifest.PLATFORMS.contains(platform))
						throw new UsageError('$dependencyPath has an unknown platform "$platform"');
				dependencies.set(name, new PackageDependency(new PackageId(name), source, platforms));
			}
		}
		// Only a workspace reads it (`WorkspaceMembers`), but a mistake in it is one of this manifest.
		TestManifest.parse(raw, path);
		// Only `haxeon lint` reads them.
		parseBoundaryTables(raw, path);
		var nativeData = raw.optionalObject("native"),
			native:Null<NativeManifest> = null;
		if (nativeData != null) {
			var nativeSources = nativeData.stringArray("sources", []),
				includeDirs = nativeData.stringArray("includeDirs", []),
				standard = nativeData.optionalNullableString("std"),
				supportedTargets = nativeData.stringArray("targets", ["host", "android"]),
				cmakeTable = nativeData.optionalObject("cmake", "native.cmake"),
				cmake:Null<NativeCMakeManifest> = null,
				cargoTable = nativeData.optionalObject("cargo", "native.cargo"),
				cargo:Null<NativeCargoManifest> = null,
				hxonTable = nativeData.optionalObject("hxon", "native.hxon"),
				hxon:Null<NativeHxonManifest> = null;
			if (cmakeTable != null)
				cmake = parseNativeCMake(cmakeTable.within('$path native.cmake'));
			if (cargoTable != null) {
				var cargoData = cargoTable.within('$path native.cargo'),
					library = cargoData.requiredString("library");
				ManifestSchema.validatePathSegment(library, '$path native.cargo library name');
				cargo = new NativeCargoManifest(cargoData.requiredString("manifest"), library,
					cargoData.optionalNullableString("package"), cargoData.stringArray("features", []),
					cargoData.stringArray("inputs", []));
			}
			if (hxonTable != null)
				hxon = parseNativeHxon(hxonTable.within('$path native.hxon'));
			var providerCount = (nativeSources.length > 0 ? 1 : 0) + (cmake != null ? 1 : 0)
				+ (cargo != null ? 1 : 0) + (hxon != null ? 1 : 0);
			if (providerCount == 0)
				throw new InternalError('$path "native" requires "sources", "cmake", "cargo", or "hxon"');
			if (providerCount > 1)
				throw new InternalError('$path "native" cannot combine "sources", "cmake", "cargo", and "hxon"');
			for (supportedTarget in supportedTargets)
				try {
					Target.parse(supportedTarget);
				} catch (error:Exception) {
					throw new InternalError('$path "native.targets" contains an invalid target "$supportedTarget": ${error}');
				}
			native = new NativeManifest(nativeSources, includeDirs, standard, cmake, supportedTargets, cargo,
				parseNativeVariants(nativeData, path), nativeData.stringArray("features", []), hxon);
			for (name => variant in native.variants)
				for (feature in variant.features)
					if (native.features.indexOf(feature) < 0)
						throw new UsageError('$path native.variants.$name has feature "$feature", which "native.features" does not list');
		}
		var ffiData = raw.optionalObject("ffi"),
			ffi:Null<FfiManifest> = null;
		if (ffiData != null) {
			var imports = ffiData.stringArray("imports", []),
				interfaces = ffiInterfaces(ffiData, path),
				projections = ffiData.stringArray("projections", []),
				audits = ffiAudits(ffiData, path);
			if (imports.length == 0 && interfaces.length == 0 && projections.length == 0 && audits.length == 0)
				throw new InternalError('$path "ffi" requires "imports", "interfaces", "projections", or "audit"');
			ffi = new FfiManifest(imports, interfaces, projections, audits);
		}
		var defaultNullSafety = wsDefaults != null && wsDefaults.nullSafety != null
			? wsDefaults.nullSafety : NullSafetyMode.Strict,
			nullSafety = raw.has("nullSafety") ? parseNullSafety(raw, path) : defaultNullSafety,
			defaultWarningsAsErrors = wsDefaults != null && wsDefaults.warningsAsErrors != null
				? wsDefaults.warningsAsErrors : false,
			warningsAsErrors = raw.has("warningsAsErrors") ? raw.optionalBool("warningsAsErrors", false)
				: defaultWarningsAsErrors;
		return new PackageManifest(version, packageName, entry, legacySources, sourceRoots, unscopedSourceRoots,
			scopeSourceRoots, rootPackage, workspace, target, defines,
			outputDir, dependencies, native, ffi, compatibility, inlineEnabled,
			nullSafety, [], parseInstrument(raw, path), parseApp(raw, packageName, path),
			packageData == null ? null : packageData.optionalNullableString("version"),
			parsePublish(raw, path), parsePatches(raw, path), parseShaderVariants(raw, path),
			packageData == null ? [] : packageData.stringArray("friends", []),
			packageData != null && parseDocumentation(packageData, path), parseWarnings(raw, path),
			parseClosureParameters(raw, path) ?? wsDefaults?.closureParameters,
			parseLintTable(raw, path, wsDefaults),
			parseGenerators(raw, path), warningsAsErrors, parseNativeVariantChoices(raw, path),
			parseNativeFeatures(raw, path));
	}

	static function parseNativeCMake(table:ManifestObject):NativeCMakeManifest {
		var library = table.optionalNullableString("library"),
			libraries = table.stringArray("libraries", []);
		if (table.has("libraries")) {
			if (library != null)
				throw new InternalError('${table.context} cannot combine "library" and "libraries"');
			if (libraries.length == 0)
				throw new InternalError('${table.context} "libraries" must not be empty');
		}
		var names = library == null ? libraries : [library],
			seen = new Map<String, Bool>();
		for (name in names) {
			ManifestSchema.validatePathSegment(name, '${table.context} library name');
			if (seen.exists(name))
				throw new InternalError('${table.context} contains duplicate library "$name"');
			seen.set(name, true);
		}
		return new NativeCMakeManifest(table.requiredString("source"), table.requiredString("target"),
			table.stringArray("inputs", []), library, libraries, parseStaticTargets(table, names));
	}

	static function parseNativeHxon(table:ManifestObject):NativeHxonManifest {
		var library = table.optionalNullableString("library"),
			libraries = table.stringArray("libraries", []);
		if (table.has("libraries")) {
			if (library != null)
				throw new InternalError('${table.context} cannot combine "library" and "libraries"');
			if (libraries.length == 0)
				throw new InternalError('${table.context} "libraries" must not be empty');
		}
		var names = library == null ? libraries : [library],
			seen = new Map<String, Bool>();
		for (name in names) {
			ManifestSchema.validatePathSegment(name, '${table.context} library name');
			if (seen.exists(name))
				throw new InternalError('${table.context} contains duplicate library "$name"');
			seen.set(name, true);
		}
		var file = table.optionalNullableString("file") ?? "native.hxon";
		return new NativeHxonManifest(file, table.requiredString("target"), table.stringArray("inputs", []), library,
			libraries, parseStaticTargets(table, names));
	}

	/** `staticTargets` of a CMake table: every one of its `libraries` (`names`) to a target, or none. */
	static function parseStaticTargets(table:ManifestObject, names:Array<String>):Map<String, String> {
		var targets:Map<String, String> = [],
			data = table.optionalObject("staticTargets");
		if (data == null)
			return targets;
		for (name in data.keys()) {
			if (names.indexOf(name) < 0)
				throw new UsageError('${table.context} "staticTargets" names "$name", which is not one of its libraries');
			targets.set(name, data.requiredString(name));
		}
		for (name in names)
			if (!targets.exists(name))
				throw new UsageError('${table.context} "staticTargets" has no target for library "$name"');
		return targets;
	}

	/** `[native.variants.NAME]`: the other builds of a package's native libraries. */
	static function parseNativeVariants(nativeData:ManifestObject, path:String):Map<String, NativeVariant> {
		var variants:Map<String, NativeVariant> = [],
			table = nativeData.optionalObject("variants", "native.variants");
		if (table == null)
			return variants;
		for (name in table.keys()) {
			var context = '$path native.variants.$name';
			ManifestSchema.validatePathSegment(name, '$path native variant name');
			var variant = ManifestObject.tryOf(table.get(name), context);
			if (variant == null)
				throw new UsageError('$context must be a table');
			for (key in variant.keys())
				if (key != "cmake" && key != "hxon" && key != "features" && key != "platforms")
					throw new UsageError('$context has unknown setting "$key" (known: cmake, hxon, features, platforms)');
			var cmake = variant.optionalObject("cmake"),
				hxon = variant.optionalObject("hxon");
			if (cmake == null && hxon == null)
				throw new UsageError('$context requires "cmake" or "hxon"');
			if (cmake != null && hxon != null)
				throw new UsageError('$context cannot combine "cmake" and "hxon"');
			var platforms = variant.stringArray("platforms", []);
			for (platform in platforms)
				if (AppManifest.PLATFORMS.indexOf(platform) < 0)
					throw new UsageError('$context has an unknown platform "$platform"');
			variants.set(name,
				new NativeVariant(cmake == null ? null : parseNativeCMake(cmake.within('$context.cmake')),
				variant.stringArray("features", []), platforms,
				hxon == null ? null : parseNativeHxon(hxon.within('$context.hxon'))));
		}
		return variants;
	}

	/** `[nativeVariants]`: package names to the variant of each that the project is built with. */
	static function parseNativeVariantChoices(raw:ManifestObject, path:String):Map<String, String> {
		var choices:Map<String, String> = [],
			table = raw.optionalObject("nativeVariants");
		if (table != null) {
			var data = table.within('$path nativeVariants');
			for (name in data.keys())
				choices.set(name, data.requiredString(name));
		}
		return choices;
	}

	/** `[nativeFeatures]`: package names to what this package uses of the native libraries of each. */
	static function parseNativeFeatures(raw:ManifestObject, path:String):Map<String, Array<String>> {
		var features:Map<String, Array<String>> = [],
			table = raw.optionalObject("nativeFeatures");
		if (table != null) {
			var data = table.within('$path nativeFeatures');
			for (name in data.keys())
				features.set(name, data.stringArray(name, []));
		}
		return features;
	}

	static function parseGenerators(raw:ManifestObject, path:String):Array<GenerateManifest> {
		var entries = raw.optionalArray("generate");
		if (entries == null)
			return [];
		var result:Array<GenerateManifest> = [];
		var seenNames = new Map<String, Bool>();
		var seenOutputs = new Map<String, Bool>();
		for (index in 0...entries.length) {
			var context = '$path generate[$index]';
			var table = ManifestObject.tryOf(entries[index], context);
			if (table == null)
				throw new UsageError('$context must be a table');
			for (key in table.keys())
				if (key != "kind" && key != "input" && key != "package" && key != "name" && key != "prefix"
					&& key != "unitTypes")
					throw new UsageError('$context has unknown setting "$key" (known: kind, input, package, name, prefix, unitTypes)');
			var kind = try table.requiredString("kind") catch (error:InternalError) {
				throw new UsageError(error.message);
			};
			if (GenerateManifest.KINDS.indexOf(kind) < 0)
				throw new UsageError('$context "kind" must be one of '
					+ [for (k in GenerateManifest.KINDS) '"$k"'].join(", ") + ', not "$kind"');
			var input = try table.requiredString("input") catch (error:InternalError) {
				throw new UsageError(error.message);
			};
			var pkg = try table.requiredString("package") catch (error:InternalError) {
				throw new UsageError(error.message);
			};
			if (!isDottedPackagePath(pkg))
				throw new UsageError('$context "package" must be a valid dotted Haxe package path, not "$pkg"');
			var name = try table.requiredString("name") catch (error:InternalError) {
				throw new UsageError(error.message);
			};
			if (!Regex.compile("^[A-Z][A-Za-z0-9_]*$").unwrap().isMatch(name))
				throw new UsageError('$context "name" must be a valid uppercase Haxe type name, not "$name"');
			var prefix = try table.optionalNullableString("prefix") catch (error:InternalError) {
				throw new UsageError(error.message);
			};
			if (prefix != null && !Regex.compile("^[A-Z][A-Za-z0-9_]*$").unwrap().isMatch(prefix))
				throw new UsageError('$context "prefix" must be a valid uppercase Haxe identifier prefix, not "$prefix"');
			var unitTypes = new Map<String, String>();
			var rawUnits = try table.optionalObject("unitTypes", context) catch (error:InternalError) {
				throw new UsageError(error.message);
			};
			if (rawUnits != null) {
				for (unitKind in rawUnits.keys()) {
					if (!Regex.compile("^[A-Za-z_][A-Za-z0-9_]*$").unwrap().isMatch(unitKind))
						throw new UsageError('$context "unitTypes" key "$unitKind" must be a valid quantity kind identifier');
					var unitType = try rawUnits.requiredString(unitKind) catch (error:InternalError) {
						throw new UsageError(error.message);
					};
					if (!Regex.compile("^(?:[a-z][a-z0-9_]*\\.)*[A-Z][A-Za-z0-9_]*$").unwrap().isMatch(unitType))
						throw new UsageError('$context "unitTypes.$unitKind" must be a valid Haxe type path, not "$unitType"');
					unitTypes.set(unitKind, unitType);
				}
			}
			if (seenNames.exists(name))
				throw new UsageError('$path "generate" declares duplicate generator name "$name"');
			seenNames.set(name, true);
			var fullOutput = pkg + "." + name;
			if (seenOutputs.exists(fullOutput))
				throw new UsageError('$path "generate" declares duplicate target module "$fullOutput"');
			seenOutputs.set(fullOutput, true);
			result.push(new GenerateManifest(kind, input, pkg, name, prefix, unitTypes));
		}
		return result;
	}

	/**
	 * Parses and validates only the lint configuration of a manifest file: its `[lint]` section with the enclosing workspace's
	 * `[defaults.lint]`, or null when neither exists.
	 */
	public static function parseLint(path:String, content:String):Null<LintManifest> {
		var wsContext = findWorkspaceContext(path);
		return parseLintTable(new ManifestObject(decode(path, content), path), path,
			wsContext == null ? null : wsContext.defaults);
	}

	/**
	 * The package's `preset` replaces the workspace's and its `enable` adds to it, also a rule the workspace disables. Its `disable`
	 * applies last (`LintManifest.resolveRules`), so it also turns inherited rules off.
	 */
	static function parseLintTable(raw:ManifestObject, path:String,
			wsDefaults:Null<WorkspaceDefaults>):Null<LintManifest> {
		var declared = raw.get("lint"),
			inherited = wsDefaults == null ? null : wsDefaults.lintEnable,
			inheritedDisable = wsDefaults?.lintDisable ?? [],
			preset = wsDefaults?.lintPreset ?? "default";
		if (declared == null)
			return inherited == null ? null : new LintManifest(preset, inherited, inheritedDisable);
		var table = ManifestObject.tryOf(declared, '$path lint');
		if (table == null)
			throw new UsageError('$path "lint" must be a table');
		for (key in table.keys())
			if (key != "preset" && key != "enable" && key != "disable" && key != "allowUnusedDependencies"
				&& key != "allowUndeclaredDependencies")
				throw new UsageError('$path "lint" has unknown setting "$key" (known: preset, enable, disable, allowUnusedDependencies, allowUndeclaredDependencies)');
		var rawPreset = table.get("preset");
		if (rawPreset != null) {
			var named = rawPreset.asText();
			if (named == null || LintManifest.PRESETS.indexOf(named) < 0)
				throw new UsageError('$path "lint.preset" must be one of '
					+ [for (p in LintManifest.PRESETS) '"$p"'].join(", ") + ', not "${JsonValues.display(rawPreset)}"');
			preset = named;
		}
		var enable = try table.stringArray("enable", []) catch (error:InternalError) {
			throw new UsageError(error.message);
		};
		for (name in enable)
			if (LintManifest.expandRuleOrGroup(name) == null)
				throw new UsageError('$path "lint.enable" names unknown lint rule or group "$name" '
					+ '(groups: ${LintManifest.PRESETS.join(", ")}; rules: ${LintManifest.FILE_RULES.join(", ")})');
		var disable = try table.stringArray("disable", []) catch (error:InternalError) {
			throw new UsageError(error.message);
		};
		for (name in disable)
			if (LintManifest.expandRuleOrGroup(name) == null)
				throw new UsageError('$path "lint.disable" names unknown lint rule or group "$name" '
					+ '(groups: ${LintManifest.PRESETS.join(", ")}; rules: ${LintManifest.FILE_RULES.join(", ")})');
		var allowUnusedDependencies = try table.stringArray("allowUnusedDependencies", [])
			catch (error:InternalError) {
				throw new UsageError(error.message);
			};
		var allowUndeclaredDependencies = try table.stringArray("allowUndeclaredDependencies", [])
			catch (error:InternalError) {
				throw new UsageError(error.message);
			};
		if (inheritedDisable.length > 0) {
			var enabled:Array<String> = [];
			for (name in enable)
				enabled = enabled.concat(LintManifest.expandRuleOrGroup(name) ?? []);
			var kept:Array<String> = [];
			for (name in inheritedDisable) {
				var rules = LintManifest.expandRuleOrGroup(name) ?? [],
					remaining = [for (rule in rules) if (enabled.indexOf(rule) < 0) rule];
				kept = kept.concat(remaining.length == rules.length ? [name] : remaining);
			}
			disable = kept.concat([for (name in disable) if (kept.indexOf(name) < 0) name]);
		}
		if (inherited != null)
			enable = inherited.concat([for (name in enable) if (inherited.indexOf(name) < 0) name]);
		return new LintManifest(preset, enable, disable, allowUnusedDependencies, allowUndeclaredDependencies);
	}

	/** Parses and validates only the module boundaries of a manifest file: its `[[boundaries]]`. */
	public static function parseBoundaries(path:String, content:String):Array<ModuleBoundary>
		return parseBoundaryTables(new ManifestObject(decode(path, content), path), path);

	static function parseBoundaryTables(raw:ManifestObject, path:String):Array<ModuleBoundary> {
		var declared = raw.get("boundaries");
		if (declared == null)
			return [];
		var entries = declared.asList();
		if (entries == null)
			throw new UsageError('$path "boundaries" must be an array of tables, as [[boundaries]]');
		var boundaries:Array<ModuleBoundary> = [], names:Map<String, Bool> = [];
		for (index in 0...entries.length) {
			var context = '$path boundaries[$index]',
				found = ManifestObject.tryOf(entries[index], context);
			if (found == null)
				throw new UsageError('$context must be a table');
			final table:ManifestObject = found;
			for (key in table.keys())
				if (key != "name" && key != "roots" && key != "deny" && key != "allow")
					throw new UsageError('$context has unknown setting "$key" (known: name, roots, deny, allow)');
			var label = table.get("name")?.asText();
			if (label == null || label.isEmpty())
				throw new UsageError('$context requires a non-empty "name" string');
			if (names.exists(label))
				throw new UsageError('$path "boundaries" declares duplicate boundary name "$label"');
			names.set(label, true);
			function patterns(field:String, required:Bool):Array<String> {
				var values = try table.stringArray(field, []) catch (error:InternalError) {
					throw new UsageError(error.message);
				};
				if (required && values.length == 0)
					throw new UsageError('$context requires a non-empty "$field" array');
				for (value in values)
					if (!ModuleBoundary.isPattern(value))
						throw new UsageError('$context "$field" entry "$value" is not a module name or "package.*"');
				return values;
			}
			boundaries.push(new ModuleBoundary(label, patterns("roots", true), patterns("deny", true),
				patterns("allow", false)));
		}
		return boundaries;
	}

	/** The `[package]` table, named by the manifest's path in errors, or null when it is left out. */
	static function parsePackageTable(raw:ManifestObject, path:String):Null<ManifestObject> {
		var declared = raw.get("package");
		if (declared == null)
			return null;
		var table = ManifestObject.tryOf(declared, path);
		if (table == null)
			throw new InternalError('$path must contain an object with a "name" string');
		return table;
	}

	/** `package.documentation`: "required", or left out. */
	static function parseDocumentation(packageData:ManifestObject, path:String):Bool {
		var value = packageData.optionalNullableString("documentation");
		if (value == null)
			return false;
		if (value != "required")
			throw new UsageError('$path "package.documentation" is "required" or left out, not "$value"');
		return true;
	}

	/** `warnings`: a table from a warning's name, or `all`, to its level (`[warnings] unused-local = "off"`). */
	static function parseWarnings(raw:ManifestObject, path:String):Array<compiler.WarningRule> {
		var declared = raw.get("warnings");
		if (declared == null)
			return [];
		var value = ManifestObject.tryOf(declared, path);
		if (value == null)
			throw new UsageError('$path "warnings" must be a table from a warning\'s name to its level');
		var rules:Array<compiler.WarningRule> = [], names = value.keys();
		// `all` first, so a named warning's own level refines it.
		names.sort((left, right) -> left == right ? 0 : left == compiler.WarningRule.ALL ? -1 : right
			== compiler.WarningRule.ALL ? 1 : std.Comparison.compare(left, right));
		for (name in names) {
			var levelText = value.get(name)?.asText(),
				level = levelText == null ? null : compiler.WarningRule.WarningLevel.parse(levelText);
			if (compiler.WarningRule.NAMES.indexOf(name) < 0)
				throw new UsageError('$path "warnings" names no warning "$name"; the names are '
					+ compiler.WarningRule.NAMES.join(", "));
			if (level == null)
				throw new UsageError('$path "warnings.$name" must be one of '
					+ [for (level in compiler.WarningRule.WarningLevel.NAMES) '"$level"'].join(", "));
			rules.push(new compiler.WarningRule(name, level));
		}
		return rules;
	}

	/** `publish`: false, or a table with `exclude` and `vendor` (PublishManifest). */
	static function parsePublish(raw:ManifestObject, path:String):PublishManifest {
		var declared = raw.get("publish");
		if (declared == null)
			return new PublishManifest(true);
		var enabled = declared.asBool();
		if (enabled != null) {
			if (enabled)
				throw new UsageError('$path "publish" is false or a table; leave it out to publish the package');
			return new PublishManifest(false);
		}
		var value = ManifestObject.tryOf(declared, '$path publish');
		if (value == null)
			throw new UsageError('$path "publish" must be false or a table');
		var vendor:Map<String, String> = [], rawVendor = value.get("vendor");
		if (rawVendor != null) {
			var vendorTable = ManifestObject.tryOf(rawVendor, path);
			if (vendorTable == null)
				throw new UsageError('$path "publish.vendor" must be a table of directories');
			for (name in vendorTable.keys()) {
				var directory = vendorTable.get(name)?.asText();
				if (directory == null || directory.isEmpty())
					throw new InternalError('$path requires a non-empty "publish.vendor.$name" string');
				vendor.set(name, directory);
			}
		}
		return new PublishManifest(true, value.stringArray("exclude", []), vendor);
	}

	/** `[patch.REGISTRY]`, each entry a `{ path = ... }` table. */
	static function parsePatches(raw:ManifestObject, path:String):Map<String, Map<String, String>> {
		var patches:Map<String, Map<String, String>> = [], declared = raw.get("patch");
		if (declared == null)
			return patches;
		var value = ManifestObject.tryOf(declared, path);
		if (value == null)
			throw new UsageError('$path "patch" must be a table of registries, as [patch.haxeon]');
		for (registry in value.keys()) {
			var entries = ManifestObject.tryOf(value.get(registry), path);
			if (entries == null)
				throw new UsageError('$path "patch.$registry" must be a table of packages');
			var patched:Map<String, String> = [];
			for (name in entries.keys()) {
				var entry = ManifestObject.tryOf(entries.get(name), path),
					rawPath = entry == null ? null : entry.get("path")?.asText();
				if (entry == null || rawPath == null || entry.keys().length != 1)
					throw new UsageError('$path "patch.$registry.$name" must be { path = "DIRECTORY" }');
				patched.set(name, rawPath);
			}
			patches.set(registry, patched);
		}
		return patches;
	}

	/** The `[app]` section: a name (the package's by default), a reverse-domain `id`, a `version`, an `icon` and the `platforms`. */
	static function parseApp(raw:ManifestObject, packageName:String, path:String):Null<AppManifest> {
		var declared = raw.get("app");
		if (declared == null)
			return null;
		var app = ManifestObject.tryOf(declared, path);
		if (app == null)
			throw new UsageError('$path "app" must be a table');
		var id = app.optionalString("id", "");
		if (!isAndroidApplicationId(id))
			throw new UsageError('$path "app.id" must be a reverse-domain identifier, such as "com.example.hello"');
		var platforms = app.stringArray("platforms", []);
		if (platforms.length == 0)
			throw new UsageError('$path "app.platforms" must name at least one of ${AppManifest.PLATFORMS.join(", ")}');
		for (platform in platforms)
			if (AppManifest.PLATFORMS.indexOf(platform) < 0)
				throw new UsageError('$path "app.platforms" names "$platform"; the platforms are ${AppManifest.PLATFORMS.join(", ")}');
		var declaredIcon = app.get("icon"),
			icon = declaredIcon?.asText();
		if (declaredIcon != null && icon == null)
			throw new UsageError('$path "app.icon" must be a path');
		var webText = "canvas", webTrimHost = false;
		var declaredWeb = app.get("web");
		if (declaredWeb != null) {
			var web = ManifestObject.tryOf(declaredWeb, '$path app.web');
			if (web == null)
				throw new UsageError('$path "app.web" must be a table');
			webText = web.optionalString("text", "canvas");
			if (AppManifest.WEB_TEXT_BACKENDS.indexOf(webText) < 0)
				throw new UsageError('$path "app.web.text" must be one of ${AppManifest.WEB_TEXT_BACKENDS.join(", ")}, not "$webText"');
			webTrimHost = web.optionalBool("trimHost", false);
		}
		return new AppManifest(app.optionalString("name", packageName), id, app.optionalString("version", "1.0.0"),
			icon, platforms, webText, webTrimHost);
	}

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

	/** A dotted Haxe package path: one or more `.`-separated segments matching `[a-z_][a-zA-Z0-9_]*`. */
	static function isDottedPackagePath(value:String):Bool {
		if (value.isEmpty())
			return false;
		for (part in value.split(".")) {
			if (part.isEmpty())
				return false;
			var bytes = part.utf8Bytes(), first = bytes.get(0);
			if (!((first >= 97 && first <= 122) || first == 95))
				return false;
			for (index in 1...bytes.length) {
				var code = bytes.get(index);
				if ((!isAsciiLetter(code) && (code < 48 || code > 57) && code != 95))
					return false;
			}
		}
		return true;
	}

	/** A Java package name with at least two parts, as Android requires of an application ID. */
	static function isAndroidApplicationId(value:String):Bool {
		var parts = value.split(".");
		if (parts.length < 2)
			return false;
		for (part in parts) {
			if (part.isEmpty())
				return false;
			var bytes = part.utf8Bytes(), first = bytes.get(0);
			if ((!isAsciiLetter(first) && first != 95))
				return false;
			for (index in 1...bytes.length) {
				var code = bytes.get(index);
				if ((!isAsciiLetter(code) && (code < 48 || code > 57) && code != 95))
					return false;
			}
		}
		return true;
	}

	static function isAsciiLetter(code:Int):Bool
		return (code >= 65 && code <= 90) || (code >= 97 && code <= 122);

	/** The mode bits of a shared directory: sticky and writable by others. */
	static inline final SHARED_DIRECTORY = 0x202;

	/** The modes a manifest's `nullSafety` names. */
	public static final NULL_SAFETY_VALUES = ["strict", "strict-threaded", "off"];

	static inline final WORKSPACE_SETTLE_SECONDS = 3.0;

	/** `findWorkspaceFileIn`'s answers, by directory, with the directory's times when it was listed. */
	static final workspaceFileCache:Map<String, {signature:String, file:Null<String>}> = [];

	/** Cached `[defaults]` and `[dependencies]` read from enclosing `*.workspace.toml` / `*.workspace.json` files, keyed by file path. */
	static final workspaceContextCache:Map<String, {mtime:Float, size:Int, context:WorkspaceContext}> = [];

	/** The libraries the `members` of a workspace file match, by name, from the last scan for its context (`memberSource`). */
	static final memberCache:Map<String, {
		context:WorkspaceContext,
		libraries:Map<String, {member:WorkspaceMember, stamp:String}>
	}> = [];

	/** Parses and validates an optional `[defaults]` table from a workspace manifest document. */
	public static function parseWorkspaceDefaults(document:ManifestObject, path:String):Null<WorkspaceDefaults> {
		var defaults = document.optionalObject("defaults");
		if (defaults == null)
			return null;
		var nullSafety:Null<NullSafetyMode> = null;
		if (defaults.has("nullSafety")) {
			var raw = defaults.get("nullSafety");
			if (raw != null) {
				var text = raw.asText(),
					mode = text != null && NULL_SAFETY_VALUES.indexOf(text) >= 0 ? NullSafetyMode.parse(text) : null;
				if (mode == null)
					throw new InternalError('$path defaults "nullSafety" must be one of '
						+ [for (name in NULL_SAFETY_VALUES) '"$name"'].join(", "));
				nullSafety = mode;
			}
		}
		var warningsAsErrors:Null<Bool> = defaults.has("warningsAsErrors")
			? defaults.optionalBool("warningsAsErrors", false) : null;
		var scopeSourceRoots:Null<Bool> = defaults.has("scopeSourceRoots")
			? defaults.optionalBool("scopeSourceRoots", true) : null;
		var target = defaults.optionalNullableString("target");
		if (target != null)
			try {
				Target.parse(target);
			} catch (error:Exception) {
				throw new InternalError('$path defaults has an invalid target "$target": ${error}');
			}
		var lint = parseWorkspaceLint(defaults, path);
		return {
			nullSafety: nullSafety,
			warningsAsErrors: warningsAsErrors,
			scopeSourceRoots: scopeSourceRoots,
			target: target,
			closureParameters: parseClosureParameters(defaults, '$path defaults'),
			lintPreset: lint?.preset,
			lintEnable: lint?.enable,
			lintDisable: lint?.disable
		};
	}

	/** The `[defaults]` the manifest at `path` inherits, from the nearest enclosing workspace file, or null without any. */
	public static function inheritedDefaults(path:String):Null<WorkspaceDefaults> {
		var wsContext = findWorkspaceContext(path);
		return wsContext == null ? null : wsContext.defaults;
	}

	/** Where the builds of the workspace file `document`, in the directory `root`, go: its `buildDir`, or the default. */
	public static function workspaceBuildRoot(document:ManifestObject, root:String):String
		return Paths.normalize(Paths.join([root, document.nullableString("buildDir") ?? "build/workspace"]));

	/** The build root of the nearest workspace file enclosing the manifest at `path`, or null without a readable one. */
	public static function enclosingBuildRoot(path:String):Null<String> {
		var wsContext = findWorkspaceContext(path);
		return wsContext == null ? null : wsContext.buildRoot;
	}

	/** `[defaults.lint]`: the `preset`, `enable` and `disable` that packages start from, or null when the table is left out. */
	static function parseWorkspaceLint(defaults:ManifestObject,
			path:String):Null<{
				preset:Null<String>,
				enable:Array<String>,
				disable:Array<String>
			}> {
		var lint = defaults.optionalObject("lint", "defaults.lint");
		if (lint == null)
			return null;
		final table:ManifestObject = lint;
		for (key in table.keys())
			if (key != "preset" && key != "enable" && key != "disable")
				throw new UsageError('$path "defaults.lint" has unknown setting "$key" (known: preset, enable, disable)');
		var declaredPreset = table.get("preset"),
			preset = declaredPreset?.asText();
		if (declaredPreset != null && (preset == null || LintManifest.PRESETS.indexOf(preset) < 0))
			throw new UsageError('$path "defaults.lint.preset" must be one of '
				+ [for (name in LintManifest.PRESETS) '"$name"'].join(", ")
				+ ', not "${JsonValues.display(declaredPreset)}"');
		function rules(field:String):Array<String> {
			var names = table.stringArray(field, []);
			for (name in names)
				if (LintManifest.expandRuleOrGroup(name) == null)
					throw new UsageError('$path "defaults.lint.$field" names unknown lint rule or group "$name" '
						+ '(groups: ${LintManifest.PRESETS.join(", ")}; rules: ${LintManifest.FILE_RULES.join(", ")})');
			return names;
		}
		return {preset: preset, enable: rules("enable"), disable: rules("disable")};
	}

	/** Parses and validates an optional `[dependencies]` table from a workspace manifest document. */
	public static function parseWorkspaceDependencies(document:ManifestObject,
			path:String):Map<String, project.sources.PackageSource> {
		var result:Map<String, project.sources.PackageSource> = new Map();
		var rawDependencies = document.optionalObject("dependencies");
		if (rawDependencies == null)
			return result;
		var names = rawDependencies.keys();
		std.Comparison.sort(names);
		for (name in names) {
			var rawEntry = rawDependencies.get(name),
				entryPath = '$path dependency "$name"';
			result.set(name, PackageSourceCodec.parse(rawEntry, name, entryPath));
		}
		return result;
	}

	/**
	 * Parses a manifest `[dependencies]` entry, resolving `{ workspace = true }` against the nearest enclosing
	 * `*.workspace.toml` `[dependencies]` table. Path sources from the workspace are rewritten to relative
	 * `PackageSource.Workspace(...)` paths from `manifestPath`'s directory so all downstream tools resolve them uniformly.
	 */
	public static function resolveDependencySource(rawDependency:Null<JsonValue>, name:String, manifestPath:String,
			?wsContext:WorkspaceContext):project.sources.PackageSource {
		var dependencyPath = '$manifestPath dependency "$name"';
		if (!PackageSourceCodec.isWorkspaceInherited(rawDependency, dependencyPath))
			return PackageSourceCodec.parse(rawDependency, name, dependencyPath);
		var ctx = wsContext != null ? wsContext : findWorkspaceContext(manifestPath);
		if (ctx == null)
			throw new UsageError('$dependencyPath uses workspace = true, but no enclosing *.workspace.toml was found');
		if (ctx.error != null)
			throw new InternalError(ctx.error);
		var wsSource = ctx.dependencies.get(name) ?? memberSource(ctx, name);
		if (wsSource == null)
			throw new UsageError('$dependencyPath uses workspace = true, but "$name" is not declared in [dependencies] of ${ctx.path}'
				+ (ctx.members.length == 0 ? "" : ", nor a library its members match"));
		return switch wsSource {
			case Path(relPath) | Workspace(relPath):
				var targetAbs = Paths.normalize(Paths.isAbsolute(relPath) ? relPath : Paths.join([ctx.root, relPath]));
				project.sources.PackageSource.Workspace(relativePath(absoluteDirectory(manifestPath), targetAbs));
			case other:
				other;
		};
	}

	/** What a manifest path starts with to be relative to the directory of the enclosing `*.workspace.toml`. */
	static inline final WORKSPACE_VARIABLE = "${workspace}";

	/**
	 * `decode`, with the manifest's `${workspace}/` paths made relative to its directory, for tools that read a manifest's
	 * fields instead of a `PackageManifest`.
	 */
	public static function decodeResolvedTable(path:String, content:String):JsonObject
		return resolveWorkspacePaths(expandShorthand(decode(path, content), path), path, findWorkspaceContext(path));

	/**
	 * `decodeResolvedTable` as untyped objects, for the language server's lint (`editor.lsp.LspLint`) alone: other code reads
	 * the typed table.
	 */
	public static function decodeResolved(path:String, content:String):Dynamic
		return DynamicJson.of(JsonValue.Object(decodeResolvedTable(path, content)));

	/**
	 * The manifest table `raw` with its short forms written out: a top-level `name` as `package.name`, and an array of
	 * `dependencies` as a table that takes each from the workspace.
	 */
	public static function expandShorthand(raw:JsonObject, path:String):JsonObject {
		var name = JsonValues.get(raw, "name");
		if (name != null) {
			var text = name.asText();
			if (text == null || text.isEmpty())
				throw new UsageError('$path "name" must be a non-empty string');
			var packageData = JsonValues.get(raw, "package");
			if (packageData == null) {
				packageData = JsonValue.Object(JsonObject.of([]));
				raw = JsonValues.with(raw, "package", packageData);
			}
			var table = JsonValues.table(packageData);
			if (table != null) {
				if (JsonValues.get(table, "name") != null)
					throw new UsageError('$path sets both "name" and "package.name"; keep one');
				raw = JsonValues.without(JsonValues.with(raw, "package",
					JsonValue.Object(JsonValues.with(table, "name", name))), "name");
			}
		}
		var dependencies = JsonValues.get(raw, "dependencies")?.asList();
		if (dependencies != null) {
			var table:Array<JsonField> = [], listed:Map<String, Bool> = [];
			for (dependency in dependencies) {
				var dependencyName = dependency.asText();
				if (dependencyName == null || dependencyName.isEmpty())
					throw new UsageError('$path "dependencies" written as an array must hold only names of workspace dependencies');
				if (listed.exists(dependencyName))
					throw new UsageError('$path "dependencies" lists "$dependencyName" twice');
				listed.set(dependencyName, true);
				table.push(new JsonField(dependencyName,
					JsonValue.Object(JsonObject.of([new JsonField("workspace", JsonValue.Bool(true))]))));
			}
			raw = JsonValues.with(raw, "dependencies", JsonValue.Object(JsonObject.of(table)));
		}
		return raw;
	}

	/** Whether the manifest table `raw` (`decode`) describes a package: it has a `[package]` section, or its short form `name`. */
	public static function declaresPackage(raw:JsonObject):Bool
		return JsonValues.get(raw, "package") != null || JsonValues.get(raw, "name")?.asText() != null;

	/**
	 * The directory the entry `raw` of a manifest's dependencies names, relative to the manifest's, or null when it comes from
	 * elsewhere or does not resolve: for tools that read a manifest which may have errors.
	 */
	public static function dependencyDirectoryOf(raw:Null<JsonValue>, name:String, manifestPath:String):Null<String> {
		var source:Null<project.sources.PackageSource> = try resolveDependencySource(raw, name, manifestPath)
			catch (_:Exception) null;
		return source == null ? null : switch source {
			case Path(path) | Workspace(path): path;
			default: null;
		};
	}

	/** `dependencyDirectoryOf` of an entry of `decodeResolved`, for `editor.lsp.LspLint` alone. */
	public static function dependencyDirectory(raw:Dynamic, name:String, manifestPath:String):Null<String>
		return dependencyDirectoryOf(DynamicJson.valueOf(raw), name, manifestPath);

	/**
	 * The manifest table `raw` of the file at `path` with the settings it inherits from its workspace's `[defaults]`, for a
	 * copy that is read outside the workspace. The lint configuration, which only the package's own development uses, stays out.
	 */
	public static function withInheritedDefaults(raw:JsonObject, path:String):JsonObject {
		var defaults = inheritedDefaults(path);
		if (defaults == null)
			return raw;
		function inherit(field:String, value:Null<JsonValue>):Void
			if (value != null && !raw.has(field))
				raw = JsonValues.with(raw, field, value);
		function text(value:Null<String>):Null<JsonValue>
			return value == null ? null : JsonValue.Text(value);
		function flag(value:Null<Bool>):Null<JsonValue>
			return value == null ? null : JsonValue.Bool(value);
		inherit("nullSafety", text(defaults.nullSafety));
		inherit("warningsAsErrors", flag(defaults.warningsAsErrors));
		inherit("scopeSourceRoots", flag(defaults.scopeSourceRoots));
		inherit("target", text(defaults.target));
		inherit("closureParameters", text(defaults.closureParameters));
		return raw;
	}

	/**
	 * The manifest table `raw` with each path setting rewritten by `resolveWorkspacePath`. Values of the wrong type are left for
	 * the setting's own validation to report.
	 */
	static function resolveWorkspacePaths(raw:JsonObject, manifestPath:String,
			wsContext:Null<WorkspaceContext>):JsonObject {
		function resolveText(value:JsonValue):JsonValue {
			var text = value.asText();
			return text == null ? value : JsonValue.Text(resolveWorkspacePath(text, manifestPath, wsContext));
		}
		function resolve(table:JsonObject, keys:Array<String>):JsonObject {
			for (key in keys) {
				var value = JsonValues.get(table, key);
				if (value == null)
					continue;
				var items = value.asList();
				table = JsonValues.with(table, key, items == null
					? resolveText(value) : JsonValue.List([for (item in items) resolveText(item)]));
			}
			return table;
		}
		// `table` with its table `name`, when it has one, as `edit` makes it.
		function within(table:JsonObject, name:String, edit:(JsonObject) -> JsonObject):JsonObject {
			var child = JsonValues.table(table.field(name));
			return child == null ? table : JsonValues.with(table, name, JsonValue.Object(edit(child)));
		}
		// Likewise each table of the array `name`.
		function each(table:JsonObject, name:String, keys:Array<String>):JsonObject {
			var items = JsonValues.get(table, name)?.asList();
			if (items == null)
				return table;
			return JsonValues.with(table, name, JsonValue.List([for (item in items) {
				var entry = JsonValues.table(item);
				entry == null ? item : JsonValue.Object(resolve(entry, keys));
			}]));
		}
		function providers(table:JsonObject):JsonObject {
			table = within(table, "cmake", cmake -> resolve(cmake, ["source", "inputs"]));
			return within(table, "hxon", hxon -> resolve(hxon, ["file", "inputs"]));
		}
		raw = resolve(raw, ["sourceRoots", "unscopedSourceRoots", "sources"]);
		raw = each(raw, "generate", ["input"]);
		raw = within(raw, "native", native -> {
			native = providers(resolve(native, ["sources", "includeDirs"]));
			native = within(native, "cargo", cargo -> resolve(cargo, ["manifest", "inputs"]));
			return within(native, "variants", variants -> {
				for (field in variants)
					variants = within(variants, field.name, providers);
				return variants;
			});
		});
		raw = within(raw, "test", test -> resolve(test, ["inputs"]));
		return within(raw, "ffi", ffi -> {
			ffi = resolve(ffi, ["imports", "interfaces", "projections"]);
			ffi = each(ffi, "interfaces", ["path"]);
			return each(ffi, "audit", ["header", "output", "includes", "excludeHeaders", "dependencyHxi"]);
		});
	}

	/**
	 * A manifest path as one relative to the manifest's directory: `${workspace}` and `${workspace}/PATH` name the directory of
	 * the nearest enclosing workspace file and a path below it; any other path is returned unchanged.
	 */
	static function resolveWorkspacePath(value:String, manifestPath:String, wsContext:Null<WorkspaceContext>):String {
		if (!value.contains(WORKSPACE_VARIABLE))
			return value;
		if (value != WORKSPACE_VARIABLE && !value.startsWith(WORKSPACE_VARIABLE + "/"))
			throw new UsageError('$manifestPath path "$value" may use $WORKSPACE_VARIABLE only as its first directory');
		if (wsContext == null)
			throw new UsageError('$manifestPath path "$value" uses $WORKSPACE_VARIABLE, but no enclosing *.workspace.toml was found');
		if (wsContext.error != null)
			throw new InternalError(wsContext.error);
		return relativePath(absoluteDirectory(manifestPath),
			Paths.join([wsContext.root, value.removePrefix(WORKSPACE_VARIABLE).removePrefix("/")]));
	}

	/** The normalized absolute directory of the manifest at `manifestPath`, which may be relative to the current one. */
	static function absoluteDirectory(manifestPath:String):String
		return Paths.directory(Paths.normalize(Paths.isAbsolute(manifestPath)
			? manifestPath : Paths.join([Files.workingDirectory().toString(), manifestPath])));

	/** Finds `[defaults]` and `[dependencies]` in the nearest enclosing `*.workspace.toml` (or legacy `*.workspace.json`) above `manifestPath`. */
	/** The workspace file whose `[defaults]` the manifest at `manifestPath` inherits; null for a package in no workspace. */
	public static function workspaceFileOf(manifestPath:String):Null<String>
		return findWorkspaceContext(manifestPath)?.path;

	static function findWorkspaceContext(manifestPath:String):Null<WorkspaceContext> {
		var absolute = Paths.normalize(Paths.isAbsolute(manifestPath)
			? manifestPath : Paths.join([Files.workingDirectory().toString(), manifestPath]));
		for (ancestor in Path.of(absolute).ancestors().slice(1)) {
			var directory = ancestor.toString();
			if (HostFiles.exists(directory) && HostFiles.isDirectory(directory)) {
				var wsFile = findWorkspaceFileIn(directory);
				if (wsFile != null)
					return loadWorkspaceContext(wsFile);
			}
		}
		return null;
	}

	/**
	 * `directory`'s workspace file: its `*.workspace.toml`, else its `*.workspace.json`, or null when it has none or several of the
	 * kind. Every manifest asks this of each directory above it, some of them large, so the names are taken in any order.
	 */
	static function findWorkspaceFileIn(directory:String):Null<String> {
		// A build asks about the same ancestors once per manifest and more, so a listing is remembered while the directory's
		// times stand. Those are whole seconds: it is kept only for a directory that had not changed for a while when it was
		// listed, as `ContentDigestCache` keeps a digest, so a file added within the same second is never missed.
		var listedAt = Clock.unixTime(),
			stat = HostFiles.status(directory),
			modified = stat.modifiedMilliseconds,
			changed = stat.changedMilliseconds;
		// Anyone may write to it and only a file's owner may remove it (/tmp, /var/tmp, /dev/shm): it is no one's workspace,
		// another user's file there must not configure this build, and listing its thousands of names costs every command.
		if (stat.mode & SHARED_DIRECTORY == SHARED_DIRECTORY)
			return null;
		var signature = stat.dev + ":" + stat.ino + ":" + modified + ":" + changed,
			cached = workspaceFileCache.get(directory);
		if (cached != null && cached.signature == signature)
			return cached.file;
		var found = listWorkspaceFile(directory),
			settled = (listedAt - WORKSPACE_SETTLE_SECONDS) * 1000.0;
		if (modified <= settled && changed <= settled)
			workspaceFileCache.set(directory, {signature: signature, file: found});
		return found;
	}

	static function listWorkspaceFile(directory:String):Null<String> {
		var toml:Null<String> = null, json:Null<String> = null;
		for (name in HostFiles.readDirectory(directory)) {
			if (name.endsWith(".workspace.toml")) {
				var full = Paths.join([directory, name]);
				if (!HostFiles.isDirectory(full)) {
					if (toml != null)
						return null;
					toml = Paths.normalize(full);
				}
			} else if (toml == null && name.endsWith(".workspace.json")) {
				var full = Paths.join([directory, name]);
				if (!HostFiles.isDirectory(full)) {
					if (json != null)
						json = "";
					else
						json = Paths.normalize(full);
				}
			}
		}
		if (toml != null)
			return toml;
		return json != null && json != "" ? json : null;
	}

	static function loadWorkspaceContext(wsFile:String):Null<WorkspaceContext> {
		var stat:FileStatus;
		try {
			stat = HostFiles.status(wsFile);
		} catch (_:Exception) {
			return null;
		}
		var mtime = stat.modifiedMilliseconds, size = stat.size;
		var cached = workspaceContextCache.get(wsFile);
		if (cached != null && cached.mtime == mtime && cached.size == size)
			return cached.context;
		var root = Paths.directory(wsFile);
		var context:WorkspaceContext = try {
			var content = HostFiles.readText(wsFile),
				parsed = isToml(wsFile) ? TomlDocument.parse(content) : JsonValues.parse(content),
				document = ManifestObject.tryOf(parsed, wsFile);
			if (document == null) {
				({
					path: wsFile,
					root: root,
					buildRoot: null,
					defaults: null,
					dependencies: new Map(),
					members: [],
					exclude: [],
					error: 'Invalid workspace file $wsFile'
				}:WorkspaceContext);
			} else {
				({
					path: wsFile,
					root: root,
					buildRoot: workspaceBuildRoot(document, root),
					defaults: parseWorkspaceDefaults(document, wsFile),
					dependencies: parseWorkspaceDependencies(document, wsFile),
					members: WorkspaceMembers.patterns(document, "members"),
					exclude: WorkspaceMembers.patterns(document, "exclude"),
					error: null
				}:WorkspaceContext);
			}
		} catch (error:Exception) {
			({
				path: wsFile,
				root: root,
				buildRoot: null,
				defaults: null,
				dependencies: new Map(),
				members: [],
				exclude: [],
				error: '$error'
			}:WorkspaceContext);
		};
		workspaceContextCache.set(wsFile, {mtime: mtime, size: size, context: context});
		return context;
	}

	/**
	 * The library named `name` that the `members` of the workspace match. A scan's answer is kept while the manifest it names stays
	 * as it was; a name it does not have scans again, as the package may be new.
	 */
	static function memberSource(ctx:WorkspaceContext, name:String):Null<project.sources.PackageSource> {
		if (ctx.members.length == 0)
			return null;
		var known = memberCache.get(ctx.path),
			library = known == null || known.context != ctx
				? null : known.libraries.get(name);
		if (library == null || library.stamp != fileStamp(library.member.manifestPath)) {
			var libraries:Map<String, {member:WorkspaceMember, stamp:String}> = [
				for (libraryName => member in WorkspaceMembers.libraries(WorkspaceMembers.scan(ctx.root, ctx.members,
					ctx.exclude), declared -> ctx.dependencies.exists(declared), ctx.path))
					libraryName => {member: member, stamp: fileStamp(member.manifestPath)}
			];
			memberCache.set(ctx.path, {context: ctx, libraries: libraries});
			library = libraries.get(name);
		}
		return library == null ? null : project.sources.PackageSource.Path(library.member.directory);
	}

	/** What tells an edit of the file at `path`, or that it is gone. */
	static function fileStamp(path:String):String {
		var stat:Null<FileStatus> = try HostFiles.status(path) catch (_:Exception) null;
		return stat == null ? "" : '${stat.modifiedMilliseconds}:${stat.size}';
	}

	/** `[test] inputs` as paths relative to the manifest at `path`, with `${workspace}` replaced. */
	public static function resolveTestInputs(inputs:Array<String>, path:String):Array<String>
		return [
			for (input in inputs)
				!input.contains(WORKSPACE_VARIABLE)
				? input : resolveWorkspacePath(input, path, findWorkspaceContext(path))
		];

	/** Relative path from normalized absolute directory `fromDir` to normalized absolute path `toPath`. */
	public static function relativePath(fromDir:String, toPath:String):String {
		var fromNorm = Paths.removeTrailingSlashes(Paths.normalize(fromDir)),
			toNorm = Paths.removeTrailingSlashes(Paths.normalize(toPath));
		if (fromNorm == toNorm)
			return ".";
		var fromParts = fromNorm == "" ? [] : fromNorm.split("/"),
			toParts = toNorm == "" ? [] : toNorm.split("/");
		// A root keeps its separator, which would otherwise count as one more, empty, directory.
		if (fromParts.length > 0 && fromParts[fromParts.length - 1] == "")
			fromParts.pop();
		if (toParts.length > 0 && toParts[toParts.length - 1] == "")
			toParts.pop();
		// Different Windows drive roots cannot be made relative.
		if (fromParts.length > 0 && toParts.length > 0 && fromParts[0] != toParts[0])
			return toNorm;
		var common = 0, limit = fromParts.length < toParts.length ? fromParts.length : toParts.length;
		while (common < limit && fromParts[common] == toParts[common])
			common++;
		var parts:Array<String> = [];
		for (_ in common...fromParts.length)
			parts.push("..");
		for (i in common...toParts.length)
			parts.push(toParts[i]);
		return parts.length == 0 ? "." : parts.join("/");
	}

	static function parseNullSafety(raw:ManifestObject, path:String):NullSafetyMode {
		var value = raw.get("nullSafety");
		if (value == null)
			return NullSafetyMode.Strict;
		var text = value.asText(),
			mode = text != null && NULL_SAFETY_VALUES.indexOf(text) >= 0 ? NullSafetyMode.parse(text) : null;
		if (mode == null)
			throw new InternalError('$path "nullSafety" must be one of '
				+ [for (name in NULL_SAFETY_VALUES) '"$name"'].join(", "));
		return mode;
	}

	/** `closureParameters`: "escaping", the default, or "borrowed"; null when it is left out. */
	static function parseClosureParameters(raw:ManifestObject, path:String):Null<ClosureParameters> {
		var value = raw.get("closureParameters");
		if (value == null)
			return null;
		var text = value.asText(),
			parsed = text == null ? null : ClosureParameters.parse(text);
		if (parsed == null)
			throw new InternalError('$path "closureParameters" must be "escaping" or "borrowed"');
		return parsed;
	}

	static function parseInstrument(raw:ManifestObject, path:String):Null<InstrumentManifest> {
		var data = raw.optionalObject("instrument");
		if (data == null)
			return null;
		var context = '$path instrument',
			haxe = instrumentSection(data, "haxe", context),
			native = instrumentSection(data, "native", context),
			boundary = instrumentSection(data, "boundary", context),
			imports = boundary.optionalString("imports", "blocking");
		if (imports != "blocking" && imports != "none")
			throw new InternalError('$path "instrument.boundary.imports" must be "blocking" or "none"');
		var declaredMinCall = data.get("minCallMicros"),
			minCall = declaredMinCall?.asNumber();
		if (declaredMinCall != null && (minCall == null || minCall < 0 || minCall > 4000000))
			throw new InternalError('$path "instrument.minCallMicros" must be a number from 0 to 4000000');
		return new InstrumentManifest(haxe.stringArray("include", ["*"]), haxe.stringArray("exclude", []),
			native.stringArray("include", ["**"]), native.stringArray("exclude", []), imports,
			boundary.stringArray("extra", []), boundary.optionalBool("dxgi", true),
			boundary.optionalBool("d3d11", true),
			boundary.optionalBool("vulkan", true),
			minCall == null ? InstrumentManifest.DEFAULT_MIN_CALL_MICROS : minCall);
	}

	/** `instrument.NAME`, an empty table when it is left out, named `context` in errors. */
	static function instrumentSection(data:ManifestObject, name:String, context:String):ManifestObject {
		var value = data.optionalObject(name, 'instrument.$name');
		return (value == null ? new ManifestObject(JsonObject.of([]), context) : value).within(context);
	}

	static function parseShaderVariants(raw:ManifestObject, path:String):Map<String, Map<String, Array<String>>> {
		var result:Map<String, Map<String, Array<String>>> = [];
		var declared = raw.get("shaderVariants");
		if (declared == null)
			return result;
		var data = ManifestObject.tryOf(declared, path);
		if (data == null)
			throw new UsageError('$path "shaderVariants" must be a table keyed by shader module');
		for (module in data.keys()) {
			var context = '$path shaderVariants.$module',
				value = ManifestObject.tryOf(data.get(module), context);
			if (!Regex.compile("^shaders(\\.[A-Za-z_][A-Za-z0-9_]*)+$").unwrap().isMatch(module) || value == null)
				throw new UsageError('$path invalid shaderVariants module "$module"');
			var variants:Map<String, Array<String>> = [];
			for (name in value.keys()) {
				if (!Regex.compile("^[A-Za-z][A-Za-z0-9_]*$").unwrap().isMatch(name) || value.get(name) == null)
					throw new UsageError('$context invalid variant "$name"');
				var defines = try value.stringArray(name, []) catch (error:InternalError) {
					throw new UsageError(error.message);
				};
				for (define in defines)
					if (!Regex.compile("^[A-Za-z_][A-Za-z0-9_]*$").unwrap().isMatch(define))
						throw new UsageError('$context invalid shader define "$define"');
				variants.set(name, defines);
			}
			if (!variants.iterator().hasNext())
				throw new UsageError('$path shaderVariants.$module must declare a variant');
			result.set(module, variants);
		}
		return result;
	}

	/** `ffi.interfaces`: each a path, loaded on every platform, or `{ path, platforms }`. */
	static function ffiInterfaces(ffiData:ManifestObject, path:String):Array<FfiInterfaceEntry> {
		var value = ffiData.get("interfaces");
		if (value == null)
			return [];
		var items = value.asList();
		if (items == null)
			throw new InternalError('$path "ffi.interfaces" must be an array');
		var result:Array<FfiInterfaceEntry> = [];
		for (item in items) {
			var file = item.asText();
			if (file != null) {
				result.push({path: file, platforms: []});
				continue;
			}
			var entryPath = '$path "ffi.interfaces" entry',
				entry = ManifestObject.tryOf(item, entryPath);
			if (entry == null)
				throw new InternalError('$path "ffi.interfaces" entries must be paths or objects with "path" and "platforms"');
			var platforms = entry.stringArray("platforms", []);
			for (platform in platforms)
				if (!AppManifest.PLATFORMS.contains(platform))
					throw new UsageError('$entryPath has an unknown platform "$platform"');
			result.push({
				path: entry.requiredString("path"),
				platforms: platforms
			});
		}
		return result;
	}

	/** `[[ffi.audit]]`: declarative cross-target C ABI audit recipes synced by `haxeon ffi sync`. */
	static function ffiAudits(ffiData:ManifestObject, path:String):Array<FfiAuditManifest> {
		var entries = ffiData.optionalArray("audit");
		if (entries == null)
			return [];
		var result:Array<FfiAuditManifest> = [];
		var seenOutputs = new Map<String, Bool>();
		for (index in 0...entries.length) {
			var context = '$path ffi.audit[$index]';
			var table = ManifestObject.tryOf(entries[index], context);
			if (table == null)
				throw new UsageError('$context must be a table');
			for (key in table.keys())
				if (key != "header" && key != "output" && key != "library" && key != "interface"
					&& key != "profile" && key != "targets" && key != "includes" && key != "excludeHeaders"
					&& key != "depends" && key != "dependencyHxi" && key != "sourceLabel" && key != "defines")
					throw new UsageError('$context has unknown setting "$key" (known: header, output, library, '
						+ 'interface, profile, targets, includes, excludeHeaders, depends, dependencyHxi, sourceLabel, defines)');
			var header = try table.requiredString("header") catch (error:InternalError) {
				throw new UsageError(error.message);
			};
			var output = try table.requiredString("output") catch (error:InternalError) {
				throw new UsageError(error.message);
			};
			var normalizedOutput = Paths.normalize(output);
			if (seenOutputs.exists(normalizedOutput))
				throw new UsageError('$context duplicates output "$output"');
			seenOutputs.set(normalizedOutput, true);
			var library = try table.optionalNullableString("library") catch (error:InternalError) {
				throw new UsageError(error.message);
			};
			var interfaceName = try table.optionalNullableString("interface") catch (error:InternalError) {
				throw new UsageError(error.message);
			};
			var profile = try table.optionalString("profile", "portable") catch (error:InternalError) {
				throw new UsageError(error.message);
			};
			if (FfiAuditManifest.PROFILES.indexOf(profile) < 0)
				throw new UsageError('$context "profile" must be one of '
					+ [for (p in FfiAuditManifest.PROFILES) '"$p"'].join(", ") + ', not "$profile"');
			var targets:Null<Array<String>> = table.has("targets") ? (try table.stringArray("targets", [])
				catch (error:InternalError) {
					throw new UsageError(error.message);
				}) : null;
			if (targets != null && targets.length < 2)
				throw new UsageError('$context "targets" must contain at least 2 target triples');
			var includes = try table.stringArray("includes", []) catch (error:InternalError) {
				throw new UsageError(error.message);
			};
			var excludeHeaders = try table.stringArray("excludeHeaders", []) catch (error:InternalError) {
				throw new UsageError(error.message);
			};
			var depends = try table.stringArray("depends", []) catch (error:InternalError) {
				throw new UsageError(error.message);
			};
			var dependencyHxi = try table.stringArray("dependencyHxi", []) catch (error:InternalError) {
				throw new UsageError(error.message);
			};
			var sourceLabel = try table.optionalNullableString("sourceLabel") catch (error:InternalError) {
				throw new UsageError(error.message);
			};
			var defines = try table.stringArray("defines", []) catch (error:InternalError) {
				throw new UsageError(error.message);
			};
			result.push(new FfiAuditManifest(header, output, library, interfaceName, profile, targets, includes,
				excludeHeaders, depends, dependencyHxi, sourceLabel, defines));
		}
		return result;
	}
}

/** What a package's function-typed parameters may do without a mark (`closureParameters`, ADR 0015). */
enum abstract ClosureParameters(String) to String {
	/** Each may be kept past the call unless the package says otherwise: no `@:escaping` is needed. The default. */
	var Escaping = "escaping";

	/** Each is borrowed for the call unless marked `@:escaping`, and a body that keeps one is an error (E1034). */
	var Borrowed = "borrowed";

	/** The value a manifest spells `text`, or null. */
	public static function parse(text:String):Null<ClosureParameters>
		return switch text {
			case "escaping": Escaping;
			case "borrowed": Borrowed;
			default: null;
		};
}
