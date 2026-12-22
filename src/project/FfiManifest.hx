package project;

import compiler.core.InternalError;
import haxe.io.Path;
import project.ManifestSchema.ManifestObject;
import sys.FileSystem;
import sys.io.File;

/** A source-controlled recipe for one C or C++ header import. */
class FfiImportManifest {
	public final version:Int;
	public final name:String;
	public final language:String;

	/** C++ dispatch profile: default preserves legacy flags, direct forbids adapters, virtual opts into vtable dispatch. */
	public final profile:String;

	public final header:String;
	public final target:Null<String>;
	public final standard:String;
	public final clang:String;
	public final includes:Array<String>;
	public final defines:Array<String>;
	public final compileCommands:Null<String>;
	public final library:Null<String>;
	public final interfaceName:Null<String>;
	public final dependencies:Array<String>;
	public final excludedHeaders:Array<String>;
	public final sourceLabel:Null<String>;
	public final cxxSelections:Array<String>;
	public final trivialValues:Bool;
	public final lifetimes:Bool;
	public final virtualDispatch:Bool;
	public final cxxThunks:Bool;

	/** Maps an owned C++ factory function to its explicit free-function release function. */
	public final cxxOwnership:Map<String, String>;

	public final projection:Bool;

	function new(version:Int, name:String, language:String, profile:String, header:String, target:Null<String>,
			standard:String, clang:String,
			includes:Array<String>, defines:Array<String>, compileCommands:Null<String>, library:Null<String>,
			interfaceName:Null<String>,
			dependencies:Array<String>, excludedHeaders:Array<String>, sourceLabel:Null<String>,
			cxxSelections:Array<String>, trivialValues:Bool,
			lifetimes:Bool, virtualDispatch:Bool, cxxThunks:Bool, cxxOwnership:Map<String, String>, projection:Bool) {
		this.version = version;
		this.name = name;
		this.language = language;
		this.profile = profile;
		this.header = header;
		this.target = target;
		this.standard = standard;
		this.clang = clang;
		this.includes = includes.copy();
		this.defines = defines.copy();
		this.compileCommands = compileCommands;
		this.library = library;
		this.interfaceName = interfaceName;
		this.dependencies = dependencies.copy();
		this.excludedHeaders = excludedHeaders.copy();
		this.sourceLabel = sourceLabel;
		this.cxxSelections = cxxSelections.copy();
		this.trivialValues = trivialValues;
		this.lifetimes = lifetimes;
		this.virtualDispatch = virtualDispatch;
		this.cxxThunks = cxxThunks;
		this.cxxOwnership = cxxOwnership;
		this.projection = projection;
	}

	public static function parse(path:String, content:String):FfiImportManifest {
		var raw = ManifestObject.parseJson(content, path, "FFI manifest");
		var version = raw.requireVersion(1, 1);
		var name = raw.requiredString("name"),
			language = raw.nullableString("language") ?? "c",
			profile = raw.nullableString("profile") ?? "default",
			header = raw.requiredString("header"),
			target = raw.nullableString("target"),
			standard = raw.nullableString("std") ?? (language == "c++" ? "c++20" : "c11"),
			clang = raw.nullableString("clang") ?? (language == "c++" ? "clang++" : "clang"),
			includes = raw.stringArray("includes", []),
			defines = raw.stringArray("defines", []),
			compileCommands = raw.nullableString("compileCommands"),
			library = raw.nullableString("library"),
			interfaceName = raw.nullableString("interface"),
			dependencies = raw.stringArray("depends", []),
			excludedHeaders = raw.stringArray("excludeHeaders", []),
			sourceLabel = raw.nullableString("sourceLabel"),
			cxxSelections = raw.stringArray("select", []),
			trivialValues = raw.optionalBool("cxxTrivialValues", false),
			lifetimes = raw.optionalBool("cxxLifetimes", false),
			virtualDispatch = raw.optionalBool("cxxVirtual", false),
			cxxThunks = raw.optionalBool("cxxThunks", false),
			cxxOwnership = stringMap(raw, "cxxOwnership"),
			projection = raw.optionalBool("projection", false);
		if (language != "c" && language != "c++")
			throw new InternalError('$path has unsupported FFI language "$language"');
		if (profile != "default" && profile != "direct" && profile != "virtual")
			throw new InternalError('$path has unsupported C++ FFI profile "$profile"');
		ManifestSchema.validatePathSegment(name, '$path FFI artifact name');
		if (language != "c++"
			&& (profile != "default" || cxxSelections.length != 0 || trivialValues || lifetimes || virtualDispatch
			|| cxxThunks
			|| cxxOwnership.keys().hasNext()))
			throw new InternalError('$path uses C++ options but language is "$language"');
		if (profile == "direct" && (virtualDispatch || cxxThunks))
			throw new InternalError('$path C++ profile "direct" cannot enable "cxxVirtual" or "cxxThunks"');
		if (projection && library == null)
			throw new InternalError('$path enables "projection" but has no "library"');
		if (cxxThunks && library == null)
			throw new InternalError('$path enables "cxxThunks" but has no "library"');
		return new FfiImportManifest(version, name, language, profile, header, target, standard, clang, includes,
			defines, compileCommands, library,
			interfaceName, dependencies, excludedHeaders, sourceLabel, cxxSelections, trivialValues, lifetimes,
			virtualDispatch, cxxThunks, cxxOwnership,
			projection);
	}

	public static function resolve(path:String, packageRoot:String):ResolvedFfiImport {
		var absoluteManifest = FileSystem.fullPath(path),
			config = parse(absoluteManifest, File.getContent(absoluteManifest)),
			base = Path.directory(absoluteManifest);
		return new ResolvedFfiImport(absoluteManifest, packageRoot, config,
			resolveFile(base, config.header, absoluteManifest, "header"),
			resolveDirectories(base, config.includes, absoluteManifest),
			config.compileCommands == null ? null : resolveFile(base, config.compileCommands, absoluteManifest,
			"compile commands"),
			resolveFiles(base, config.excludedHeaders, absoluteManifest, "excluded header"));
	}

