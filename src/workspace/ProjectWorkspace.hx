package workspace;

#if !wasm
import build.BuildEnvironment;
import build.BuildEnvironment.BuildProfile;
import build.ProjectBuild;
import build.generator.GeneratorBuild;
#end
import build.WorkspaceManifest;
import compiler.compilation.SourceManifestLoader;
import compiler.core.FileVersion;
import compiler.core.InternalError;
import compiler.core.JsonText;
import compiler.core.JsonValues;
import compiler.core.Parallel;
import compiler.core.Paths;
import compiler.core.PeakProbe;
import compiler.core.TextDigest;
import compiler.modules.ModulePath;
import platform.HostFiles;
import platform.Target;
import platform.TargetLayout;
import project.CompilerInputs;
import project.PackageManifest;
import project.PackageResolver;
import project.ProjectDiscovery;
import project.ShaderInputs;
import runtime.DynamicAccess;
import std.collections.ReadonlyArray;
import std.fs.Entry;
import std.fs.EntryKind;
import std.fs.Files;
import std.fs.Path;
import std.json.JsonValue;
import std.regex.Regex;

class HaxeProjectConfiguration {
	public final id:String;
	public final scopeId:String;
	public final file:String;
	public final classPaths:ReadonlyArray<String>;
	@:allow(workspace.ProjectWorkspace)
	final classPathKeys:ReadonlyArray<String>;
	public final ownClassPaths:ReadonlyArray<String>;
	final ownClassPathKeys:ReadonlyArray<String>;
	public final entries:ReadonlyArray<String>;
	public final defines:ReadonlyArray<String>;
	public final libraries:ReadonlyArray<String>;
	public final ffi:compiler.ffi.FfiRegistry.FfiConfiguration;
	public final ffiIdentity:String;

	/** The project's null-safety rules, as its build passes them (`CompilerInputs.nullSafety`). */
	public final nullSafety:ReadonlyArray<compiler.NullSafetyRule>;

	/** The project's warning rules, as its build passes them (`CompilerInputs.warnings`). */
	public final warnings:ReadonlyArray<compiler.WarningRule>;

	/** The project's packages and their directories, as its build passes them (`CompilerInputs.sourcePackages`). */
	public final sourcePackages:ReadonlyArray<compiler.SourcePackages.SourcePackage>;

	/** The project's own package when its manifest requires its documentation (`package.documentation`), else null. */
	public final documentedPackage:Null<String>;

	/** The source roots whose function-typed parameters escape by default, as its build passes them (`CompilerInputs.escapingClosures`). */
	public final escapingClosures:ReadonlyArray<String>;

	/** Candidate project build cache directories (`<buildDir>/.haxeon/queries`, `<projectRoot>/.haxeon/queries`) for warm-booting LSP. */
	public final buildCacheDirectories:ReadonlyArray<String>;

	/**
	 * Where the project's check records the session it keeps (`build.execution.CompilerClient.checkSessionPath`), which the
	 * language server analyses in (`CheckSessions`); null for a configuration no `haxeon check` builds.
	 */
	public final checkSession:Null<String>;

	public function new(file:String, classPaths:Array<String>, entries:Array<String>, defines:Array<String>,
			libraries:Array<String>,
			?ffi:compiler.ffi.FfiRegistry.FfiConfiguration, ?nullSafety:Array<compiler.NullSafetyRule>,
			?sourcePackages:Array<compiler.SourcePackages.SourcePackage>, ?documentedPackage:String,
			?warnings:Array<compiler.WarningRule>, ?escapingClosures:Array<String>,
			?buildCacheDirectories:Array<String>, ?checkSession:String,
			?ownClassPaths:Array<String>) {
		this.checkSession = checkSession;
		this.documentedPackage = documentedPackage;
		this.escapingClosures = escapingClosures == null ? [] : escapingClosures.copy();
		this.buildCacheDirectories = buildCacheDirectories == null ? [] : buildCacheDirectories.copy();
		this.ffi = ffi == null ? new compiler.ffi.FfiRegistry.FfiConfiguration() : ffi;
		ffiIdentity = TextDigest.sha256(ffiSources(this.ffi));
		this.file = file;
		this.classPaths = sortedCopy(classPaths);
		this.classPathKeys = [for (classPath in this.classPaths) Paths.key(classPath)];
		this.ownClassPaths = ownClassPaths == null ? this.classPaths : sortedCopy(ownClassPaths);
		this.ownClassPathKeys = [for (classPath in this.ownClassPaths) Paths.key(classPath)];
		this.entries = sortedCopy(entries);
		this.defines = sortedCopy(defines);
		this.libraries = sortedCopy(libraries);
		this.nullSafety = nullSafety == null ? [] : nullSafety.copy();
		this.sourcePackages = sourcePackages == null ? [] : sourcePackages.copy();
		this.warnings = warnings == null ? [] : warnings.copy();
		scopeId = TextDigest.sha256([
			file,
			this.classPaths.join("|"),
			this.entries.join("|"),
			this.libraries.join("|"),
			ffiIdentity
		].join("\n"));
		id = TextDigest.sha256(scopeId + "\n" + this.defines.join("|") + "\n"
			+ [for (rule in this.nullSafety) rule.argument()].join("|") + "\n"
			+ [for (entry in this.sourcePackages) entry.argument() + ":" + entry.friends.join(",")].join("|") + "\n"
			+ (documentedPackage ?? "") + "\n"
			+ [for (rule in this.warnings) rule.argument()].join("|") + "\n"
			+ this.escapingClosures.join("|") + "\n");
	}

	public function owns(path:String):Bool {
		var candidate = Paths.key(path);
		for (root in classPathKeys)
			if (Paths.keyContains(root, candidate))
				return true;
		return false;
	}

	/** Whether `path` belongs to this project's own source roots (excluding dependency packages). */
	public function ownsDirectly(path:String):Bool {
		var candidate = Paths.key(path);
		for (root in ownClassPathKeys)
			if (Paths.keyContains(root, candidate))
				return true;
		return false;
	}

	/** The native interfaces and projections a project configures, as JSON: what tells two configurations apart. */
	static function ffiSources(ffi:compiler.ffi.FfiRegistry.FfiConfiguration):String {
		var out = JsonText.writer().beginObject();
		out.name("interfaces").beginArray();
		for (source in ffi.interfaceSources())
			out.beginObject().name("path").string(source.path).name("text").string(source.text).endObject();
		out.endArray().name("projections").beginArray();
		for (source in ffi.projectionSources())
			out.beginObject().name("path").string(source.path).name("text").string(source.text).endObject();
		return out.endArray().endObject().toString();
	}

	static function sortedCopy(values:Array<String>):Array<String> {
		var result = values.copy();
		std.Comparison.sort(result);
		return result;
	}
}

/** A source file a scan of a source root found (`ProjectWorkspace.loadSources`), before its text is read. */
private typedef FoundSource = {
	final path:String;
	final pathKey:String;
}

/** Disk-backed project sources kept below open-document overlays. */
class ProjectWorkspace {
	static inline final MAX_SOURCE_FILES_PER_ROOT = 10000;
	static inline final UNCONFIGURED_MAX_DIRS = 512;
	static inline final UNCONFIGURED_MAX_ENTRIES = 16384;

