package project.manifest;

import compiler.NullSafetyRule.NullSafetyMode;
import platform.Target;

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
 * Cached `buildDir`, `[defaults]`, `[dependencies]`, `members` and `exclude` from an enclosing `*.workspace.toml`.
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
