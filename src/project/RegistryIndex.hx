package project;

import compiler.core.InternalError;
import compiler.core.UsageError;
import haxe.Json;
import haxe.io.Path;
import project.PackageManifest.NativeManifest;
import sys.FileSystem;
import sys.io.File;

/** Immutable release metadata used by the registry source adapter. */
@:nullSafety(Strict)
class RegistryVersion {
	public final version:String;

	/** The release's checksum, which its unpacked directory's marker must hold; null for a live release. */
	public final checksum:Null<String>;

	public final yanked:Bool;
	public final compatibility:PackageCompatibility;

	/**
	 * The directory a live release resolves from, as it is (`path` in the index, absolute or relative to it): a checkout's haxeon
	 * registry lists each of its packages so (docs/design/SDK_LAYOUT.md). Null for a release unpacked below the index.
	 */
	public final path:Null<String>;

	public function new(version:String, checksum:Null<String>, yanked:Bool, compatibility:PackageCompatibility,
			?path:String) {
		this.version = version;
		this.checksum = checksum;
		this.yanked = yanked;
		this.compatibility = compatibility;
		this.path = path;
	}
}

/** A package of a registry, as a published package's dependency names it. */
typedef RegistryPackage = {
	final name:String;
	final version:String;
}

/** A registry release that is not in the index: a range nothing matches, or a locked version an upgrade removed. */
@:nullSafety(Strict)
class MissingRelease extends InternalError {}

@:nullSafety(Strict)
class RegistryIndex {
	public final packages:Map<String, Array<RegistryVersion>>;

	public function new(packages:Map<String, Array<RegistryVersion>>) {
		this.packages = packages;
	}

	/** The index of the registry in `directory` (its `index.json`), or null when it has none. */
	public static function load(directory:String):Null<RegistryIndex> {
		var path = Path.join([directory, "index.json"]);
		return FileSystem.exists(path) ? parse(path, File.getContent(path)) : null;
	}

	/** The live release of `name` (`RegistryVersion.path`), or null when its releases are unpacked ones. */
	public function live(name:String):Null<RegistryVersion> {
		var candidates = packages.get(name);
		if (candidates != null)
			for (candidate in candidates)
				if (candidate.path != null)
					return candidate;
		return null;
	}

	/** The packages the index resolves live, by their directory: what path dependencies on them are published as. */
	public function liveDirectories():Map<String, RegistryPackage> {
		var directories:Map<String, RegistryPackage> = [];
		for (name => candidates in packages)
			for (candidate in candidates) {
				var path = candidate.path;
				if (path != null)
					directories.set(FileSystem.exists(path)
						? Path.normalize(FileSystem.fullPath(path)) : path,
						{name: name, version: candidate.version});
			}
		return directories;
	}

	/** The highest release of `name` that is not yanked, which `haxeon add` writes a range from. */
	public function latest(name:String):RegistryVersion {
		var candidates = packages.get(name);
		if (candidates == null)
			throw new UsageError('The registry has no package "$name"');
		var best:Null<RegistryVersion> = null;
		for (candidate in candidates)
			if (!candidate.yanked && (best == null || compareVersions(candidate.version, best.version) > 0))
				best = candidate;
		if (best == null)
			throw new UsageError('Every release of "$name" in the registry is yanked');
		return best;
	}

	public function resolve(name:String, range:String):RegistryVersion {
		var candidates = packages.get(name);
		if (candidates == null)
			throw new InternalError('Registry has no package "$name"');
		var exact = isExactVersion(range), sorted = candidates.copy();
		sorted.sort((left, right) -> compareVersions(right.version, left.version));
		for (candidate in sorted)
			if (PackageCompatibility.satisfiesVersionRange(range, candidate.version) && (exact || !candidate.yanked))
				return candidate;
		throw new MissingRelease('Registry has no non-yanked release of "$name" matching "$range"');
	}

	public static function parse(path:String, content:String):RegistryIndex {
		var raw:Dynamic;
		try {
			raw = Json.parse(content);
		} catch (error:Dynamic) {
			throw new InternalError('Could not parse registry index $path: ${Std.string(error)}');
		}
		if (!Reflect.isObject(raw) || (raw is Array))
			throw new InternalError('$path must contain a JSON object');
		var rawPackages:Dynamic = Reflect.field(raw, "packages");
		if (!Reflect.isObject(rawPackages) || (rawPackages is Array))
			throw new InternalError('$path "packages" must be an object');
		var packages:Map<String, Array<RegistryVersion>> = new Map();
		for (name in Reflect.fields(rawPackages)) {
			var packageData:Dynamic = Reflect.field(rawPackages, name),
				rawVersions:Dynamic = Reflect.field(packageData, "versions");
			if (!Reflect.isObject(packageData) || (packageData is Array) || !(rawVersions is Array))
				throw new InternalError('$path package "$name" requires a versions array');
			var versions:Array<RegistryVersion> = [];
			for (rawVersion in (cast rawVersions:Array<Dynamic>)) {
				if (!Reflect.isObject(rawVersion) || (rawVersion is Array))
					throw new InternalError('$path package "$name" contains an invalid release');
				var version = requiredString(rawVersion, "version", path),
					livePath = optionalString(rawVersion, "path", '$path package "$name" release "$version"'),
					checksum = livePath == null ? requiredString(rawVersion, "checksum", path) : null,
					yankedValue:Dynamic = Reflect.field(rawVersion, "yanked"),
					yanked = yankedValue == null ? false : castBool(yankedValue),
					compatibilityRaw:Dynamic = {
						haxeon: Reflect.field(rawVersion, "haxeon"),
						targets: Reflect.field(rawVersion, "targets"),
						runtimeAbi: Reflect.field(rawVersion, "runtimeAbi")
					};
				versions.push(new RegistryVersion(version, checksum, yanked,
					PackageCompatibility.parse(compatibilityRaw, '$path package "$name" release "$version"'),
					livePath == null ? null : Path.normalize(Path.isAbsolute(livePath) ? livePath : Path.join([
						Path.directory(path),
						livePath
					]))));
			}
			packages.set(name, versions);
		}
		return new RegistryIndex(packages);
	}