	public final configurations:Array<HaxeProjectConfiguration> = [];
	public final errors:Array<String> = [];

	final diskSources:Map<String, String> = [];
	/** Discovered plain-root disk files whose text has not been read yet (`pathKey -> normalizedDiskPath`). */
	final lazyDiskPaths:Map<String, String> = [];
	final declaredSourceDirectories:Map<String, Bool> = [];
	final outputDirectories:Map<String, Bool> = [];
	/**
		Source roots that are a project's own directory, where a directory named `build` or `out` is presumed to hold generated
		output rather than a package: an unconfigured workspace root, a class path that is its configuration's directory (named
		or implied), and a haxeon.toml root other than its source folders. A class path below its configuration's directory
		(`-cp src`) is a package root, so `src/build` is the `build` package; outputs there are only those a configuration names
		(`outputDirectories`).
	 **/
	final presumedOutputRoots:Map<String, Bool> = [];
	// Source roots whose files belong to a package (`scopeSourceRoots`), by root: its files are modules of that package.
	final packageRootNames:Map<String, String> = [];
	final compilerPathByDisk:Map<String, String> = [];
	final diskPathByCompiler:Map<String, String> = [];
	final sourceRoots:Array<String> = [];
	final sourceRootKeys:Array<String> = [];
	final unconfiguredSourceRoots:Array<String> = [];
	final workspaceRootPaths:Array<String> = [];
	final documentConfigurations:Map<String, Bool> = [];
	/**
		Roots of documents outside every source root (a package's tests beside its `src`), each the directory its package
		declaration implies, so its neighbours resolve as they do when the file is compiled on its own. By root, the configuration
		file nearest the documents, which configures them. Only a project's own files get one: the root is inside its directory.
	 **/
	final documentRoots:Map<String, String> = [];
	final detachedConfigurations:Map<String, HaxeProjectConfiguration> = [];

	/**
		The folders the editor opened that no project configures but a workspace file does (`*.workspace.toml`, there or above): a
		directory of packages, not a source root. Nothing in one is read until a document in it is opened, which brings its own
		project and that project's dependencies (`includeDocument`).
	 **/
	final packageFolders:Array<String> = [];

	/** The source roots of documents in `packageFolders` that no project configures, as their package declarations imply. */
	final looseRoots:Map<String, Bool> = [];
	var preferredConfigurationId:Null<String>;

	/**
		The directory of the packages the SDK bundles (`haxeon-ui`, `haxeon-platform`, ...), or null when there is none: a checkout's
		`packages`, beside its standard library. Set before `initialize`.
	 **/
	public var bundledPackages:Null<String>;

	/**
		The configuration of the files no project configures (`unconfiguredSourceRoots`): their roots, and every package the SDK
		bundles with its own package scope, as a project depending on all of them sees it. A file copied out of its project still
		sees `haxeon.ui.Color`. Null when there is no unconfigured root or no bundled package.
	 **/
	public var implicitConfiguration(default, null):Null<HaxeProjectConfiguration>;

	/**
	 * Configurations the host resolved itself, as the browser playground does where manifests are not resolved. With any,
	 * the workspace's own project files are not read.
	 */
	public final providedConfigurations:Array<HaxeProjectConfiguration> = [];

	/**
	 * When true, `configurationFromResolved` brings `[[generate]]` outputs up to date before collecting
	 * generated source roots, so typed linting can analyze packages with generated modules without a prior build.
	 */
	public var materializeGenerators:Bool = false;

	public function new() {}

	public function initialize(params:Dynamic, sources:EditorSources):Void {
		for (root in workspaceRoots(params))
			workspaceRootPaths.push(root);
		discover(sources, _ -> false);
	}

	public function changeWorkspaceFolders(added:Array<String>, removed:Array<String>, sources:EditorSources,
			isOpen:(String) -> Bool, ?currentConfigurationId:String):Void {
		var folders = changedFolders(workspaceRootPaths, added, removed);
		workspaceRootPaths.truncate(0);
		for (folder in folders)
			workspaceRootPaths.push(folder);
		reload(sources, isOpen, currentConfigurationId);
	}

	/** The directories open once the folders with the URIs `added` and `removed` changed `folders`. */
	public static function changedFolders(folders:ReadonlyArray<String>, added:Array<String>,
			removed:Array<String>):Array<String> {
		var gone = [for (uri in removed) uriPath(uri)],
			result = [for (folder in folders) if (gone.indexOf(folder) < 0) folder];
		for (uri in added) {
			var root = uriPath(uri);
			if (result.indexOf(root) < 0)
				result.push(root);
		}
		std.Comparison.sort(result);
		return result;
	}

	public function reload(sources:EditorSources, isOpen:(String) -> Bool, ?currentConfigurationId:String):Void {
		var previous:Map<String, {disk:String, compiler:String}> = [];
		for (pathKey => compilerPath in compilerPathByDisk) {
			var disk = diskPathByCompiler.get(compilerPath) ?? pathKey;
			previous.set(pathKey, {disk: disk, compiler: compilerPath});
		}
		for (pathKey => entry in previous)
			if (isOpen(entry.disk)) {
				var configuration = configurationFor(entry.disk, currentConfigurationId);
				if (configuration != null)
					detachedConfigurations.set(pathKey, configuration);
			}
		configurations.truncate(0);
		errors.truncate(0);
		sourceRoots.truncate(0);
		sourceRootKeys.truncate(0);
		unconfiguredSourceRoots.truncate(0);
		implicitConfiguration = null;
		diskSources.clear();
		lazyDiskPaths.clear();
		declaredSourceDirectories.clear();
		outputDirectories.clear();
		presumedOutputRoots.clear();
		packageRootNames.clear();
		compilerPathByDisk.clear();
		diskPathByCompiler.clear();
		for (pathKey => entry in previous)
			if (isOpen(entry.disk)) {
				compilerPathByDisk.set(pathKey, entry.compiler);
				diskPathByCompiler.set(entry.compiler, entry.disk);
			}
		discover(sources, isOpen);
		for (pathKey in [for (path in detachedConfigurations.keys()) path])
			if (workspaceOwns(pathKey))
				detachedConfigurations.remove(pathKey);
		if (preferredConfigurationId != null) {
			var preferredExists = false;
			for (configuration in configurations)
				if (configuration.id == preferredConfigurationId)
					preferredExists = true;
			if (!preferredExists)
				preferredConfigurationId = null;
		}
		for (pathKey => entry in previous)
			if (!diskSources.exists(pathKey) && !lazyDiskPaths.exists(pathKey) && !isOpen(entry.disk)) {
				var replacement = diskPathByCompiler.get(entry.compiler);
				if (replacement == null || Paths.equals(replacement, entry.disk))
					sources.remove(entry.compiler);
			}
	}

	public function refresh(path:String, sources:EditorSources, open:Bool):Null<String> {
		var normalized = normalize(path),
			key = Paths.key(normalized),
			compilerPath = compilerPath(normalized);
		if (HostFiles.exists(normalized) && !HostFiles.isDirectory(normalized)) {
			var source = FileVersion.readSource(normalized);
			lazyDiskPaths.remove(key);
			diskSources.set(key, source);
			compilerPathByDisk.set(key, compilerPath);
			diskPathByCompiler.set(compilerPath, normalized);
			if (!open)
				sources.update(compilerPath, source, normalized);
		} else {
			diskSources.remove(key);
			lazyDiskPaths.remove(key);
			if (!open)
				sources.remove(compilerPath);
		}
		return compilerPath;
	}

