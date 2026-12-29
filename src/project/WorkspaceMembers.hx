package project;

import compiler.core.InternalError;
import compiler.core.Paths;
import project.ManifestSchema.ManifestObject;
import sys.FileSystem;
import sys.io.File;

/** A manifest that a workspace's `members` match, read only as far as the workspace needs. */
class WorkspaceMember {
	/** Absolute path of the member's haxeon.toml. */
	public final manifestPath:String;

	/** The manifest's directory, relative to the workspace's; `.` for the workspace's own. */
	public final directory:String;

	/** The package's name: the one the manifest declares, else its directory's. */
	public final name:String;

	public final declaresName:Bool;
	public final hasEntry:Bool;

	/** The `[test]` section, which makes the member one of the workspace's projects. */
	public final test:Null<TestManifest>;

	public function new(manifestPath:String, directory:String, name:String, declaresName:Bool, hasEntry:Bool,
			test:Null<TestManifest>) {
		this.manifestPath = manifestPath;
		this.directory = directory;
		this.name = name;
		this.declaresName = declaresName;
		this.hasEntry = hasEntry;
		this.test = test;
	}

	/**
	 * Whether other packages may depend on the member by its name: it is no program, and a project of tests (one with `[test]`, or
	 * below a `tests` directory) only when it names itself, as a library of test support does.
	 */
	public function isLibrary():Bool
		return !hasEntry && (declaresName || (test == null && directory.split("/").indexOf("tests") < 0));

	/** The name of the member's `[test]` project: its own, the package's, or the directory's (that above a `tests` directory). */
	public function testName():String {
		if (test != null && test.name != null)
			return test.name;
		if (declaresName)
			return name;
		var absolute = Paths.directory(manifestPath), above = Paths.withoutDirectory(Paths.directory(absolute));
		return name == "tests" && above != "" ? above : name;
	}
}

/**
 * The manifests a workspace file finds by its `members` and `exclude`:
 *
 *   members = ["core/**", "aec/**", "haxeon/packages/*"]
 *   exclude = ["core/vendor/**"]
 *
 * Each pattern names directories relative to the workspace file, those that hold a haxeon.toml being the members. `*` stands for any
 * characters of one directory's name and `**` for any number of directories, none too: `core/**` is `core` and all below it. An
 * excluded directory is left out with all below it. A pattern's wildcards never enter hidden directories or `SKIPPED`; one that
 * names such a directory does.
 */
class WorkspaceMembers {
	/** Directories of build outputs and fetched code. */
	static final SKIPPED = ["build", "out", "node_modules", "target"];

	final root:String;
	final excluded:Array<String>;

	/** The directories that match, by their path relative to the workspace. */
	final found:Map<String, Bool> = [];

	/** What of each pattern has been expanded from which directory, so that `**` ends at a symbolic link to a directory above. */
	final expanded:Map<String, Bool> = [];

	function new(root:String, excluded:Array<String>) {
		this.root = root;
		this.excluded = excluded;
	}

	/** The patterns `document`, a workspace file, lists under `field` (`members` or `exclude`). */
	public static function patterns(document:ManifestObject, field:String):Array<String>
		return document.stringArray(field, []);

	/** The members of the workspace in directory `root`, by path. */
	public static function scan(root:String, members:Array<String>, exclude:Array<String>):Array<WorkspaceMember> {
		if (members.length == 0)
			return [];
		var search = new WorkspaceMembers(root, exclude);
		for (pattern in members) {
			var normalized = normalize(pattern);
			search.expand("", normalized == "" ? [] : normalized.split("/"), 0, normalized);
		}
		var directories = [for (directory in search.found.keys()) directory];
		directories.sort(Reflect.compare);
		return [for (directory in directories) read(root, directory)];
	}

	/**
	 * The members other packages can depend on, by name. Two of one name are an error, unless `isDeclared` says that the workspace's
	 * own `[dependencies]` settle which package the name means. A library goes before a project of tests that shares its name.
	 */
	public static function libraries(members:Array<WorkspaceMember>, isDeclared:(name:String) -> Bool,
			workspacePath:String):Map<String, WorkspaceMember> {
		var result:Map<String, WorkspaceMember> = [];
		for (member in members) {
			if (!member.isLibrary() || isDeclared(member.name))
				continue;
			var known = result.get(member.name);
			if (known == null || (known.test != null && member.test == null)) {
				result.set(member.name, member);
			} else if ((known.test == null) == (member.test == null)) {
				throw new InternalError('$workspacePath has two members named "${member.name}": ${known.manifestPath} and ${member.manifestPath}; '
					+ 'rename one, exclude it, or name the one to use in [dependencies]');
			}
		}
		return result;
	}

	/** Reads the package, entry and test settings of a member; not as a `PackageManifest`, which would ask for this workspace. */
	static function read(root:String, directory:String):WorkspaceMember {
		var absolute = Paths.normalize(Paths.join([root, directory])),
			manifestPath = Paths.join([absolute, PackageManifest.TOML_NAME]),
			raw = ManifestObject.of(PackageManifest.expandShorthand(PackageManifest.decode(manifestPath,
				File.getContent(manifestPath)), manifestPath), manifestPath),
			packageData = raw.optionalObject("package"),
			declared = packageData == null ? null : packageData.optionalNullableString("name");
		return new WorkspaceMember(manifestPath, directory == "" ? "." : directory,
			declared == null ? Paths.withoutDirectory(absolute) : declared, declared != null,
			raw.rawField("entry") != null,
			TestManifest.parse(raw, manifestPath));
	}

	static function normalize(pattern:String):String
		return Paths.removeTrailingSlashes(Paths.normalize(StringTools.replace(StringTools.trim(pattern), "\\", "/")));

	function expand(directory:String, segments:Array<String>, index:Int, pattern:String):Void {
		var absolute = absolutePath(directory);
		if (isExcluded(directory) || !FileSystem.exists(absolute) || !FileSystem.isDirectory(absolute))
			return;
		var key = '$pattern:$index:${FileSystem.fullPath(absolute)}';
		if (expanded.exists(key))
			return;
		expanded.set(key, true);
		if (index == segments.length) {
			if (FileSystem.exists(Paths.join([absolute, PackageManifest.TOML_NAME])))
				found.set(directory, true);
			return;
		}
		var segment = segments[index];
		if (!segment.contains("*")) {
			expand(below(directory, segment), segments, index + 1, pattern);
			return;
		}
		var recursive = segment == "**";
		if (recursive)
			expand(directory, segments, index + 1, pattern);
		var glob = new PathGlob(segment), names = FileSystem.readDirectory(absolute);
		names.sort(Reflect.compare);
		for (name in names)
			if (!StringTools.startsWith(name, ".") && SKIPPED.indexOf(name) < 0 && (recursive || glob.matches(name))
				&& FileSystem.isDirectory(Paths.join([absolute, name])))
				expand(below(directory, name), segments, recursive ? index : index + 1, pattern);
	}

	function absolutePath(directory:String):String
		return directory == "" ? root : Paths.join([root, directory]);

	static function below(directory:String, name:String):String
		return directory == "" ? name : directory + "/" + name;

	/** Whether `exclude` names `directory`; a last `**` may stand for no directory, unlike `PathGlob`'s. */
	function isExcluded(directory:String):Bool {
		if (directory == "")
			return false;
		for (text in excluded) {
			var pattern = normalize(text);
			if (new PathGlob(pattern).matches(directory)
				|| (StringTools.endsWith(pattern, "/**")
				&& new PathGlob(pattern.removeSuffix("/**")).matches(directory)))
				return true;
		}
		return false;
	}
}
