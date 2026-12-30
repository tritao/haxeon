package project;

import compiler.core.DynamicJson;
import compiler.core.InternalError;
import compiler.core.Paths;
import platform.HostFiles;
import project.ManifestSchema.ManifestObject;
import project.sources.PackageSource;
import project.sources.PackageSourceCodec;
import runtime.DynamicAccess;

class PackageLockEntry {
	public final id:PackageId;
	public final source:PackageSource;
	public final resolvedRevision:Null<String>;
	public final checksum:Null<String>;
	public final dependencies:Array<PackageId>;

	public function new(id:PackageId, source:PackageSource, ?resolvedRevision:String, ?checksum:String,
			?dependencies:Array<PackageId>) {
		this.id = id;
		this.source = source;
		this.resolvedRevision = resolvedRevision;
		this.checksum = checksum;
		this.dependencies = dependencies == null ? [] : dependencies.copy();
		this.dependencies.sort((left, right) -> std.Comparison.compare(left.name, right.name));
	}

	public function resolvedSource():PackageSource
		return switch source {
			case PackageSource.Git(url, _):
				if (resolvedRevision == null || resolvedRevision.isEmpty())
					throw new InternalError('Lockfile entry "${id.name}" is missing its resolved Git revision');
				PackageSource.Git(url, resolvedRevision);
			case PackageSource.Registry(registry, name, _):
				if (resolvedRevision == null || resolvedRevision.isEmpty())
					throw new InternalError('Lockfile entry "${id.name}" is missing its resolved registry version');
				PackageSource.Registry(registry, name, resolvedRevision);
			case _: source;
		};
}

/** Deterministic exact package graph stored in haxeon.lock. */
class PackageLockfile {
	public static inline final VERSION = 1;

	public final entries:Array<PackageLockEntry>;

	final byName:Map<String, PackageLockEntry>;

	public function new(entries:Array<PackageLockEntry>) {
		this.entries = entries.copy();
		this.entries.sort((left, right) -> std.Comparison.compare(left.id.name, right.id.name));
		byName = new Map();
		for (entry in this.entries) {
			if (byName.exists(entry.id.name))
				throw new InternalError('Duplicate package in lockfile: ${entry.id.name}');
			byName.set(entry.id.name, entry);
		}
	}

	public function get(name:String):Null<PackageLockEntry>
		return byName.get(name);

	/**
	 * Checks that `actual` is the graph this lockfile describes. `repicked` are the registry packages resolution picked again (their
	 * locked version was gone or out of range), whose versions differ. An entry without a checksum, as a checkout's SDK writes for
	 * a haxeon-registry package, pins none.
	 */
	public function validateGraph(actual:PackageLockfile, ?repicked:Map<String, Bool>):Void {
		if (entries.length != actual.entries.length)
			throw new InternalError("haxeon.lock does not describe the resolved package graph");
		for (expected in entries) {
			var resolved = actual.get(expected.id.name),
				changed = repicked != null && repicked.exists(expected.id.name);
			if (resolved == null
				|| !PackageSourceCodec.equal(expected.source, resolved.source)
				|| (!changed && expected.resolvedRevision != resolved.resolvedRevision)
				|| (!changed && expected.checksum != null && expected.checksum != resolved.checksum)
				|| !sameDependencies(expected.dependencies, resolved.dependencies))
				throw new InternalError('haxeon.lock entry for "${expected.id.name}" does not match the resolved package graph');
		}
	}

	public function toJson():String {
		var packages:Array<Dynamic> = [];
		for (entry in entries) {
			var value:Dynamic = {
				name: entry.id.name,
				source: PackageSourceCodec.encode(entry.source),
				dependencies: [for (dependency in entry.dependencies) dependency.name]
			};
			if (entry.resolvedRevision != null)
				DynamicAccess.setField(value, "resolvedRevision", entry.resolvedRevision);
			if (entry.checksum != null)
				DynamicAccess.setField(value, "checksum", entry.checksum);
			packages.push(value);
		}
		return DynamicJson.stringify({version: VERSION, packages: packages}, "\t") + "\n";
	}

	public function save(path:String):Void {
		var directory = Paths.directory(path);
		if (directory != "" && directory != "." && !HostFiles.exists(directory))
			HostFiles.createDirectory(directory);
		HostFiles.writeText(path, toJson());
	}

	public static function parse(path:String, content:String):PackageLockfile {
		var raw = ManifestObject.parseJson(content, path);
		raw.requireVersion(VERSION);
		var packages:Dynamic = raw.rawField("packages");
		if (!(packages is Array))
			throw new InternalError('$path "packages" must be an array');
		var entries:Array<PackageLockEntry> = [];
		for (rawPackage in (cast packages:Array<Dynamic>)) {
			var entry = ManifestObject.tryOf(rawPackage, path);
			if (entry == null)
				throw new InternalError('$path contains an invalid package entry');
			var name = entry.requiredString("name"),
				source = PackageSourceCodec.parse(entry.rawField("source"), name, '$path package "$name"'),
				resolvedRevision = entry.optionalNullableString("resolvedRevision"),
				checksum = entry.optionalNullableString("checksum"),
				dependencies = entry.stringArray("dependencies", []);
			std.Comparison.sort(dependencies);
			entries.push(new PackageLockEntry(new PackageId(name), source, resolvedRevision, checksum,
				[for (dependency in dependencies) new PackageId(dependency)]));
		}
		return new PackageLockfile(entries);
	}

	static function sameDependencies(left:Array<PackageId>, right:Array<PackageId>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index].name != right[index].name)
				return false;
		return true;
	}
}
