package project.sources;

import compiler.core.InternalError;
import compiler.core.Paths;
import platform.HostFiles;
import platform.ProcessRunner;
import project.ManifestSchema.ManifestObject;
import project.PackageId;
import project.PackageManifest;
import runtime.DynamicAccess;
import runtime.SystemRandom;
import std.fs.Files;
import std.time.Clock;

/** Imports Haxelib metadata into an immutable Haxeon source-cache entry. */
class HaxelibSourceAcquirer implements SourceAcquirer {
	final cacheRoot:String;
	final archiveRoot:String;

	public function new(cacheRoot:String) {
		this.cacheRoot = Paths.normalize(cacheRoot);
		this.archiveRoot = Paths.join([Paths.directory(this.cacheRoot), "downloads", "haxelib"]);
	}

	public function acquire(source:PackageSource, ownerRoot:String, packageId:PackageId):AcquiredSource
		return switch source {
			case PackageSource.Haxelib(name, version):
				ManifestSchema.validatePathSegment(name, "Haxelib package name");
				ManifestSchema.validatePathSegment(version, "Haxelib version");
				var destination = Paths.join([cacheRoot, name, version]);
				if (!HostFiles.exists(destination))
					publishArchive(name, version, destination, packageId);
				else if (!HostFiles.isDirectory(destination))
					throw new InternalError('Haxelib cache entry for "$packageId" is not a directory: $destination');
				adaptIfNeeded(destination, name, version, packageId);
				new AcquiredSource(HostFiles.fullPath(destination), source, version);
			case _:
				throw new InternalError('Package "$packageId" source ${PackageSourceTools.describe(source)} is not supported by the Haxelib acquirer');
		};

	function publishArchive(name:String, version:String, destination:String, packageId:PackageId):Void {
		var archive = Paths.join([archiveRoot, '$name-$version.zip']);
		if (!HostFiles.exists(archive))
			archive = Paths.join([archiveRoot, '$name-$version.tar.gz']);
		if (!HostFiles.exists(archive))
			throw new InternalError('Haxelib package "$name@$version" is not in the Haxeon cache; place its archive at $archive or publish its source directory');
		Files.createDirectory(Paths.directory(destination)).unwrap();
		var temporary = destination
			+ '.extract-${Math.ffloor(Clock.unixTime() * 1000)}-${SystemRandom.next(0x7FFFFFFF)}';
		if (HostFiles.exists(temporary))
			throw new InternalError('Temporary Haxelib extraction already exists: $temporary');
		Files.createDirectory(temporary).unwrap();
		var command = archive.endsWith(".zip") ? "unzip" : "tar",
			arguments = command == "unzip" ? ["-q", archive, "-d", temporary] : ["-xzf", archive, "-C", temporary],
			status = ProcessRunner.run(command, arguments, temporary, new Map());
		if (status != 0)
			throw new InternalError('Could not extract Haxelib package "$packageId" from $archive');
		var sourceRoot = findManifestRoot(temporary);
		if (sourceRoot == null)
			throw new InternalError('Haxelib archive $archive does not contain haxelib.json');
		HostFiles.rename(sourceRoot, destination);
		if (sourceRoot != temporary)
			HostFiles.deleteDirectory(temporary);
	}

	function adaptIfNeeded(root:String, name:String, version:String, packageId:PackageId):Void {
		if (PackageManifest.find(root) != null)
			return;
		var manifestPath = Paths.join([root, PackageManifest.TOML_NAME]);
		var haxelibPath = Paths.join([root, "haxelib.json"]);
		if (!HostFiles.exists(haxelibPath))
			throw new InternalError('Haxelib cache entry for "$packageId" has neither a Haxeon manifest nor haxelib.json: $root');
		var raw = ManifestObject.parseJson(HostFiles.readText(haxelibPath), haxelibPath);
		for (field in ["extraParams", "compilerParams", "hxml", "macro"])
			if (hasNonEmptyValue(raw.rawField(field)))
				throw new InternalError('Haxelib package "$packageId" uses unsupported compiler setting "$field"; translate it into Haxeon manifest metadata explicitly');
		var declaredName = raw.requiredString("name"),
			declaredVersion = raw.requiredString("version");
		if (declaredName != name || declaredVersion != version)
			throw new InternalError('Haxelib cache entry "$packageId" metadata names $declaredName@$declaredVersion');
		var classPath = raw.optionalString("classPath", "src"),
			dependencies:Dynamic = {},
			rawDependencies = raw.optionalObject("dependencies");
		if (rawDependencies != null)
			for (dependencyName in rawDependencies.keys()) {
				var dependencyVersion:Dynamic = rawDependencies.rawField(dependencyName);
				if (!(dependencyVersion is String) || (cast dependencyVersion:String).isEmpty())
					throw new InternalError('$haxelibPath dependency "$dependencyName" must have an exact version for reproducible import');
				DynamicAccess.setField(dependencies, dependencyName, {
					haxelib: dependencyName,
					version: cast dependencyVersion
				});
			}
		var generated:Dynamic = {
			version: 1,
			sourceRoots: [classPath],
			dependencies: dependencies
		};
		DynamicAccess.setField(generated, "package", {name: declaredName});
		HostFiles.writeText(manifestPath, PackageManifest.toToml(generated));
	}

	function findManifestRoot(root:String):Null<String> {
		if (HostFiles.exists(Paths.join([root, "haxelib.json"])))
			return root;
		for (entry in HostFiles.readDirectory(root)) {
			var path = Paths.join([root, entry]);
			if (HostFiles.isDirectory(path) && HostFiles.exists(Paths.join([path, "haxelib.json"])))
				return path;
		}
		return null;
	}

	static function hasNonEmptyValue(value:Dynamic):Bool {
		if (value == null)
			return false;
		if (value is String)
			return !(cast value:String).isEmpty();
		if (value is Array)
			return (cast value:Array<Dynamic>).length > 0;
		return true;
	}
}
