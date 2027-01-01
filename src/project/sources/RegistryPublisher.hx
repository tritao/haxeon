package project.sources;

import compiler.core.InternalError;
import compiler.core.JsonValues;
import compiler.core.Paths;
import compiler.core.TextDigest;
import platform.HostFiles;
import platform.ProcessRunner;
import project.PackageManifest.PublishManifest;
import project.sources.RegistryIndex.RegistryPackage;
import std.crypto.Sha256;
import std.fs.Files;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;

/**
 * Publishes a package into a registry's directory (`index.json` and `NAME/VERSION/`): `haxeon publish` into the source cache, and
 * `haxeon dev package` into a release's haxeon registry (docs/design/SDK_LAYOUT.md). A published package is immutable and holds
 * what builds: the package's files (those Git tracks, submodules included, when it is in a repository), its `publish.vendor`
 * directories copied in, less its `publish.exclude`; and its manifest as `publishedManifest` writes it.
 */
class RegistryPublisher {
	/**
	 * Publishes the package of `manifestPath` into `registryDirectory` as `name` at `version`. `registryPackages` are the packages its
	 * path dependencies may name, by directory: each is published as a dependency on that package's minor version. Returns the
	 * release's checksum.
	 */
	public static function publish(manifestPath:String, registryDirectory:String, name:String, version:String,
			registryPackages:Map<String, RegistryPackage>):String {
		if (!isExactVersion(version))
			throw new InternalError('Registry publication requires an exact SemVer version, got "$version"');
		var absoluteManifest = Paths.normalize(Paths.isAbsolute(manifestPath) ? manifestPath : Paths.join([
			Files.workingDirectory().toString(),
			manifestPath
		]));
		if (!HostFiles.exists(absoluteManifest))
			throw new InternalError('Project file not found: $absoluteManifest');
		var packageRoot = Paths.directory(absoluteManifest),
			manifest = PackageManifest.parse(absoluteManifest, HostFiles.readText(absoluteManifest)),
			destination = Paths.join([registryDirectory, name, version]);
		if (!manifest.publish.enabled)
			throw new InternalError('Package "${manifest.packageName}" is not published: its manifest says publish = false');
		if (HostFiles.exists(destination))
			throw new InternalError('Registry release "$name@$version" is already published and immutable');
		var files = packageFiles(packageRoot, manifest.publish);
		for (relative => source in files) {
			var target = Paths.join([destination, relative]);
			Files.createDirectory(Paths.directory(target)).unwrap();
			HostFiles.copy(source, target);
		}
		Files.createDirectory(destination).unwrap();
		var published = publishedManifest(absoluteManifest, name, version, registryPackages);
		HostFiles.writeText(Paths.join([destination, Paths.withoutDirectory(absoluteManifest)]), published);
		var checksum = checksumTree(destination);
		HostFiles.writeText(Paths.join([destination, ".haxeon-checksum"]), checksum + "\n");
		RegistryIndex.appendRelease(Paths.join([registryDirectory, "index.json"]), name, version, checksum,
			manifest.compatibility, manifest.native);
		return checksum;
	}

