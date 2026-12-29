package workspace;

import build.WorkspaceManifest;
import build.WorkspaceManifest.WorkspaceLintPolicy;
import compiler.core.InternalError;
import compiler.core.Paths;
import project.PackageManifest;
import project.PathGlob;
import sys.FileSystem;
import sys.io.File;

/**
 * The files a command given `--workspace FILE` works on: every `haxeon*.toml` and `haxeon*.json` manifest (`manifests`), every
 * `.hx` file (`sources`) and every `.hxon` document (`documents`) below the workspace file's directory, but for what its `[lint]`
 * section leaves out:
 *
 *   [lint]
 *   exclude = ["third_party", "tools/legacy"]
 *   excludeFiles = ["kit/src/kit/Imported.hx", "*.gen.hx", "schemas/**"]
 *
 * An `exclude` entry is a directory: a name, wherever it is, or with a `/` a path from the workspace's directory. An
 * `excludeFiles` entry is a source file: a path from the workspace's directory, or without a `/` a file name wherever it is, either
 * with `*` and `**` (`PathGlob`). It leaves out sources only, never a manifest. Hidden directories, `DEFAULT_EXCLUDED_DIRS` and
 * the workspace's `buildDir` are always left out.
 *
 * `[lint.excludeFilesByRule]` leaves files out of one lint rule, or group of them, alone, by entries written as `excludeFiles`
 * are. They stay among `sources`, and the other rules read them:
 *
 *   [lint.excludeFilesByRule]
 *   shadowed-local = ["kit/src/kit/Registration.hx"]
 */
class WorkspaceFiles {
	public static final DEFAULT_EXCLUDED_DIRS = ["build", "out", "vendor", "third_party"];

	final workspace:WorkspaceManifest;

	/** The workspace file's directory, absolute. */
	public final root:String;

	final excludedNames:Map<String, Bool> = [];
	final excludedPaths:Array<String> = [];
	final excludedFiles:Array<PathGlob>;
	final excludedFilesByRule:Map<String, Array<PathGlob>>;
	final foundManifests:Map<String, Bool> = [];
	final foundSources:Array<String> = [];
	final foundDocuments:Array<String> = [];
	var walked = false;

	public function new(workspace:WorkspaceManifest, exclude:Array<String>, ?excludeFiles:Array<String>,
			?excludeFilesByRule:Map<String, Array<String>>) {
		this.workspace = workspace;
		root = Paths.removeTrailingSlashes(Paths.normalize(workspace.root));
		for (name in DEFAULT_EXCLUDED_DIRS)
			excludedNames.set(name, true);
		var buildRoot = Paths.removeTrailingSlashes(Paths.normalize(workspace.buildRoot));
		if (buildRoot != "")
			excludedPaths.push(buildRoot);
		for (entry in exclude) {
			var trimmed = Paths.removeTrailingSlashes(StringTools.replace(StringTools.trim(entry), "\\", "/"));
			if (trimmed == "")
				continue;
			if (trimmed.contains("/"))
				excludedPaths.push(Paths.removeTrailingSlashes(Paths.normalize(Paths.join([root, trimmed]))));
			else
				excludedNames.set(trimmed, true);
		}
		excludedFiles = globs(excludeFiles ?? []);
		excludedFilesByRule = [for (rule => entries in excludeFilesByRule ?? []) rule => globs(entries)];
	}

	/** The files of the workspace at `workspacePath`, by the `[lint]` section of `policyPath`, or of the workspace without one. */
	public static function load(workspacePath:String, ?policyPath:String):WorkspaceFiles {
		var policy = WorkspaceLintPolicy.select(workspacePath, policyPath);
		return new WorkspaceFiles(WorkspaceManifest.load(workspacePath), policy.list("exclude"),
			policy.list("excludeFiles"), policy.excludeFilesByRule);
	}

	static function globs(entries:Array<String>):Array<PathGlob>
		return [for (entry in entries) new PathGlob(entry)];

	/** Every manifest, sorted, with those outside the directory that the workspace's projects reach by path. */
	public function manifests():Array<String> {
		walk();
		var visited:Map<String, Bool> = [], result = foundManifests.copy();
		for (project in workspace.projects)
			collectProjectManifests(Paths.normalize(FileSystem.absolutePath(project.manifestPath)), visited, result);
		var sorted = [for (path in result.keys()) path];
		sorted.sort(Reflect.compare);
		return sorted;
	}

	/** Every `.hx` file, sorted; with `within`, only those that are one of its files or lie in one of its directories. */
	public function sources(?within:Array<String>):Array<String>
		return select(foundSources, within);

	/** Every `.hxon` file, sorted; with `within`, as `sources` takes it. */
	public function documents(?within:Array<String>):Array<String>
		return select(foundDocuments, within);

	/** `found`, once the workspace is walked, or what of it is within one of `within`'s files or directories. */
	function select(found:Array<String>, within:Null<Array<String>>):Array<String> {
		walk();
		if (within == null || within.length == 0)
			return found.copy();
		var filters = [for (path in within) {
			if (!FileSystem.exists(path))
				throw new InternalError('Source file not found: $path');
			Paths.removeTrailingSlashes(Paths.normalize(FileSystem.fullPath(path)));
		}];
		return [
			for (source in found)
				if (Lambda.exists(filters,
				filter -> source == filter || StringTools.startsWith(source, Paths.addTrailingSlash(filter))))
				source
		];
	}

	/** The lint rules `[lint.excludeFilesByRule]` leaves the source file at `path` out of. */
	public function excludedRules(path:String):Array<String> {
		var normalized = rooted(path);
		return [for (rule => files in excludedFilesByRule) if (matchesSource(files, normalized)) rule];
	}