	public function isConfiguration(path:String):Bool {
		var name = Paths.withoutDirectory(path);
		return PackageManifest.isManifestName(name) || WorkspaceManifest.isWorkspaceName(name)
			|| name == "haxe.json" || name.endsWith(".hxml")
			|| name.endsWith(".hxi")
			|| name.endsWith(".hxmap");
	}

	public function selectConfiguration(id:Null<String>):Bool {
		if (id == null || id.isEmpty()) {
			preferredConfigurationId = null;
			return true;
		}
		for (configuration in configurations)
			if (configuration.id == id || configuration.file == id) {
				preferredConfigurationId = configuration.id;
				return true;
			}
		return false;
	}

	/** The configuration selected for every file (`selectConfiguration`), null when each file has its own. */
	public function selectedConfiguration():Null<HaxeProjectConfiguration>
		return configurations.find(configuration -> configuration.id == preferredConfigurationId);

	/** Every configuration that compiles the file at `path`: its detached one, or each project that owns it. */
	public function configurationsOwning(path:String):Array<HaxeProjectConfiguration> {
		var normalized = normalize(path), detached = detachedConfigurations.get(Paths.key(normalized));
		if (detached != null)
			return [detached];
		var owning = [for (configuration in configurations) if (configuration.owns(normalized)) configuration];
		owning.sort((left, right) -> std.Comparison.compare(left.id, right.id));
		return owning;
	}

	/** Look up an active, implicit, or detached configuration by its `id`, or null if no longer present. */
	public function configurationById(id:String):Null<HaxeProjectConfiguration> {
		for (configuration in configurations)
			if (configuration.id == id)
				return configuration;
		var implicit = implicitConfiguration;
		if (implicit != null && implicit.id == id)
			return implicit;
		for (detached in detachedConfigurations)
			if (detached.id == id)
				return detached;
		return null;
	}

	/** Every configuration there is: the projects', the implicit one, and those kept for open documents whose project went. */
	public function everyConfiguration():Array<HaxeProjectConfiguration> {
		var all = configurations.copy(), implicit = implicitConfiguration;
		if (implicit != null)
			all.push(implicit);
		for (detached in detachedConfigurations)
			all.push(detached);
		return all;
	}

	/** All physical source root directories belonging to `configuration`: its class paths plus any document roots attached to it. */
	public function sourceScopeOf(configuration:HaxeProjectConfiguration):Array<String> {
		var roots = [for (path in configuration.classPaths) path];
		for (root => file in documentRoots)
			if (file == configuration.file && roots.indexOf(root) < 0)
				roots.push(root);
		std.Comparison.sort(roots);
		return roots;
	}

	/**
	 * The configuration that compiles the file at `path`: its detached one, the selected one, else `current` (a configuration
	 * id) when that project owns the file too, else the owning project with the deepest class path. Keeping `current` for a
	 * file several projects share (Exosuit's `src` is in every app's build) spares the language server a second typed
	 * compiler, which holds the whole closure again.
	 */
	public function configurationFor(path:String, ?current:String):Null<HaxeProjectConfiguration> {
		if (path.isEmpty()) {
			if (preferredConfigurationId != null)
				for (configuration in configurations)
					if (configuration.id == preferredConfigurationId)
						return configuration;
			if (current != null) {
				for (configuration in configurations)
					if (configuration.id == current)
						return configuration;
				var implicit = implicitConfiguration;
				if (implicit != null && implicit.id == current)
					return implicit;
			}
			return configurations.length == 1 ? configurations[0] : implicitConfiguration;
		}
		var normalized = normalize(path),
			normalizedKey = Paths.key(normalized),
			detached = detachedConfigurations.get(normalizedKey);
		if (detached != null)
			return detached;
		if (preferredConfigurationId != null)
			for (configuration in configurations)
				if (configuration.id == preferredConfigurationId)
					return configuration;
		if (current != null)
			for (configuration in configurations)
				if (configuration.id == current && configuration.owns(normalized))
					return configuration;
		var matches = [
			for (configuration in configurations)
				if (configuration.owns(normalized)) configuration
		];
		matches.sort((left, right) -> {
			var leftDepth = longestOwningPath(left, normalizedKey),
				rightDepth = longestOwningPath(right, normalizedKey);
			return leftDepth == rightDepth ? std.Comparison.compare(left.id, right.id) : rightDepth - leftDepth;
		});
		if (matches.length > 0)
			return matches[0];
		var documentRoot:Null<String> = null;
		for (root in documentRoots.keys())
			if (contains(root, normalized) && (documentRoot == null || root.byteLength() > documentRoot.byteLength()))
				documentRoot = root;
		if (documentRoot != null)
			for (configuration in configurations)
				if (configuration.file == documentRoots.get(documentRoot))
					return configuration;
		for (root in unconfiguredSourceRoots)
			if (contains(root, normalized))
				return implicitConfiguration;
		if (implicitConfiguration != null && documentRoot == null && implicitConfiguration.owns(normalized))
			return implicitConfiguration;
		return configurations.length == 1 ? configurations[0] : null;
	}

	public static function pathFromUri(uri:String):String
		return uriPath(uri);

	function discover(sources:EditorSources, isOpen:(String) -> Bool):Void {
		var configFiles:Array<String> = [],
			configuredRoots:Map<String, Bool> = [];
		packageFolders.truncate(0);
		for (root in workspaceRootPaths) {
			var files = nearestConfigurations(root);
			if (files.length > 0)
				configuredRoots.set(root, true);
			else if (inWorkspaceFile(root)) {
				packageFolders.push(root);
				for (memberManifest in workspaceProjectManifests(root))
					if (files.indexOf(memberManifest) < 0)
						files.push(memberManifest);
			}
			for (file in files)
				if (configFiles.indexOf(file) < 0)
					configFiles.push(file);
		}
		for (file in documentConfigurations.keys())
			if (HostFiles.exists(file) && configFiles.indexOf(file) < 0)
				configFiles.push(file);
		std.Comparison.sort(configFiles);
		if (providedConfigurations.length > 0) {
			configFiles.truncate(0);
			for (configuration in providedConfigurations) {
				configurations.push(configuration);
				for (root in workspaceRootPaths)
					configuredRoots.set(root, true);
			}
		}
		for (file in configFiles)
			try
				configurations.push(parseConfiguration(file))
			catch (failure:Exception)
				errors.push('$file: ${failure}');
		for (configuration in configurations) {
			if (configuration.libraries.length > 0)
				errors.push('${configuration.file}: Haxelib dependencies are recorded but not yet resolved by this compiler');
		}
		for (root in workspaceRootPaths)
			if (!configuredRoots.exists(root) && packageFolders.indexOf(root) < 0) {
				sourceRoots.push(root);
				unconfiguredSourceRoots.push(root);
				presumedOutputRoots.set(Paths.key(normalize(root)), true);
			}
		// Only when no workspace folder is a project: the SDK's packages would otherwise be in its compiler, which would resolve
		// haxeon.ui where its build does not. A project an open file is in (`documentConfigurations`) does not turn it off.
		implicitConfiguration = (unconfiguredSourceRoots.length == 0
			|| configuredRoots.keys().hasNext()) ? null : bundledConfiguration(unconfiguredSourceRoots);
		var implicitRoots = implicitConfiguration == null ? [] : implicitConfiguration.classPaths;
		for (configuration in configurations)
			for (classPath in configuration.classPaths)
				if (sourceRoots.indexOf(classPath) < 0)
					sourceRoots.push(classPath);
		for (classPath in implicitRoots)
			if (sourceRoots.indexOf(classPath) < 0)
				sourceRoots.push(classPath);
		for (root in documentRoots.keys())
			if (sourceRoots.indexOf(root) < 0)
				sourceRoots.push(root);
		for (root in looseRoots.keys())
			if (sourceRoots.indexOf(root) < 0)
				sourceRoots.push(root);
		syncSourceRootKeys();
		for (root in sourceRoots)
			loadSources(root, sources, isOpen);
	}