	/**
	 * The text of the manifest at `manifestPath` as its package is published under `name` at `version`: `package.name` and
	 * `package.version` set, `publish` gone (it is done), what it inherits from its workspace written out, and each path dependency on one of `registryPackages` (by directory) a
	 * dependency on that package of the haxeon registry, `^MAJOR.MINOR` of its version, under its registry name, as is each of its
	 * `friends`, `nativeFeatures` and `nativeVariants` that is one of them. A checkout's haxeon registry resolves its packages with this manifest too, so a project resolves
	 * to the same graph either way.
	 */
	public static function publishedManifest(manifestPath:String, name:String, version:String,
			registryPackages:Map<String, RegistryPackage>):String {
		var raw = PackageManifest.decodeResolvedTable(manifestPath, HostFiles.readText(manifestPath)),
			root = Paths.directory(manifestPath),
			declaredPackage = JsonValues.get(raw, "package"),
			packageData = declaredPackage == null ? JsonObject.of([]) : JsonValues.table(declaredPackage);
		if (packageData == null)
			throw new InternalError('$manifestPath "package" must be an object');
		if (declaredPackage == null)
			raw = JsonValues.with(raw, "package", JsonValue.Object(packageData));
		raw = PackageManifest.withInheritedDefaults(raw, manifestPath);
		var packageName = packageData.string("name");
		packageData = JsonValues.with(packageData, "name", JsonValue.Text(name));
		packageData = JsonValues.with(packageData, "version", JsonValue.Text(version));
		raw = JsonValues.without(raw, "publish");
		var dependencies = JsonValues.table(raw.field("dependencies"));
		if (dependencies != null) {
			var published:Array<JsonField> = [],
				names = [for (field in dependencies) field.name];
			std.Comparison.sort(names);
			for (dependency in names) {
				var value = JsonValues.get(dependencies, dependency);
				var source = PackageManifest.resolveDependencySource(value, dependency, manifestPath),
					platforms = value == null ? null : value.field("platforms");
				switch source {
					case PackageSource.Path(path) | PackageSource.Workspace(path):
						var directory = Paths.normalize(Paths.isAbsolute(path) ? path : Paths.join([root, path]));
						if (HostFiles.exists(directory))
							directory = Paths.normalize(HostFiles.fullPath(directory));
						var target = registryPackages.get(directory);
						if (target == null)
							throw new InternalError('Package "${packageName == null ? name : packageName}" cannot be published: its dependency '
								+ '"$dependency" is the directory $directory, which is not a package of the registry');
						var parts = target.version.split(".");
						var range = '^${parts[0]}.${parts.length > 1 ? parts[1] : "0"}';
						published.push(new JsonField(target.name, platforms == null
							? JsonValue.Text(range) : JsonValue.Object(JsonObject.of([
								new JsonField("registry", JsonValue.Text(PackageSourceCodec.DEFAULT_REGISTRY)),
								new JsonField("version", JsonValue.Text(range)),
								new JsonField("platforms", platforms)
							]))));
					case _ if (PackageSourceCodec.isWorkspaceInherited(value, dependency)):
						var encoded = PackageSourceCodec.encode(source),
							table = JsonValues.table(encoded);
						if (platforms != null && table != null)
							encoded = JsonValue.Object(JsonValues.with(table, "platforms", platforms));
						published.push(new JsonField(dependency, encoded));
					case _:
						published.push(new JsonField(dependency, value ?? JsonValue.Null));
				}
			}
			// Of two entries published under one name, the later wins.
			var table = JsonObject.of([]);
			for (field in published)
				table = JsonValues.with(table, field.name, field.value);
			raw = JsonValues.with(raw, "dependencies", JsonValue.Object(table));
		}
		var friends = packageData.array("friends");
		if (friends != null && friends.length > 0) {
			var renamed = registryNames(registryPackages);
			packageData = JsonValues.with(packageData, "friends", JsonValue.List([for (friend in friends) {
				var declared = friend.asText(),
					registryName = declared == null ? null : renamed.get(declared);
				registryName == null ? friend : JsonValue.Text(registryName);
			}]));
		}
		raw = JsonValues.with(raw, "package", JsonValue.Object(packageData));
		for (table in ["nativeFeatures", "nativeVariants"]) {
			var settings = JsonValues.table(raw.field(table));
			if (settings == null)
				continue;
			var renamed = registryNames(registryPackages),
				published = JsonObject.of([]);
			for (field in settings) {
				var registryName = renamed.get(field.name);
				published = JsonValues.with(published, registryName == null ? field.name : registryName, field.value);
			}
			raw = JsonValues.with(raw, table, JsonValue.Object(published));
		}
		return PackageManifest.toToml(raw);
	}

	/** The registry name of each of `registryPackages`, by the name its own manifest gives it. */
	static function registryNames(registryPackages:Map<String, RegistryPackage>):Map<String, String> {
		var names:Map<String, String> = [];
		for (directory => target in registryPackages) {
			var manifest = PackageManifest.find(directory);
			if (manifest != null)
				names.set(PackageManifest.parse(manifest, HostFiles.readText(manifest)).packageName, target.name);
		}
		return names;
	}

	/**
	 * What publishing copies, by path in the published package: the files below `root` (Git's tracked files when it is in a work
	 * tree, submodules included), each `publish.vendor` directory's below its path, less `publish.exclude`.
	 */
	static function packageFiles(root:String, publish:PublishManifest):Map<String, String> {
		var files:Map<String, String> = [];
		function add(directory:String, prefix:String) {
			for (relative in filesBelow(directory)) {
				var published = prefix == "" ? relative : prefix + "/" + relative;
				if (!excluded(published, publish.exclude))
					files.set(published, Paths.join([directory, relative]));
			}
		}
		add(root, "");
		var vendored = [for (path in publish.vendor.keys()) path];
		std.Comparison.sort(vendored);
		for (path in vendored) {
			var vendorPath = publish.vendor.get(path);
			if (vendorPath == null)
				throw new InternalError('$root publish.vendor.$path is missing');
			var directory = Paths.normalize(Paths.join([root, vendorPath]));
			if (!HostFiles.exists(directory) || !HostFiles.isDirectory(directory))
				throw new InternalError('$root publish.vendor.$path is not a directory: $directory');
			add(directory, Paths.normalize(path));
		}
		return files;
	}