	/** Whether the file or directory at `path` is left out; one outside the workspace's directory is only by its whole path. */
	public function excludes(path:String):Bool {
		var normalized = Paths.removeTrailingSlashes(rooted(path));
		if (isExcludedDirectory(normalized))
			return true;
		if (!StringTools.startsWith(normalized, Paths.addTrailingSlash(root)))
			return false;
		var parts = normalized.removePrefix(Paths.addTrailingSlash(root)).split("/"),
			// Only directories are excluded by name, not a file that shares one.
			directories = FileSystem.exists(normalized) && FileSystem.isDirectory(normalized)
				? parts.length : parts.length - 1;
		for (index in 0...directories)
			if (isExcludedName(parts[index]))
				return true;
		return isExcludedSource(normalized);
	}

	/** `path` spelled below `root` as `root` is, when it lies there; else `path` normalized. */
	function rooted(path:String):String {
		var relative = relativeBelow(root, path);
		return relative == null ? Paths.normalize(path) : Paths.addTrailingSlash(root) + relative;
	}

	/**
	 * What of `path` is below the directory `root`, with `/` separators; null when it is not below it. On Windows either may use
	 * `\`, the drive letter is in either case, and a path from a `/` without one is on the other's drive: an editor's `/tmp/A.hx`
	 * is the `D:/tmp/A.hx` that the workspace's own, resolved, directory holds.
	 */
	public static function relativeBelow(root:String, path:String):Null<String> {
		var base = Paths.removeTrailingSlashes(Paths.normalize(root)),
			target = Paths.removeTrailingSlashes(Paths.normalize(path)),
			baseDrive = drive(base),
			targetDrive = drive(target);
		if (baseDrive != "" && targetDrive != "" && baseDrive.toUpperCase() != targetDrive.toUpperCase())
			return null;
		base = base.removePrefix(baseDrive);
		target = target.removePrefix(targetDrive);
		if (!StringTools.endsWith(base, "/"))
			base += "/";
		return target != base && StringTools.startsWith(target, base) ? target.removePrefix(base) : null;
	}

	static function drive(path:String):String
		return path.byteLength() >= 2
			&& path.utf8Bytes().get(1) == ":".code ? path.slice(path.startIndex(), path.utf8Bytes().textIndex(2)) : "";

	function isExcludedName(name:String):Bool
		return StringTools.startsWith(name, ".") || excludedNames.exists(name);

	function isExcludedDirectory(path:String):Bool {
		for (excluded in excludedPaths)
			if (path == excluded || StringTools.startsWith(path, Paths.addTrailingSlash(excluded)))
				return true;
		return false;
	}

	function isExcludedSource(path:String):Bool
		return matchesSource(excludedFiles, path);

	/** Whether one of `files` matches `path`, a source file below the workspace's directory. */
	function matchesSource(files:Array<PathGlob>, path:String):Bool {
		if (files.length == 0
			|| (!StringTools.endsWith(path, SourceFiles.HAXEON) && !StringTools.endsWith(path, SourceFiles.HXON))
			|| !StringTools.startsWith(path, Paths.addTrailingSlash(root)))
			return false;
		var relative = path.removePrefix(Paths.addTrailingSlash(root)), name = Paths.withoutDirectory(path);
		for (glob in files)
			if (glob.matches(glob.hasDirectory ? relative : name))
				return true;
		return false;
	}

	function walk():Void {
		if (walked)
			return;
		walked = true;
		if (FileSystem.exists(root) && FileSystem.isDirectory(root))
			walkDirectory(root);
		foundSources.sort(Reflect.compare);
		foundDocuments.sort(Reflect.compare);
	}

	function walkDirectory(directory:String):Void {
		for (name in FileSystem.readDirectory(directory)) {
			var path = Paths.addTrailingSlash(directory) + name;
			if (FileSystem.isDirectory(path)) {
				if (!isExcludedName(name) && !isExcludedDirectory(path))
					walkDirectory(path);
			} else if (StringTools.endsWith(name, SourceFiles.HAXEON)) {
				if (!isExcludedSource(path))
					foundSources.push(path);
			} else if (StringTools.endsWith(name, SourceFiles.HXON)) {
				if (!isExcludedSource(path))
					foundDocuments.push(path);
			} else if (isManifestFileName(name))
				foundManifests.set(path, true);
		}
	}

	static function isManifestFileName(name:String):Bool
		return StringTools.startsWith(name, "haxeon") && !WorkspaceManifest.isWorkspaceName(name)
			&& (StringTools.endsWith(name, ".toml") || StringTools.endsWith(name, ".json"));

	function collectProjectManifests(manifest:String, visited:Map<String, Bool>, into:Map<String, Bool>):Void {
		if (visited.exists(manifest) || !FileSystem.exists(manifest))
			return;
		visited.set(manifest, true);
		if (excludes(manifest))
			return;
		into.set(manifest, true);
		var parsed:Null<PackageManifest> = try PackageManifest.parse(manifest,
			File.getContent(manifest)) catch (_:haxe.Exception) null;
		if (parsed == null)
			return;
		var directory = Paths.directory(manifest);
		for (dependency in parsed.dependencies) {
			var location = switch dependency.source {
				case project.sources.PackageSource.Path(path) | project.sources.PackageSource.Workspace(path): path;
				default: null;
			};
			if (location == null)
				continue;
			var found = PackageManifest.find(Paths.isAbsolute(location) ? location : Paths.join([directory, location]));
			if (found != null)
				collectProjectManifests(Paths.normalize(FileSystem.absolutePath(found)), visited, into);
		}
	}
}
