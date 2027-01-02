package project;

import compiler.NullSafetyRule.NullSafetyMode;
import compiler.core.InternalError;
import compiler.core.JsonValues;
import compiler.core.Paths;
import compiler.core.TomlDocument;
import compiler.core.UsageError;
import platform.Target;
import project.ManifestSchema.ManifestObject;
import project.manifest.PackageManifestTypes.AppManifest;
import project.manifest.PackageManifestTypes.FfiAuditManifest;
import project.manifest.PackageManifestTypes.FfiInterfaceEntry;
import project.manifest.PackageManifestTypes.FfiManifest;
import project.manifest.PackageManifestTypes.GenerateManifest;
import project.manifest.PackageManifestTypes.InstrumentManifest;
import project.manifest.PackageManifestTypes.LintManifest;
import project.manifest.PackageManifestTypes.NativeCMakeManifest;
import project.manifest.PackageManifestTypes.NativeCargoManifest;
import project.manifest.PackageManifestTypes.NativeHxonManifest;
import project.manifest.PackageManifestTypes.NativeManifest;
import project.manifest.PackageManifestTypes.NativeVariant;
import project.manifest.PackageManifestTypes.PublishManifest;
import project.manifest.PackageManifestTypes.WorkspaceDefaults;
import std.json.JsonObject;
import std.json.JsonValue;
import std.regex.Regex;

/**
 * TOML/JSON decoding, serialization, migration, and section parsers/validators for `PackageManifest`.
 */
class PackageManifestParser {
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

	/**
	 * `decode`, with the manifest's `${workspace}/` paths made relative to its directory, for tools that read a manifest's
	 * fields instead of a `PackageManifest`.
	 */
	public static function decodeResolvedTable(path:String, content:String):JsonObject
		return PackageManifestWorkspace.resolveWorkspacePaths(PackageManifestWorkspace.expandShorthand(decode(path,
			content), path), path, PackageManifestWorkspace.findWorkspaceContext(path));

	/** Whether the manifest table `raw` (`decode`) describes a package: it has a `[package]` section, or its short form `name`. */
	public static function declaresPackage(raw:JsonObject):Bool
		return JsonValues.get(raw, "package") != null || JsonValues.get(raw, "name")?.asText() != null;

	public static function parse(path:String, content:String):PackageManifest {
		var wsContext = PackageManifestWorkspace.findWorkspaceContext(path),
			raw =
				new ManifestObject(PackageManifestWorkspace.resolveWorkspacePaths(PackageManifestWorkspace.expandShorthand(decode(path,
				content), path), path, wsContext), path),
			version = raw.requireVersion(1, 1),
			wsDefaults = wsContext == null ? null : wsContext.defaults;
		var packageTable = parsePackageTable(raw, path),
			packageData = packageTable == null ? null : packageTable.within('$path package'),
			packageName = packageTable == null
				? Paths.withoutDirectory(Paths.directory(path)) : packageTable.requiredString("name"),
			entry = raw.optionalNullableString("entry"),
			sources = raw.stringArray("sources", []),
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
			outputDir = raw.optionalString("outputDir", PackageManifest.defaultOutputDir(path)),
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
					source = PackageManifestWorkspace.resolveDependencySource(dependency, name, path, wsContext),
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
		var native = parseNative(raw, path),
			ffi = parseFfi(raw, path);
		var defaultNullSafety = wsDefaults != null && wsDefaults.nullSafety != null
			? wsDefaults.nullSafety : NullSafetyMode.Strict,
			nullSafety = raw.has("nullSafety") ? parseNullSafety(raw, path) : defaultNullSafety,
			defaultWarningsAsErrors = wsDefaults != null && wsDefaults.warningsAsErrors != null
				? wsDefaults.warningsAsErrors : false,
			warningsAsErrors = raw.has("warningsAsErrors") ? raw.optionalBool("warningsAsErrors", false)
				: defaultWarningsAsErrors;
		return new PackageManifest(version, packageName, entry, sources, sourceRoots, unscopedSourceRoots,
			scopeSourceRoots, rootPackage, workspace, target, defines,
			outputDir, dependencies, native, ffi, compatibility, inlineEnabled,
			nullSafety, [], parseInstrument(raw, path), parseApp(raw, packageName, path),
			packageData == null ? null : packageData.optionalNullableString("version"),
			parsePublish(raw, path), parsePatches(raw, path), parseShaderVariants(raw, path),
			packageData == null ? [] : packageData.stringArray("friends", []),
			packageData != null && parseDocumentation(packageData, path), parseWarnings(raw, path),
			PackageManifestWorkspace.parseClosureParameters(raw, path) ?? wsDefaults?.closureParameters,
			parseLintTable(raw, path, wsDefaults),
			parseGenerators(raw, path), warningsAsErrors, parseNativeVariantChoices(raw, path),
			parseNativeFeatures(raw, path));
	}

	static function parseNative(raw:ManifestObject, path:String):Null<NativeManifest> {
		var nativeData = raw.optionalObject("native");
		if (nativeData == null)
			return null;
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
		var native = new NativeManifest(nativeSources, includeDirs, standard, cmake, supportedTargets, cargo,
			parseNativeVariants(nativeData, path), nativeData.stringArray("features", []), hxon);
		for (name => variant in native.variants)
			for (feature in variant.features)
				if (native.features.indexOf(feature) < 0)
					throw new UsageError('$path native.variants.$name has feature "$feature", which "native.features" does not list');
		return native;
	}

	static function parseFfi(raw:ManifestObject, path:String):Null<FfiManifest> {
		var ffiData = raw.optionalObject("ffi");
		if (ffiData == null)
			return null;
		var imports = ffiData.stringArray("imports", []),
			interfaces = ffiInterfaces(ffiData, path),
			projections = ffiData.stringArray("projections", []),
			audits = ffiAudits(ffiData, path);
		if (imports.length == 0 && interfaces.length == 0 && projections.length == 0 && audits.length == 0)
			throw new InternalError('$path "ffi" requires "imports", "interfaces", "projections", or "audit"');
		return new FfiManifest(imports, interfaces, projections, audits);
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
		var wsContext = PackageManifestWorkspace.findWorkspaceContext(path);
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

	static function parseNullSafety(raw:ManifestObject, path:String):NullSafetyMode {
		var value = raw.get("nullSafety");
		if (value == null)
			return NullSafetyMode.Strict;
		var text = value.asText(),
			mode = text != null && PackageManifest.NULL_SAFETY_VALUES.indexOf(text) >= 0
				? NullSafetyMode.parse(text) : null;
		if (mode == null)
			throw new InternalError('$path "nullSafety" must be one of '
				+ [for (name in PackageManifest.NULL_SAFETY_VALUES) '"$name"'].join(", "));
		return mode;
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