	/** Whether `path` is below or at an excluded path, where a `*` segment of a pattern stands for any one segment. */
	static function excluded(path:String, exclude:Array<String>):Bool {
		var segments = path.split("/");
		for (pattern in exclude) {
			var parts = Paths.removeTrailingSlashes(Paths.normalize(pattern)).split("/");
			if (parts.length > segments.length)
				continue;
			var matches = true;
			for (index in 0...parts.length)
				if (parts[index] != "*" && parts[index] != segments[index]) {
					matches = false;
					break;
				}
			if (matches)
				return true;
		}
		return false;
	}

	/**
	 * The files below `directory`, relative to it. In a Git work tree: the files Git tracks, every submodule's included (one that is
	 * not checked out is an error, as its files would be missing), and the untracked files it does not ignore. Otherwise every file,
	 * less `.git`, build outputs and lockfiles.
	 */
	static function filesBelow(directory:String):Array<String> {
		var tracked = ProcessRunner.capture("git", [
			"-C",
			directory,
			"-c",
			"core.quotePath=false",
			"ls-files",
			"--recurse-submodules"
		]);
		if (tracked.status != 0) {
			var files:Array<String> = [];
			walk(directory, "", files);
			return files;
		}
		var submodules = ProcessRunner.capture("git", ["-C", directory, "submodule", "status", "--recursive", "."]);
		if (submodules.status == 0)
			for (line in submodules.output.split("\n"))
				if (line.startsWith("-"))
					throw new InternalError('$directory has a submodule that is not checked out (${line.removePrefix("-").trim()}); '
						+ 'run git submodule update --init --recursive');
		var untracked = ProcessRunner.capture("git", [
			"-C",
			directory,
			"-c",
			"core.quotePath=false",
			"ls-files",
			"--others",
			"--exclude-standard"
		]),
			files:Array<String> = [],
			seen:Map<String, Bool> = [];
		for (path in tracked.output.split("\n").concat(untracked.status == 0 ? untracked.output.split("\n") : []))
			// A tracked file deleted in the work tree, or a submodule's entry, is not a file to copy.
			if (!path.isEmpty() && !seen.exists(path) && HostFiles.exists(Paths.join([directory, path]))
				&& !HostFiles.isDirectory(Paths.join([directory, path]))) {
				seen.set(path, true);
				files.push(path);
			}
		std.Comparison.sort(files);
		return files;
	}

	static function walk(root:String, relative:String, result:Array<String>):Void {
		var entries = HostFiles.readDirectory(relative == "" ? root : Paths.join([root, relative]));
		std.Comparison.sort(entries);
		for (entry in entries) {
			if (entry == ".git" || entry == "build" || entry == "haxeon.lock" || entry == ".haxeon-checksum")
				continue;
			var child = relative == "" ? entry : relative + "/" + entry;
			if (HostFiles.isDirectory(Paths.join([root, child])))
				walk(root, child, result);
			else
				result.push(child);
		}
	}

	static function checksumTree(root:String):String {
		var fields:Array<String> = [];
		collectChecksums(root, "", fields);
		std.Comparison.sort(fields);
		return TextDigest.sha256(fields.join("\n"));
	}

	static function collectChecksums(root:String, relative:String, result:Array<String>):Void {
		var entries = HostFiles.readDirectory(root);
		std.Comparison.sort(entries);
		for (entry in entries) {
			if (entry == ".haxeon-checksum")
				continue;
			var path = Paths.join([root, entry]),
				child = Paths.join([relative, entry]);
			if (HostFiles.isDirectory(path))
				collectChecksums(path, child, result);
			else
				result.push(child + "\t" + Sha256.digest(HostFiles.readBytes(path)).toHex());
		}
	}

	static function isExactVersion(value:String):Bool {
		if (value.isEmpty() || !value.contains("."))
			return false;
		for (part in value.split(".")) {
			if (part.isEmpty())
				return false;
			for (code in part.codePoints()) {
				if (code < 48 || code > 57)
					return false;
			}
		}
		return true;
	}
}
