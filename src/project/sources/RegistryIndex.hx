package project.sources;

import compiler.core.InternalError;
import compiler.core.JsonText;
import compiler.core.JsonValues;
import compiler.core.Paths;
import compiler.core.UsageError;
import platform.HostFiles;
import project.ManifestSchema.ManifestObject;
import project.PackageCompatibility;
import project.PackageManifest.NativeManifest;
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
		var raw:JsonValue;
		if (HostFiles.exists(path)) {
			try {
				raw = JsonValues.parse(HostFiles.readText(path));
			} catch (error:Exception) {
				throw new InternalError('Could not parse registry index $path: ${error}');
			}
		} else {
			raw = object([field("version", JsonValue.Integer(1)), field("packages", object([]))]);
		}
		var root = raw.asObject(), rawPackages = root?.object("packages");
		if (root == null || rawPackages == null)
			throw new InternalError('$path "packages" must be an object');
		var packageData = JsonValues.present(rawPackages.field(name))
			?? object([field("versions", JsonValue.List([]))]),
			rawVersions = packageData.field("versions")?.asList(),
			packageFields = packageData.asObject();
		if (packageFields == null || rawVersions == null)
			throw new InternalError('$path package "$name" requires a versions array');
		for (existing in rawVersions)
			if (existing.field("version")?.asText() == version)
				throw new InternalError('Registry release "$name@$version" is already published');
		var release = [
			field("version", JsonValue.Text(version)),
			field("checksum", JsonValue.Text(checksum)),
			field("yanked", JsonValue.Bool(false))
		];
		var haxeon = compatibility.haxeon, runtimeAbi = compatibility.runtimeAbi;
		if (haxeon != null)
			release.push(field("haxeon", JsonValue.Text(haxeon)));
		if (compatibility.targets.length > 0)
			release.push(field("targets", JsonValues.strings(compatibility.targets)));
		if (runtimeAbi != null)
			release.push(field("runtimeAbi", JsonValue.Text(runtimeAbi)));
		if (native != null)
			release.push(field("native", nativeMetadata(native)));
		rawVersions.push(object(release));
		var packages = JsonValues.with(rawPackages, name, packageData);
		for (entry in packages)
			entry.value.field("versions")?.asList()?.sort((left,
				right) -> compareVersions(releaseVersion(left), releaseVersion(right)));
		var directory = Paths.directory(path);
		if (directory != "" && directory != "." && !HostFiles.exists(directory))
			HostFiles.createDirectory(directory);
		var out = JsonText.writer("\t");
		JsonText.write(out, JsonValue.Object(JsonValues.with(root, "packages", JsonValue.Object(packages))));
		HostFiles.writeText(path, out.toString() + "\n");
	}

	static function releaseVersion(release:JsonValue):String
		return release.field("version")?.asText() ?? "";

	static function field(name:String, value:JsonValue):JsonField
		return new JsonField(name, value);

	static function object(fields:Array<JsonField>):JsonValue
		return JsonValue.Object(JsonObject.of(fields));

	static function nativeMetadata(native:NativeManifest):JsonValue {
		var value = [field("targets", JsonValues.strings(native.supportedTargets))];
		if (native.sources.length > 0)
			value.push(field("provider", JsonValue.Text("sources")));
		var cmake = native.cmake, cargo = native.cargo, hxon = native.hxon;
		if (cmake != null) {
			var table = [
				field("source", JsonValue.Text(cmake.source)),
				field("target", JsonValue.Text(cmake.target))
			];
			addLibraries(table, cmake.library, cmake.libraries);
			value.push(field("cmake", object(table)));
		}
		if (cargo != null) {
			var table = [
				field("manifest", JsonValue.Text(cargo.manifest)),
				field("library", JsonValue.Text(cargo.library))
			];
			var cratePackage = cargo.cratePackage;
			if (cratePackage != null)
				table.push(field("package", JsonValue.Text(cratePackage)));
			if (cargo.features.length > 0)
				table.push(field("features", JsonValues.strings(cargo.features)));
			value.push(field("cargo", object(table)));
		}
		if (hxon != null) {
			var table = [
				field("file", JsonValue.Text(hxon.file)),
				field("target", JsonValue.Text(hxon.target))
			];
			addLibraries(table, hxon.library, hxon.libraries);
			value.push(field("hxon", object(table)));
		}
		return object(value);
	}

	/** The one `library` a native build names, or else its `libraries` when it lists any. */
	static function addLibraries(table:Array<JsonField>, library:Null<String>, libraries:Array<String>):Void {
		if (library != null)
			table.push(field("library", JsonValue.Text(library)));
		else if (libraries.length > 0)
			table.push(field("libraries", JsonValues.strings(libraries)));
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