	/**
		The configuration of `roots` with every bundled package (`implicitConfiguration`), constructed purely in memory
		without writing temporary manifests to disk or mutating global project outputs/errors. Null when the SDK bundles
		no package or resolution fails.
	 **/
	function bundledConfiguration(roots:ReadonlyArray<String>):Null<HaxeProjectConfiguration> {
		var directory = bundledPackages;
		if (directory == null || !HostFiles.isDirectory(directory))
			return null;
		var dependencies:Map<String, project.sources.PackageSource> = [],
			names = HostFiles.readDirectory(directory);
		std.Comparison.sort(names);
		for (name in names) {
			var packageDir = normalize(Paths.join([directory, name]));
			if (!HostFiles.isDirectory(packageDir))
				continue;
			var manifestPath = try PackageManifest.find(packageDir) catch (_:Exception) null;
			if (manifestPath == null)
				continue;
			try {
				var manifest = PackageManifest.parse(manifestPath, HostFiles.readText(manifestPath));
				dependencies.set(manifest.packageName, project.sources.PackageSource.Path(packageDir));
			} catch (_:Exception) {}
		}
		if (!dependencies.keys().hasNext())
			return null;
		try {
			var virtualFile = Paths.join([normalize(directory), "haxeon-language-server-implicit.json"]),
				program = PackageManifest.program("haxeon-language-server-implicit", null, [], [], false, [], null,
					dependencies),
				resolved = new PackageResolver(
			#if wasm
			new project.sources.PathSourceAcquirer()
			#else
			ProjectDiscovery.sourceAcquirer(true)
			#end
			).resolve(virtualFile, null, false,
				null, program);
			return configurationFromResolved(virtualFile, resolved, false, roots);
		} catch (_:Exception) {
			return null;
		}
	}

	/** Discover project ownership from source location, independently of Explorer roots. */
	/**
	 * Loads the configuration nearest the document at `path`, whose text is `source`, and, when the document is in that project's
	 * directory but no source root holds it, the root its package declaration implies (`documentRoots`).
	 */
	public function includeDocument(path:String, source:String, sources:EditorSources, isOpen:(String) -> Bool):Void {
		var nearest = nearestConfigurations(Paths.directory(normalize(path)));
		for (file in nearest) {
			var known = false;
			for (configuration in configurations)
				if (configuration.file == file)
					known = true;
			if (known)
				continue;
			try {
				var configuration = parseConfiguration(file);
				documentConfigurations.set(file, true);
				configurations.push(configuration);
				addSourceRoots(configuration.classPaths, sources, isOpen);
			} catch (failure:Exception) {
				errors.push('$file: ${failure}');
			}
		}
		var normalized = normalize(path);
		if (preferredSourceRoot(normalized) != null)
			return;
		var root = ModulePath.packageRoot(Paths.directory(normalized), ModulePath.declaredPackage(source));
		if (nearest.length == 0) {
			// A file no project configures keeps its own path, as the editor always named it: its directory may be anything. In a
			// workspace of packages it still finds the files beside it, unless that is the whole workspace.
			for (folder in packageFolders)
				if (root != null && !Paths.equals(folder, root) && contains(folder,
					root) && HostFiles.isDirectory(root)) {
					looseRoots.set(root, true);
					addSourceRoots([root], sources, isOpen);
					return;
				}
			return;
		}
		if (root == null || !contains(Paths.directory(nearest[0]), root) || !HostFiles.isDirectory(root))
			return;
		documentRoots.set(root, nearest[0]);
		addSourceRoots([root], sources, isOpen);
	}

	/** Adds `roots` as source roots and loads their sources, once all are known: a file goes to the deepest root holding it. */
	function addSourceRoots(roots:ReadonlyArray<String>, sources:EditorSources, isOpen:(String) -> Bool):Void {
		for (root in roots)
			if (sourceRoots.indexOf(root) < 0)
				sourceRoots.push(root);
		syncSourceRootKeys();
		for (root in roots)
			loadSources(root, sources, isOpen);
	}

	function syncSourceRootKeys():Void {
		std.Comparison.sort(sourceRoots);
		sourceRootKeys.truncate(0);
		for (root in sourceRoots)
			sourceRootKeys.push(Paths.key(root));
	}

	/** `directory` and those above it; none for no directory, where `Path` would read `""` as the current one. */
	static function ancestorsOf(directory:String):Array<Path>
		return directory.isEmpty() ? [] : Path.of(directory).ancestors();

	/** Whether `directory`, or one above it, holds a workspace file. */
	static function inWorkspaceFile(directory:String):Bool {
		for (ancestor in ancestorsOf(directory)) {
			var directory = ancestor.toString();
			if (HostFiles.exists(directory) && HostFiles.isDirectory(directory))
				for (name in HostFiles.readDirectory(directory))
					if (WorkspaceManifest.isWorkspaceName(name))
						return true;
		}
		return false;
	}

	/** Member project manifests listed in the nearest `*.workspace.toml` at or above `directory`. */
	function workspaceProjectManifests(directory:String):Array<String> {
		for (ancestor in ancestorsOf(directory)) {
			var dir = ancestor.toString();
			if (!HostFiles.exists(dir) || !HostFiles.isDirectory(dir))
				continue;
			var workspaceFiles:Array<String> = [];
			for (name in HostFiles.readDirectory(dir))
				if (WorkspaceManifest.isWorkspaceTomlName(name)) {
					var full = normalize(Paths.join([dir, name]));
					if (!HostFiles.isDirectory(full))
						workspaceFiles.push(full);
				}
			if (workspaceFiles.length == 0)
				continue;
			std.Comparison.sort(workspaceFiles);
			var spelling = new LinkSpelling(dir), result:Array<String> = [];
			for (wsFile in workspaceFiles) {
				try {
					var manifest = WorkspaceManifest.load(wsFile);
					for (member in manifest.projects) {
						var manifestPath = spelling.respell(normalize(member.manifestPath));
						if (HostFiles.exists(manifestPath) && result.indexOf(manifestPath) < 0)
							result.push(manifestPath);
					}
				} catch (failure:Exception) {
					errors.push('$wsFile: ${failure}');
				}
			}
			std.Comparison.sort(result);
			return result;
		}
		return [];
	}

