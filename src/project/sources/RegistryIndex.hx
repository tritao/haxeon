package project.sources;

import compiler.core.DynamicJson;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.UsageError;
import platform.HostFiles;
import project.ManifestSchema.ManifestObject;
import project.PackageCompatibility;
import project.PackageManifest.NativeManifest;
import runtime.DynamicAccess;
import runtime.NumberText;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;

/** Immutable release metadata used by the registry source adapter. */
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
class MissingRelease extends InternalError {}

class RegistryIndex {
	public final packages:Map<String, Array<RegistryVersion>>;

	public function new(packages:Map<String, Array<RegistryVersion>>) {
		this.packages = packages;
	}

	/** The index of the registry in `directory` (its `index.json`), or null when it has none. */
	public static function load(directory:String):Null<RegistryIndex> {
		var path = Paths.join([directory, "index.json"]);
		return HostFiles.exists(path) ? parse(path, HostFiles.readText(path)) : null;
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
					directories.set(HostFiles.exists(path)
						? Paths.normalize(HostFiles.fullPath(path)) : path,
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
		var rawPackages = ManifestObject.parseJson(content, path, "registry index").requiredObject("packages");
		var packages:Map<String, Array<RegistryVersion>> = new Map();
		for (name in rawPackages.keys()) {
			var packageData = ManifestObject.tryOf(rawPackages.get(name), path),
				rawVersions = packageData == null ? null : packageData.get("versions")?.asList();
			if (rawVersions == null)
				throw new InternalError('$path package "$name" requires a versions array');
			var versions:Array<RegistryVersion> = [];
			for (rawVersion in rawVersions) {
				var release = ManifestObject.tryOf(rawVersion, path);
				if (release == null)
					throw new InternalError('$path package "$name" contains an invalid release');
				var version = release.requiredString("version"),
					releasePath = '$path package "$name" release "$version"',
					livePath = release.within(releasePath).nullableString("path"),
					checksum = livePath == null ? release.requiredString("checksum") : null,
					yankedValue = release.get("yanked"),
					yanked = yankedValue == null ? false : castBool(yankedValue),
					compatibilityRaw = JsonValue.Object(JsonObject.of([
						for (field in ["haxeon", "targets", "runtimeAbi"])
							new JsonField(field, release.get(field) ?? JsonValue.Null)
					]));
				versions.push(new RegistryVersion(version, checksum, yanked,
					PackageCompatibility.parse(compatibilityRaw, releasePath),
					livePath == null ? null : Paths.normalize(Paths.isAbsolute(livePath) ? livePath : Paths.join([
						Paths.directory(path),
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
		if (HostFiles.exists(path)) {
			try {
				raw = DynamicJson.parse(HostFiles.readText(path));
			} catch (error:Exception) {
				throw new InternalError('Could not parse registry index $path: ${error}');
			}
		} else {
			raw = {version: 1, packages: {}};
		}
		var rawPackages:Dynamic = DynamicAccess.field(raw, "packages");
		if (rawPackages == null || !DynamicAccess.isObject(rawPackages) || (rawPackages is Array)
			|| (rawPackages is String))
			throw new InternalError('$path "packages" must be an object');
		var packageData:Dynamic = DynamicAccess.field(rawPackages, name);
		if (packageData == null) {
			packageData = {versions: []};
			DynamicAccess.setField(rawPackages, name, packageData);
		}
		var rawVersions:Dynamic = DynamicAccess.field(packageData, "versions");
		if (!(rawVersions is Array))
			throw new InternalError('$path package "$name" requires a versions array');
		for (existing in (cast rawVersions:Array<Dynamic>))
			if (DynamicAccess.field(existing, "version") == version)
				throw new InternalError('Registry release "$name@$version" is already published');
		var release:Dynamic = {version: version, checksum: checksum, yanked: false};
		if (compatibility.haxeon != null)
			DynamicAccess.setField(release, "haxeon", compatibility.haxeon);
		if (compatibility.targets.length > 0)
			DynamicAccess.setField(release, "targets", compatibility.targets);
		if (compatibility.runtimeAbi != null)
			DynamicAccess.setField(release, "runtimeAbi", compatibility.runtimeAbi);
		if (native != null)
			DynamicAccess.setField(release, "native", nativeMetadata(native));
		(cast rawVersions:Array<Dynamic>).push(release);
		var names = DynamicAccess.fields(rawPackages);
		std.Comparison.sort(names);
		for (packageName in names) {
			var versions:Null<Array<Dynamic>> = DynamicAccess.field(DynamicAccess.field(rawPackages, packageName),
				"versions");
			if (versions == null)
				continue;
			versions.sort((left, right) -> compareVersions(cast DynamicAccess.field(left, "version"),
				cast DynamicAccess.field(right, "version")));
		}
		var directory = Paths.directory(path);
		if (directory != "" && directory != "." && !HostFiles.exists(directory))
			HostFiles.createDirectory(directory);
		HostFiles.writeText(path, DynamicJson.stringify(raw, "\t") + "\n");
	}

	static function nativeMetadata(native:NativeManifest):Dynamic {
		var value:Dynamic = {targets: native.supportedTargets};
		if (native.sources.length > 0)
			DynamicAccess.setField(value, "provider", "sources");
		if (native.cmake != null) {
			var cmake:Dynamic = {source: native.cmake.source, target: native.cmake.target};
			if (native.cmake.library != null)
				DynamicAccess.setField(cmake, "library", native.cmake.library);
			else if (native.cmake.libraries.length > 0)
				DynamicAccess.setField(cmake, "libraries", native.cmake.libraries);
			DynamicAccess.setField(value, "cmake", cmake);
		}
		if (native.cargo != null) {
			var cargo:Dynamic = {manifest: native.cargo.manifest, library: native.cargo.library};
			if (native.cargo.cratePackage != null)
				DynamicAccess.setField(cargo, "package", native.cargo.cratePackage);
			if (native.cargo.features.length > 0)
				DynamicAccess.setField(cargo, "features", native.cargo.features);
			DynamicAccess.setField(value, "cargo", cargo);
		}
		if (native.hxon != null) {
			var hxon:Dynamic = {file: native.hxon.file, target: native.hxon.target};
			if (native.hxon.library != null)
				DynamicAccess.setField(hxon, "library", native.hxon.library);
			else if (native.hxon.libraries.length > 0)
				DynamicAccess.setField(hxon, "libraries", native.hxon.libraries);
			DynamicAccess.setField(value, "hxon", hxon);
		}
		return value;
	}

	public static function isExactVersion(value:String):Bool
		return !value.startsWith("<") && !value.startsWith(">")
			&& !value.startsWith("^")
			&& !value.startsWith("~") && !value.contains(",") && !value.contains(" ");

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
			var parsed = NumberText.parseIntPrefix(fields[index]);
			if (parsed == null)
				throw new InternalError('Invalid registry version "$value"');
			result[index] = parsed;
		}
		return result;
	}

	static function castBool(value:JsonValue):Bool {
		var flag = value.asBool();
		if (flag == null)
			throw new InternalError("Registry yanked metadata must be boolean");
		return flag;
	}
}