	static function resolveFile(base:String, value:String, manifestPath:String, kind:String):String {
		var path = Path.normalize(Path.isAbsolute(value) ? value : Path.join([base, value]));
		if (!FileSystem.exists(path) || FileSystem.isDirectory(path))
			throw new InternalError(MissingPath.describe('$manifestPath $kind', path));
		return FileSystem.fullPath(path);
	}

	static function resolveDirectories(base:String, values:Array<String>, manifestPath:String):Array<String> {
		var result:Array<String> = [];
		for (value in values) {
			var path = Path.normalize(Path.isAbsolute(value) ? value : Path.join([base, value]));
			if (!FileSystem.exists(path) || !FileSystem.isDirectory(path))
				throw new InternalError(MissingPath.describe('$manifestPath include directory', path));
			result.push(FileSystem.fullPath(path));
		}
		result.sort(Reflect.compare);
		return result;
	}

	static function resolveFiles(base:String, values:Array<String>, manifestPath:String, kind:String):Array<String> {
		var result:Array<String> = [];
		for (value in values)
			result.push(resolveFile(base, value, manifestPath, kind));
		result.sort(Reflect.compare);
		return result;
	}

	static function stringMap(raw:ManifestObject, field:String):Map<String, String> {
		var result:Map<String, String> = [], declared:Dynamic = raw.rawField(field);
		if (declared == null)
			return result;
		var value = ManifestObject.tryOf(declared, raw.context);
		if (value == null)
			throw new InternalError('${raw.context} "$field" must be an object mapping C++ declarations to release functions');
		for (key in value.keys()) {
			var release:Dynamic = value.rawField(key);
			if (key.length == 0 || !(release is String) || (cast release:String).length == 0)
				throw new InternalError('${raw.context} "$field" must map non-empty declaration names to non-empty release function names');
			result.set(key, cast release);
		}
		return result;
	}
}

/** FFI manifest paths resolved against the owning package. */
class ResolvedFfiImport {
	/** The interface this import generates: the manifest's `interface`, else the importer's default for the header. */
	public function interfaceName():String
		return config.interfaceName ?? compiler.ffi.hxi.HxiModel.HxiInterface.defaultName(header);

	public final manifestPath:String;
	public final packageRoot:String;
	public final config:FfiImportManifest;
	public final header:String;
	public final includes:Array<String>;
	public final compileCommands:Null<String>;
	public final excludedHeaders:Array<String>;

	public function new(manifestPath:String, packageRoot:String, config:FfiImportManifest, header:String,
			includes:Array<String>,
			compileCommands:Null<String>, excludedHeaders:Array<String>) {
		this.manifestPath = manifestPath;
		this.packageRoot = packageRoot;
		this.config = config;
		this.header = header;
		this.includes = includes.copy();
		this.compileCommands = compileCommands;
		this.excludedHeaders = excludedHeaders.copy();
	}

	public function inputs():Array<String> {
		var result = [manifestPath, header].concat(includes).concat(excludedHeaders);
		if (compileCommands != null)
			result.push(compileCommands);
		result.sort(Reflect.compare);
		return result;
	}
}

/** One `[[ffi.audit]]` entry with paths resolved against its owning package root. */
class ResolvedFfiAudit {
	public final packageName:String;
	public final packageRoot:String;
	public final manifestPath:String;
	public final config:project.PackageManifest.FfiAuditManifest;
	public final header:String;
	public final output:String;
	public final includes:Array<String>;
	public final excludeHeaders:Array<String>;
	public final dependencyHxi:Array<String>;
	public final sourceLabel:String;

	public function new(packageName:String, packageRoot:String, manifestPath:String,
			config:project.PackageManifest.FfiAuditManifest, header:String, output:String, includes:Array<String>,
			excludeHeaders:Array<String>, dependencyHxi:Array<String>, sourceLabel:String) {
		this.packageName = packageName;
		this.packageRoot = packageRoot;
		this.manifestPath = manifestPath;
		this.config = config;
		this.header = header;
		this.output = output;
		this.includes = includes.copy();
		this.excludeHeaders = excludeHeaders.copy();
		this.dependencyHxi = dependencyHxi.copy();
		this.sourceLabel = sourceLabel;
	}

	/** The HXI interface name this audit produces: explicit `interface`, else the importer's default for the header. */
	public function interfaceName():String
		return config.interfaceName ?? compiler.ffi.hxi.HxiModel.HxiInterface.defaultName(header);

	/** Resolves paths against `packageRoot` without requiring generated outputs or dependencies to exist yet. */
	public static function resolve(packageName:String, packageRoot:String, manifestPath:String,
			config:project.PackageManifest.FfiAuditManifest):ResolvedFfiAudit {
		var root = Path.normalize(FileSystem.exists(packageRoot) ? FileSystem.fullPath(packageRoot) : packageRoot);
		function resolvePath(value:String):String {
			var joined = Path.normalize(Path.isAbsolute(value) ? value : Path.join([root, value]));
			return FileSystem.exists(joined) ? Path.normalize(FileSystem.fullPath(joined)) : joined;
		}
		return new ResolvedFfiAudit(packageName, root, manifestPath, config, resolvePath(config.header),
			resolvePath(config.output), [for (dir in config.includes) resolvePath(dir)],
			[for (excluded in config.excludeHeaders) resolvePath(excluded)],
			[for (dep in config.dependencyHxi) resolvePath(dep)], config.sourceLabel ?? config.header);
	}
}