	/**
	 * Nearest directory with configuration wins; overlapping folders share its files. A workspace file without one beside it ends
	 * the search: what is above it configures another project, not the packages below.
	 */
	public static function nearestConfigurations(start:String):Array<String> {
		for (ancestor in ancestorsOf(start)) {
			var directory = ancestor.toString();
			var files:Array<String> = [], workspaceFile = false;
			if (HostFiles.exists(directory) && HostFiles.isDirectory(directory))
				for (name in HostFiles.readDirectory(directory))
					if (PackageManifest.isManifestName(name) || name == "haxe.json"
						|| name.endsWith(".hxml"))
						files.push(normalize(Paths.join([directory, name])));
					else if (WorkspaceManifest.isWorkspaceName(name))
						workspaceFile = true;
			if (files.length > 0) {
				std.Comparison.sort(files);
				return files;
			}
			if (workspaceFile)
				break;
		}
		return [];
	}

	public function restore(path:String, sources:EditorSources):Bool {
		var normalized = normalize(path),
			key = Paths.key(normalized),
			source = diskSources.get(key);
		if (source == null && lazyDiskPaths.exists(key)) {
			if (HostFiles.exists(normalized) && !HostFiles.isDirectory(normalized)) {
				source = try FileVersion.readSource(normalized) catch (_:Exception) null;
				if (source != null) {
					lazyDiskPaths.remove(key);
					diskSources.set(key, source);
				}
			} else
				lazyDiskPaths.remove(key);
		}
		if (source != null) {
			sources.update(compilerPath(path), source, normalized);
			return true;
		}
		if (compilerPathByDisk.exists(key)) {
			sources.remove(compilerPath(path));
			detachedConfigurations.remove(key);
			return true;
		}
		return false;
	}

	public function hasDiskSource(path:String):Bool {
		var key = Paths.key(normalize(path));
		return diskSources.exists(key) || lazyDiskPaths.exists(key);
	}

	public function compilerPath(path:String):String {
		var normalized = normalize(path),
			key = Paths.key(normalized),
			known = compilerPathByDisk.get(key);
		if (known != null)
			return known;
		var root = preferredSourceRoot(normalized);
		if (root == null)
			return path;
		var modulePath = modulePath(root, normalized);
		compilerPathByDisk.set(key, modulePath);
		diskPathByCompiler.set(modulePath, normalized);
		return modulePath;
	}

	/**
	 * The compiler's path of a file under a source root: relative to the root, under its package's directory for a package root
	 * when the file declares the package (`SourceManifestLoader.packagePath`), as the build places it. `text` is the file's, when
	 * the caller has read it.
	 */
	function modulePath(root:String, path:String, ?text:String):String {
		var relative = relativePath(root, path), packageName = packageRootNames.get(Paths.key(root));
		if (packageName == null)
			return relative;
		var source:Null<String> = text != null ? text : try HostFiles.exists(path)
			? HostFiles.readText(path) : null catch (_:Exception) null;
		return SourceManifestLoader.packagePath(relative, packageName, source);
	}

	public function diskPath(path:String):String {
		var known = diskPathByCompiler.get(path);
		if (known != null)
			return known;
		var normalized = Paths.normalize(path);
		known = diskPathByCompiler.get(normalized);
		return known == null ? normalized : known;
	}

	/**
	 * The module the file at `path` is, or would be, holding `source`: null outside every source root. The path need not exist.
	 */
	public function moduleAt(path:String, source:String):Null<String> {
		var normalized = normalize(path), root = preferredSourceRoot(normalized);
		if (root == null)
			return null;
		var relative = relativePath(root, normalized), packageName = packageRootNames.get(Paths.key(root));
		if (packageName != null) {
			// A source that declares the package is under its name wherever it moves to; its old declaration names the old place.
			var declared = ModulePath.declaredPackage(source),
				packaged = declared == packageName || declared.startsWith('$packageName.');
			relative = SourceManifestLoader.packagePath(relative, packageName, packaged ? null : source);
		}
		return ModulePath.fromFile(relative);
	}

	/** The text on disk of every source the workspace may edit, by path: the SDK's bundled packages are not its to change. */
	public function editableSources():Map<String, String> {
		var result:Map<String, String> = [];
		for (key => source in diskSources) {
			var compiler = compilerPathByDisk.get(key);
			if (compiler == null)
				continue;
			var path = diskPath(compiler);
			if (!isBundledSource(path))
				result.set(path, source);
		}
		for (key => disk in lazyDiskPaths) {
			var compiler = compilerPathByDisk.get(key);
			if (compiler == null)
				continue;
			var path = diskPath(compiler);
			if (!isBundledSource(path) && !result.exists(path)) {
				var source:Null<String> = try FileVersion.readSource(disk) catch (_:Exception) null;
				if (source != null)
					result.set(path, source);
			}
		}
		return result;
	}

	/** What follows `directory` in `path`, a path inside it, starting with its separator. */
	public static function pathBelow(path:String, directory:String):String
		return afterKey(path, Paths.key(directory));

	function parseConfiguration(file:String):HaxeProjectConfiguration {
		return file.endsWith(".hxml") ? parseHxml(file) : parseJson(file);
	}

	function parseHxml(file:String, ?visiting:Map<String, Bool>):HaxeProjectConfiguration {
		if (visiting == null)
			visiting = [];
		if (visiting.exists(file))
			throw new InternalError('Cyclic HXML reference: $file');
		visiting.set(file, true);
		var base = Paths.directory(file),
			classPaths:Array<String> = [],
			entries:Array<String> = [],
			defines:Array<String> = [],
			libraries:Array<String> = [],
			words:Array<String> = [];
		for (line in HostFiles.readText(file).split("\n")) {
			var clean = line.trim(), comment = clean.splitOnce("#");
			if (comment != null)
				clean = comment.before.trim();
			if (!clean.isEmpty())
				for (word in Regex.compile("\\s+").unwrap().split(clean))
					words.push(word);
		}
		var index = 0;
		while (index < words.length) {
			var option = words[index++],
				value = index < words.length ? words[index] : null;
			switch option {
				case "-cp", "--class-path":
					if (value != null) {
						classPaths.push(resolve(base, value));
						index++;
					}
				case "-main", "--main":
					if (value != null) {
						entries.push(value);
						index++;
					}
				case "-D", "--define":
					if (value != null) {
						defines.push(value);
						index++;
					}
				case "-lib", "--library":
					if (value != null) {
						libraries.push(value);
						index++;
					}
				// A target the build writes: the directory a file target goes to, or a directory target itself.
				case "-hl", "--hl", "-js", "--js", "-lua", "--lua", "-neko", "--neko", "-python", "--python", "-swf",
					"--swf", "--jvm":
					if (value != null) {
						var directory = Paths.directory(resolve(base, value));
						if (!Paths.equals(directory, normalize(base)))
							outputDirectories.set(Paths.key(directory), true);
						index++;
					}
				case "-cpp", "--cpp", "-cs", "--cs", "-java", "--java", "-php", "--php":
					if (value != null) {
						outputDirectories.set(Paths.key(resolve(base, value)), true);
						index++;
					}
				default:
					if (option.startsWith("-cp="))
						classPaths.push(resolve(base, option.removePrefix("-cp=")));
					else if (option.endsWith(".hxml")) {
						var referenced = parseHxml(resolve(base, option), visiting);
						for (path in referenced.classPaths)
							classPaths.push(path);
						for (entry in referenced.entries)
							entries.push(entry);
						for (define in referenced.defines)
							defines.push(define);
						for (library in referenced.libraries)
							libraries.push(library);
					}
			}
		}
		visiting.remove(file);
		if (classPaths.length == 0)
			classPaths.push(base);
		presumeProjectDirectoryOutputs(base, classPaths);
		return new HaxeProjectConfiguration(file, classPaths, entries, defines, libraries, null, null, null, null, null,
			null, [Paths.join([base, ".haxeon", "queries"])]);
	}