	/** Append a release to a local registry index without replacing existing versions. */
	public static function appendRelease(path:String, name:String, version:String, checksum:String,
			compatibility:PackageCompatibility,
			native:Null<NativeManifest>):Void {
		var raw:Dynamic;
		if (FileSystem.exists(path)) {
			try {
				raw = Json.parse(File.getContent(path));
			} catch (error:Dynamic) {
				throw new InternalError('Could not parse registry index $path: ${Std.string(error)}');
			}
		} else {
			raw = {version: 1, packages: {}};
		}
		var rawPackages:Dynamic = Reflect.field(raw, "packages");
		if (!Reflect.isObject(rawPackages) || (rawPackages is Array))
			throw new InternalError('$path "packages" must be an object');
		var packageData:Dynamic = Reflect.field(rawPackages, name);
		if (packageData == null) {
			packageData = {versions: []};
			Reflect.setField(rawPackages, name, packageData);
		}
		var rawVersions:Dynamic = Reflect.field(packageData, "versions");
		if (!(rawVersions is Array))
			throw new InternalError('$path package "$name" requires a versions array');
		for (existing in (cast rawVersions:Array<Dynamic>))
			if (Reflect.field(existing, "version") == version)
				throw new InternalError('Registry release "$name@$version" is already published');
		var release:Dynamic = {version: version, checksum: checksum, yanked: false};
		if (compatibility.haxeon != null)
			Reflect.setField(release, "haxeon", compatibility.haxeon);
		if (compatibility.targets.length > 0)
			Reflect.setField(release, "targets", compatibility.targets);
		if (compatibility.runtimeAbi != null)
			Reflect.setField(release, "runtimeAbi", compatibility.runtimeAbi);
		if (native != null)
			Reflect.setField(release, "native", nativeMetadata(native));
		(cast rawVersions:Array<Dynamic>).push(release);
		var names = Reflect.fields(rawPackages);
		names.sort(Reflect.compare);
		for (packageName in names) {
			var versions:Null<Array<Dynamic>> = Reflect.field(Reflect.field(rawPackages, packageName), "versions");
			if (versions == null)
				continue;
			versions.sort((left, right) -> compareVersions(cast Reflect.field(left, "version"),
				cast Reflect.field(right, "version")));
		}
		var directory = Path.directory(path);
		if (directory != "" && directory != "." && !FileSystem.exists(directory))
			FileSystem.createDirectory(directory);
		File.saveContent(path, Json.stringify(raw, null, "\t") + "\n");
	}

	static function nativeMetadata(native:NativeManifest):Dynamic {
		var value:Dynamic = {targets: native.supportedTargets};
		if (native.sources.length > 0)
			Reflect.setField(value, "provider", "sources");
		if (native.cmake != null) {
			var cmake:Dynamic = {source: native.cmake.source, target: native.cmake.target};
			if (native.cmake.library != null)
				Reflect.setField(cmake, "library", native.cmake.library);
			else if (native.cmake.libraries.length > 0)
				Reflect.setField(cmake, "libraries", native.cmake.libraries);
			Reflect.setField(value, "cmake", cmake);
		}
		return value;
	}

	public static function isExactVersion(value:String):Bool
		return !StringTools.startsWith(value, "<") && !StringTools.startsWith(value, ">")
			&& !StringTools.startsWith(value, "^")
			&& !StringTools.startsWith(value, "~") && value.indexOf(",") < 0 && value.indexOf(" ") < 0;

	public static function compareVersions(left:String, right:String):Int {
		var a = versionParts(left), b = versionParts(right);
		for (index in 0...3)
			if (a[index] != b[index])
				return a[index] < b[index] ? -1 : 1;
		return 0;
	}

	static function versionParts(value:String):Array<Int> {
		var fields = value.split("."), result = [0, 0, 0];
		for (index in 0...3) {
			if (index >= fields.length)
				continue;
			var parsed = Std.parseInt(fields[index]);
			if (parsed == null)
				throw new InternalError('Invalid registry version "$value"');
			result[index] = parsed;
		}
		return result;
	}

	static function requiredString(raw:Dynamic, field:String, path:String):String {
		var value:Dynamic = Reflect.field(raw, field);
		if (!(value is String) || (cast value:String).length == 0)
			throw new InternalError('$path requires a non-empty "$field" string');
		return cast value;
	}

	/** `raw`'s `field`, a string when it is present; `owner` names `raw` in the error for another value. */
	static function optionalString(raw:Dynamic, field:String, owner:String):Null<String> {
		var value:Dynamic = Reflect.field(raw, field);
		if (value != null && !(value is String))
			throw new InternalError('$owner has a "$field" that is not a string');
		return value;
	}

	static function castBool(value:Dynamic):Bool {
		if (!(value is Bool))
			throw new InternalError("Registry yanked metadata must be boolean");
		return cast value;
	}
}
