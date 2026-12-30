package project.sources;

import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.TextDigest;
import platform.HostFiles;
import platform.ProcessRunner;
import project.ManifestSchema;
import project.PackageCompatibility;
import project.PackageId;
import project.PackageManifest;
import project.sources.RegistryIndex.MissingRelease;
import runtime.SystemRandom;
import std.crypto.Sha256;
import std.fs.Files;
import std.time.Clock;

/**
 * Resolves registry releases: immutable ones, unpacked below their registry's index and checked against its checksum, and live
 * ones, which a checkout's haxeon registry resolves from the package's own directory (docs/design/SDK_LAYOUT.md). A registry's
 * directory is in the content-addressed source cache, except the `haxeon` registry's packages that the SDK's registry has.
 */
class RegistrySourceAcquirer implements SourceAcquirer {
	final cacheRoot:String;
	final sdkRegistry:Null<String>;

	/** `sdkRegistry` is the SDK's registry directory (`project.Sdk.registryRoot`), consulted first for the `haxeon` registry. */
	public function new(cacheRoot:String, ?sdkRegistry:String) {
		this.cacheRoot = Paths.normalize(cacheRoot);
		this.sdkRegistry = sdkRegistry;
	}

	/** The directory of `registry` that holds `name`: the SDK's for the haxeon registry when its index has the package. */
	public function directory(registry:String, name:String):String {
		var sdk = sdkRegistry;
		if (registry == PackageSourceCodec.DEFAULT_REGISTRY && sdk != null) {
			var index = RegistryIndex.load(sdk);
			if (index != null && index.packages.exists(name))
				return sdk;
		}
		return Paths.join([cacheRoot, TextDigest.sha256(registry)]);
	}

	/** The index of `registry` that `name` resolves from. */
	public function index(registry:String, name:String):RegistryIndex {
		var registryDirectory = directory(registry, name), index = RegistryIndex.load(registryDirectory);
		if (index == null)
			throw new compiler.core.UsageError('The "$registry" registry is not available: no index at ${Paths.join([registryDirectory, "index.json"])}');
		return index;
	}

	public function acquire(source:PackageSource, ownerRoot:String, packageId:PackageId):AcquiredSource
		return switch source {
			case PackageSource.Registry(registry, name, range):
				var registryDirectory = directory(registry, name),
					index = RegistryIndex.load(registryDirectory);
				if (index == null)
					throw new InternalError('Registry index for "$registry" is not in the Haxeon cache: ${Paths.join([registryDirectory, "index.json"])}');
				var live = index.live(name);
				if (live != null)
					return acquireLive(registry, name, range, live, index);
				var release = index.resolve(name, range),
					checksum = release.checksum;
				if (checksum == null)
					throw new InternalError('Registry release "$name@${release.version}" is missing a checksum');
				ManifestSchema.validatePathSegment(name, "registry package name");
				ManifestSchema.validatePathSegment(release.version, "registry version");
				var destination = Paths.join([registryDirectory, name, release.version]);
				if (!HostFiles.exists(destination))
					publishArchive(registryDirectory, name, release.version, checksum, destination, packageId);
				else if (!HostFiles.isDirectory(destination))
					throw new InternalError('Registry cache entry for "$packageId" is not a directory: $destination');
				validateChecksum(destination, checksum, packageId);
				new AcquiredSource(HostFiles.fullPath(destination),
					PackageSource.Registry(registry, name, release.version), release.version,
					checksum, release.compatibility);
			case _:
				throw new InternalError('Package "$packageId" source ${PackageSourceTools.describe(source)} is not supported by the registry acquirer');
		};

	/**
	 * A live package: its directory, with its manifest as publishing writes it (`RegistryPublisher.publishedManifest`). A range must
	 * hold the package's version; an exact version, a lockfile's, is taken as it is, so the lockfile's entry stays the same whichever
	 * SDK resolves it.
	 */
	function acquireLive(registry:String, name:String, range:String, live:RegistryIndex.RegistryVersion,
			index:RegistryIndex):AcquiredSource {
		var exact = RegistryIndex.isExactVersion(range);
		if (!exact && !PackageCompatibility.satisfiesVersionRange(range, live.version))
			throw new MissingRelease('Registry has no release of "$name" matching "$range" (this Haxeon\'s is ${live.version})');
		var livePath = live.path;
		if (livePath == null)
			throw new InternalError('Live registry package "$name" is missing its path');
		var manifestPath = PackageManifest.find(livePath);
		if (manifestPath == null)
			throw new InternalError('Registry package "$name" has no ${PackageManifest.TOML_NAME} in $livePath');
		var version = exact ? range : live.version,
			manifest = PackageManifest.parse(manifestPath,
				RegistryPublisher.publishedManifest(manifestPath, name, live.version, index.liveDirectories()));
		return new AcquiredSource(livePath, PackageSource.Registry(registry, name, version), version, null,
			live.compatibility, manifest, true);
	}

	function publishArchive(registryDirectory:String, name:String, version:String, checksum:String, destination:String,
			packageId:PackageId):Void {
		var archiveRoot = Paths.join([registryDirectory, "downloads"]),
			archive = Paths.join([archiveRoot, '$name-$version.zip']);
		if (!HostFiles.exists(archive))
			archive = Paths.join([archiveRoot, '$name-$version.tar.gz']);
		if (!HostFiles.exists(archive))
			throw new InternalError('Registry release "$name@$version" is not in the Haxeon cache; place its archive at $archive');
		var bytes = HostFiles.readBytes(archive);
		if (Sha256.digest(bytes).toHex() != checksum)
			throw new InternalError('Registry release "$packageId" failed checksum verification');
		Files.createDirectory(Paths.directory(destination)).unwrap();
		var temporary = destination
			+ '.extract-${Math.ffloor(Clock.unixTime() * 1000)}-${SystemRandom.next(0x7FFFFFFF)}';
		Files.createDirectory(temporary).unwrap();
		var command = archive.endsWith(".zip") ? "unzip" : "tar",
			arguments = command == "unzip" ? ["-q", archive, "-d", temporary] : ["-xzf", archive, "-C", temporary],
			status = ProcessRunner.run(command, arguments, temporary, new Map());
		if (status != 0)
			throw new InternalError('Could not extract registry release "$packageId"');
		var sourceRoot = findManifestRoot(temporary);
		if (sourceRoot == null)
			throw new InternalError('Registry release "$packageId" does not contain ${PackageManifest.TOML_NAME}');
		HostFiles.writeText(Paths.join([sourceRoot, ".haxeon-checksum"]), checksum + "\n");
		HostFiles.rename(sourceRoot, destination);
		if (sourceRoot != temporary)
			try HostFiles.deleteDirectory(temporary) catch (_:Exception) {}
	}

	function validateChecksum(root:String, expected:String, packageId:PackageId):Void {
		var marker = Paths.join([root, ".haxeon-checksum"]);
		if (!HostFiles.exists(marker) || HostFiles.readText(marker).trim() != expected)
			throw new InternalError('Registry source "$packageId" failed checksum verification');
	}

	function findManifestRoot(root:String):Null<String> {
		if (PackageManifest.find(root) != null)
			return root;
		for (entry in HostFiles.readDirectory(root)) {
			var path = Paths.join([root, entry]);
			if (HostFiles.isDirectory(path) && PackageManifest.find(path) != null)
				return path;
		}
		return null;
	}
}