	function parseJson(file:String):HaxeProjectConfiguration {
		if (PackageManifest.isManifestName(Paths.withoutDirectory(file))) {
			// Resolved as the build resolves it, with haxeon.lock, but offline: a dependency missing from the source cache is an
			// error to fix with `haxeon install`, never a download the editor starts. Native artifacts are not built here.
			var resolved = ProjectDiscovery.resolve(file, null, true);
			return configurationFromResolved(file, resolved, true);
		}
		var value = JsonValues.parse(HostFiles.readText(file)),
			base = Paths.directory(file),
			classPaths:Array<String> = [],
			entries:Array<String> = [],
			defines:Array<String> = [],
			libraries:Array<String> = [];
		appendStrings(value, "classPath", item -> classPaths.push(resolve(base, item)));
		appendStrings(value, "classPaths", item -> classPaths.push(resolve(base, item)));
		appendStrings(value, "sourcePaths", item -> classPaths.push(resolve(base, item)));
		appendStrings(value, "main", item -> entries.push(item));
		appendStrings(value, "defines", item -> defines.push(item));
		appendStrings(value, "libraries", item -> libraries.push(item));
		if (classPaths.length == 0)
			classPaths.push(base);
		presumeProjectDirectoryOutputs(base, classPaths);
		return new HaxeProjectConfiguration(file, classPaths, entries, defines, libraries, null, null, null, null, null,
			null, [Paths.join([base, ".haxeon", "queries"])]);
	}

	function configurationFromResolved(file:String, resolved:project.ResolvedProject, recordGlobalState:Bool,
			?extraRoots:ReadonlyArray<String>):HaxeProjectConfiguration {
		#if wasm
		throw new InternalError("Resolved project manifests are not supported on Wasm");
		#else
		var target = Target.parse(resolved.manifest.target),
			layout = new TargetLayout(BuildEnvironment.ofProject(resolved, BuildProfile.Debug, target)),
			inputs = CompilerInputs.of(resolved, layout),
			spelling = new LinkSpelling(Paths.directory(file)),
			roots:Array<String> = [],
			interfaces:Map<String, String> = [],
			projections:Map<String, String> = [],
			sourceFolders:Map<String, Bool> = [];
		// Discovery returns native separators and resolves symbolic links; ownership compares
		// normalized paths in the spelling the editor opened the workspace by.
		function local(path:String):String
			return spelling.respell(normalize(path));
		if (recordGlobalState) {
			outputDirectories.set(Paths.key(local(resolved.generatorDirectory)), true);
			for (value in resolved.packages.packages) {
				var packageRoot = local(value.root);
				outputDirectories.set(Paths.key(resolve(packageRoot, value.manifest.outputDir)), true);
				for (source in value.sources) {
					var directory = Paths.directory(local(source));
					while (directory.byteLength() > packageRoot.byteLength()) {
						declaredSourceDirectories.set(Paths.key(directory), true);
						directory = Paths.directory(directory);
					}
				}
				for (root in value.sourceRoots.map(local))
					if (!Paths.equals(root, packageRoot))
						sourceFolders.set(Paths.key(root), true);
			}
		}
		for (root in inputs.roots.map(local))
			if (roots.indexOf(root) < 0)
				roots.push(root);
		for (root in inputs.packageRoots)
			packageRootNames.set(Paths.key(local(root.path)), root.packageName);
		for (path in inputs.ffiInterfaces)
			interfaces.set(local(path), HostFiles.readText(path));
		for (path in inputs.ffiProjections)
			projections.set(local(path), HostFiles.readText(path));
		// FFI imports are generated by a build; until one has run, their declarations are missing here.
		var ungenerated = 0;
		for (ffi in inputs.generatedFfi) {
			var projectionRoot = ffi.projectionRoot;
			if (!HostFiles.exists(ffi.interfacePath)
				|| (projectionRoot != null && !HostFiles.exists(projectionRoot))) {
				ungenerated++;
				continue;
			}
			interfaces.set(local(ffi.interfacePath), HostFiles.readText(ffi.interfacePath));
			if (projectionRoot != null && roots.indexOf(local(projectionRoot)) < 0)
				roots.push(local(projectionRoot));
		}
		if (recordGlobalState && materializeGenerators && inputs.generatedSources.length > 0)
			GeneratorBuild.materialize(resolved, layout);
		for (gen in inputs.generatedSources) {
			if (HostFiles.exists(gen.outputPath) && roots.indexOf(local(gen.sourceRoot)) < 0)
				roots.push(local(gen.sourceRoot));
		}
		var generatedShaders = ShaderInputs.output(ProjectBuild.outputDirectory(resolved, false), target);
		if (ShaderInputs.roots(resolved).length > 0 && HostFiles.exists(ShaderInputs.sources(generatedShaders)))
			roots.push(local(generatedShaders));
		if (recordGlobalState) {
			// The manifest names the outputs of its source folders exactly; elsewhere build and out are presumed outputs.
			for (root in roots) {
				var rootKey = Paths.key(root);
				if (!sourceFolders.exists(rootKey))
					presumedOutputRoots.set(rootKey, true);
			}
			if (ungenerated > 0)
				errors.push('$file: $ungenerated FFI import(s) have not been generated yet; build the project once ("haxeon build")');
		}
		if (extraRoots != null)
			for (root in extraRoots)
				if (roots.indexOf(root) < 0)
					roots.push(root);
		var interfacePaths = [for (path in interfaces.keys()) path],
			projectionPaths = [for (path in projections.keys()) path];
		std.Comparison.sort(interfacePaths);
		std.Comparison.sort(projectionPaths);
		var ffi = new compiler.ffi.FfiRegistry.FfiConfiguration(compiler.ffi.hxi.HxiInterfaceOrder
			.dependenciesFirst([for (path in interfacePaths)
			{
				path: path,
				text: interfaces.get(path) ?? ""
			}]), [for (path in projectionPaths) {
				path: path, text: projections.get(path) ?? ""
			}]);
		var defines = inputs.defines.concat(compiler.backend.BackendTargets.defines(inputs.target)),
			sourcePackages = recordGlobalState ? inputs.sourcePackages
				: [for (entry in inputs.sourcePackages) if (entry.name != resolved.rootPackage.name) entry],
			documentedPackage = (recordGlobalState
				&& resolved.manifest.documentationRequired) ? resolved.rootPackage.name : null;
		var buildCacheDirectories = [
			Paths.join([ProjectBuild.outputDirectory(resolved, false), ".haxeon", "queries"])
		];
		var projectQueries = Paths.join([Paths.directory(file), ".haxeon", "queries"]);
		if (!Paths.equals(buildCacheDirectories[0], projectQueries))
			buildCacheDirectories.push(projectQueries);
		var dependencyRootKeys:Map<String, Bool> =
			[for (root in inputs.dependencyRoots) Paths.key(local(root)) => true],
			ownRoots = [for (root in roots) if (!dependencyRootKeys.exists(Paths.key(root))) root];
		return new HaxeProjectConfiguration(file, roots,
			recordGlobalState && inputs.entry != null ? [inputs.entry] : [],
			defines, [], ffi, inputs.nullSafety, sourcePackages, documentedPackage, inputs.warnings([]),
			inputs.escapingClosures, buildCacheDirectories,
		#if wasm
		null
		#else
		recordGlobalState && (inputs.entry != null || documentedPackage != null)
			? build.execution.CompilerClient.checkSessionPath(ProjectBuild.outputDirectory(resolved,
			false)) : null
		#end
		, ownRoots);
		#end
	}

	/** A class path that is its configuration's own directory is a project directory, where build and out are presumed outputs. */
	function presumeProjectDirectoryOutputs(base:String, classPaths:Array<String>):Void {
		var baseKey = Paths.key(normalize(base));
		for (classPath in classPaths) {
			var classPathKey = Paths.key(normalize(classPath));
			if (classPathKey == baseKey)
				presumedOutputRoots.set(classPathKey, true);
		}
	}

	function isUnconfiguredRoot(root:String):Bool {
		var key = Paths.key(normalize(root));
		for (unconfigured in unconfiguredSourceRoots)
			if (Paths.key(normalize(unconfigured)) == key)
				return true;
		return false;
	}

	static function isIgnoredScanName(name:String, presumeOutputs:Bool):Bool {
		// Dot-prefixed directories (`.git`, `.next`, `.venv`, `.cache`, `.haxeon`, etc.) cannot be Haxeon packages.
		if (name.startsWith("."))
			return true;
		if (name == "node_modules" || name == "vendor" || name == "__pycache__" || name == "Pods"
			|| name == "DerivedData")
			return true;
		if (presumeOutputs && (name == "build" || name == "out" || name == "target" || name == "dist"
			|| name == "venv"))
			return true;
		return false;
	}

	function loadSources(root:String, sources:EditorSources, isOpen:(String) -> Bool):Void {
		if (!HostFiles.exists(root) || !HostFiles.isDirectory(root)) {
			errors.push('Source root does not exist: $root');
			return;
		}
		var pending = [root],
			pendingHead = 0,
			loaded = 0,
			visitedDirCount = 0,
			visitedEntryCount = 0,
			capped = false,
			// The files the walk found and has not read yet, in the order it found them.
			found:Array<FoundSource> = [],
			unconfigured = isUnconfiguredRoot(root),
			presumeOutputs = presumedOutputRoots.exists(Paths.key(normalize(root))),
			visitedDirs:Map<String, Bool> = [];
		while (pendingHead < pending.length && loaded < MAX_SOURCE_FILES_PER_ROOT && !capped) {
			if (unconfigured && visitedDirCount >= UNCONFIGURED_MAX_DIRS) {
				capped = true;
				break;
			}
			var directory = pending[pendingHead++];
			if (pendingHead >= 128 && pendingHead * 2 >= pending.length) {
				pending.splice(0, pendingHead);
				pendingHead = 0;
			}
			if (directory == null)
				break;
			var canonicalDir = try Paths.key(normalize(HostFiles.fullPath(directory))) catch (_:Exception)
				Paths.key(normalize(directory));
			if (visitedDirs.exists(canonicalDir))
				continue;
			visitedDirs.set(canonicalDir, true);
			visitedDirCount++;
			var entries = listEntries(directory);
			if (entries == null)
				continue;
			for (entry in entries) {
				var name = entry.name;
				if (loaded >= MAX_SOURCE_FILES_PER_ROOT)
					break;
				if (unconfigured && visitedEntryCount >= UNCONFIGURED_MAX_ENTRIES) {
					capped = true;
					break;
				}
				visitedEntryCount++;
				var path = normalize(Paths.join([directory, name])),
					pathKey = Paths.key(path);
				if (outputDirectories.exists(pathKey))
					continue;
				if (isIgnoredScanName(name, presumeOutputs) && !declaredSourceDirectories.exists(pathKey))
					continue;
				// The listing knows what an entry is; only a link's target has to be asked for.
				var isDir = entry.kind == EntryKind.Directory;
				if (!isDir && entry.kind != EntryKind.File)
					isDir = try HostFiles.isDirectory(path) catch (_:Exception) continue;
				if (isDir)
					pending.push(path);
				else if (name.endsWith(".hx")) {
					var preferred = preferredSourceRootByKey(pathKey);
					if (preferred == null || !Paths.equals(preferred, root))
						continue;
					if (entry.kind != EntryKind.File && !HostFiles.exists(path))
						continue;
					found.push({path: path, pathKey: pathKey});
					// Read at the limit, so that only files that load count towards it.
					if (found.length >= MAX_SOURCE_FILES_PER_ROOT - loaded) {
						loaded += registerOrReadFoundSources(root, found, sources, isOpen);
						found.truncate(0);
					}
				}
			}
		}
		loaded += registerOrReadFoundSources(root, found, sources, isOpen);
		if (PeakProbe.on())
			PeakProbe.mark("lsp-loaded-sources",
				"root=" + root + " files=" + loaded + " dirs=" + visitedDirCount + (capped ? " capped=1" : ""));
		if (loaded >= MAX_SOURCE_FILES_PER_ROOT)
			errors.push('Source scan limit reached below $root');
	}

	/** The entries of `directory` by name, or null when it cannot be listed. */
	static function listEntries(directory:String):Null<Array<Entry>>
		return switch Files.list(Path.of(directory)) {
			case Ok(entries):
				entries.sort((left, right) -> std.Comparison.compare(left.name, right.name));
				entries;
			case Err(_): null;
		}

	/**
	 * Plain source roots derive module identity purely from their relative path, so their unopened files are registered
	 * lazily without reading disk bytes upfront. Package-scoped roots still read headers so `package` placement is exact.
	 */
	function registerOrReadFoundSources(root:String, found:Array<FoundSource>, sources:EditorSources,
			isOpen:(String) -> Bool):Int {
		if (found.length == 0)
			return 0;
		if (packageRootNames.exists(Paths.key(root)))
			return readFoundSources(root, found, sources, isOpen);
		var loaded = 0;
		for (entry in found) {
			var path = entry.path,
				pathKey = entry.pathKey,
				compilerPath = relativePath(root, path),
				existing = diskPathByCompiler.get(compilerPath);
			if (existing != null && !Paths.equals(existing, path)) {
				errors.push('Conflicting module identity $compilerPath: $existing and $path');
				continue;
			}
			var previous = compilerPathByDisk.get(pathKey);
			if (previous != null && previous != compilerPath) {
				diskPathByCompiler.remove(previous);
				sources.remove(previous);
			}
			lazyDiskPaths.set(pathKey, path);
			compilerPathByDisk.set(pathKey, compilerPath);
			diskPathByCompiler.set(compilerPath, path);
			if (!isOpen(path))
				sources.updateLazy(compilerPath, path);
			loaded++;
		}
		return loaded;
	}

	/**
	 * Loads the files a scan of `root` found, returning how many it loaded: their texts are read on several threads where there
	 * are any, and then taken in the order found, so what the workspace holds and reports does not depend on the scheduling.
	 */
	function readFoundSources(root:String, found:Array<FoundSource>, sources:EditorSources,
			isOpen:(String) -> Bool):Int {
		var texts:Array<Null<String>> = [for (_ in found) null];
		Parallel.forEachWith(found.length, Parallel.defaultThreads(), () -> 0, (index, _) -> {
			texts[index] = try FileVersion.readSource(found[index].path) catch (_:Exception) null;
		});
		var loaded = 0;
		for (index in 0...found.length) {
			var source = texts[index];
			if (source == null)
				continue;
			var path = found[index].path,
				pathKey = found[index].pathKey,
				compilerPath = modulePath(root, path, source),
				existing = diskPathByCompiler.get(compilerPath);
			if (existing != null && !Paths.equals(existing, path)) {
				errors.push('Conflicting module identity $compilerPath: $existing and $path');
				continue;
			}
			var previous = compilerPathByDisk.get(pathKey);
			if (previous != null && previous != compilerPath) {
				diskPathByCompiler.remove(previous);
				sources.remove(previous);
			}
			diskSources.set(pathKey, source);
			compilerPathByDisk.set(pathKey, compilerPath);
			diskPathByCompiler.set(compilerPath, path);
			if (!isOpen(path))
				sources.update(compilerPath, source, path);
			loaded++;
		}
		return loaded;
	}

	function preferredSourceRoot(path:String):Null<String>
		return preferredSourceRootByKey(Paths.key(path));

	function preferredSourceRootByKey(candidate:String):Null<String> {
		var result:Null<String> = null;
		for (index in 0...sourceRoots.length) {
			var root = sourceRoots[index];
			if (Paths.keyContains(sourceRootKeys[index],
				candidate) && (result == null || root.byteLength() > result.byteLength()))
				result = root;
		}
		return result;
	}

	/**
	 * Whether the file at `path` is here only because the implicit configuration brings the SDK's packages: names resolve in it,
	 * but it is not the workspace's to diagnose. A package's dependencies come with it, from outside `bundledPackages` too (the
	 * compiler's own sources, in a checkout).
	 */
	public function isBundledSource(path:String):Bool {
		var implicit = implicitConfiguration, directory = bundledPackages;
		if (implicit == null || directory == null)
			return false;
		var normalized = normalize(path);
		if (workspaceOwns(normalized))
			return false;
		if (contains(normalize(directory), normalized))
			return true;
		for (classPath in implicit.classPaths)
			if (contains(classPath, normalized))
				return true;
		return false;
	}

	function workspaceOwns(path:String):Bool {
		var candidate = Paths.key(path);
		for (root in workspaceRootPaths)
			if (Paths.keyContains(Paths.key(root), candidate))
				return true;
		return false;
	}

	static function appendStrings(value:JsonValue, field:String, append:(String) -> Void):Void {
		var found = value.field(field);
		if (found == null)
			return;
		var text = found.asText();
		if (text != null)
			append(text);
		else
			for (item in found.asList() ?? []) {
				var entry = item.asText();
				if (entry != null)
					append(entry);
			}
	}

	/** The directories an `initialize` request with `params` opens, as `Paths.normalize` spells them. */
	public static function workspaceRoots(params:Dynamic):Array<String> {
		var result:Array<String> = [],
			folders:Dynamic = DynamicAccess.field(params, "workspaceFolders");
		if (folders is Array)
			for (folder in cast(folders, Array<Dynamic>)) {
				var uri:Dynamic = DynamicAccess.field(folder, "uri");
				if (uri is String)
					result.push(uriPath(cast uri));
			}
		var root:Dynamic = DynamicAccess.field(params, "rootUri");
		if (result.length == 0 && (root is String))
			result.push(uriPath(cast root));
		return result;
	}

	static function resolve(base:String, path:String):String
		return normalize(Paths.isAbsolute(path) ? path : Paths.join([base, path]));

	static function contains(root:String, path:String):Bool
		return Paths.keyContains(Paths.key(root), Paths.key(path));

	static function relativePath(root:String, path:String):String {
		var normalized = Paths.normalize(path),
			rootKey = Paths.key(root),
			pathKey = Paths.key(normalized);
		if (pathKey.startsWith(rootKey)) {
			if (rootKey.endsWith("/"))
				return afterKey(normalized, rootKey);
			if (pathKey != rootKey && pathKey.removePrefix(rootKey).startsWith("/"))
				return afterKey(normalized, rootKey).removePrefix("/");
		}
		return normalized;
	}

	static function longestOwningPath(configuration:HaxeProjectConfiguration, candidateKey:String):Int {
		var result = -1;
		for (index in 0...configuration.classPathKeys.length)
			if (Paths.keyContains(configuration.classPathKeys[index], candidateKey))
				result = Math.max(result, configuration.classPaths[index].byteLength()).toInt();
		return result;
	}

	static function uriPath(uri:String):String
		return normalize(FileUri.toPath(uri));

	static function normalize(path:String):String
		return Paths.normalize(HostFiles.absolutePath(path));
}

/**
	Maps a path with its symbolic links resolved back into the spelling of an anchor directory: the deepest
	ancestor of the anchor whose resolved form contains the path names it. A path outside every ancestor keeps
	its resolved form.
 **/
private class LinkSpelling {
	final ancestors:Array<{spelled:String, resolved:String, resolvedKey:String}> = [];

	public function new(anchor:String) {
		// A Windows drive ends the walk: "D:" names the current directory on drive D, not the drive's root, so resolving it
		// would map the drive to wherever the process happens to run.
		for (ancestor in Path.of(anchor).ancestors()) {
			var directory = ancestor.toString();
			if (Regex.compile("^[A-Za-z]:/?$").unwrap().isMatch(directory))
				break;
			if (HostFiles.exists(directory)) {
				var resolved = Paths.normalize(HostFiles.fullPath(directory));
				if (resolved != directory)
					ancestors.push({spelled: directory, resolved: resolved, resolvedKey: Paths.key(resolved)});
			}
		}
	}

	public function respell(path:String):String {
		var normalized = Paths.normalize(path),
			pathKey = Paths.key(normalized);
		for (ancestor in ancestors)
			if (pathKey == ancestor.resolvedKey)
				return ancestor.spelled;
			else if (Paths.keyContains(ancestor.resolvedKey, pathKey))
				return ancestor.spelled + afterKey(normalized, ancestor.resolved);
		return normalized;
	}
}

/**
	`path` after as many code points as `key` holds, `key` being the `Paths.key` of the start of `path`: folding case can
	change how many bytes a code point takes.
 **/
internal function afterKey(path:String, key:String):String {
	var index = path.startIndex();
	for (_ in 0...key.codePointCount())
		index = path.indexAfter(index);
	return path.slice(index);
}
