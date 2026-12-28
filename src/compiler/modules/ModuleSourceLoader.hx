package compiler.modules;

import compiler.core.FileVersion;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.core.UsageError;
import sys.FileSystem;

/** A root of a loader (`ModuleSourceLoader.roots`). */
private typedef SourceRoot = {
	path:String,
	keyPath:String,
	packagePrefix:Null<String>,
	prefixNames:Array<String>,
	isStandardLibrary:Bool,
	packageCode:Bool,
	excludedSubdir:Null<String>
}

/** A root that holds a module (`ModuleSourceLoader.holding`): the root's full path, the package it is scoped to, if any, and the module's file. */
typedef HeldModule = {
	final root:String;
	final packageName:Null<String>;
	final path:String;
	final standard:Bool;
}

/** Lazily materializes source modules from configured filesystem roots. */
class ModuleSourceLoader {
	/**
	 * Each root, and whether its modules are package code (`ModuleState.packageCode`): the standard library's or a dependency's.
	 * `prefixNames` are the names of `packagePrefix`.
	 */
	final roots:Array<SourceRoot> = [];
	// Names no root holds a module for. Import resolution asks for the same missing names (a declaration path, then each
	// parent) many times, each a file probe in every root. A copy starts empty, so each compile request probes again.
	final missing:Map<String, Bool> = [];
	// Directory listings, read once per loader: every probe looks a module's path up in them, a name at a time, which is
	// case-exact on every filesystem and builds no path for a name that is not there. Null marks a path that is not a readable
	// directory. Like `missing`, a copy starts empty.
	final listings:Map<String, Null<DirectoryListing>> = [];

	/** How many directories this loader has listed, for tests. */
	public var listingReads(default, null):Int = 0;

	public function new() {}

	/** `dependency`: the root holds a dependency's sources, which are package code. */
	public function addRoot(path:String, dependency = false):Void {
		var normalized = directoryRoot(path, "Source root");
		addRootMapping(normalized, null, false, dependency);
	}

	/** Register the compiler-owned standard library root; sources loaded from it carry trusted provenance. */
	public function addStandardLibraryRoot(path:String):Void {
		var normalized = directoryRoot(path, "Standard library source root");
		var compat = normalized + "/compat";
		var hasCompat = FileSystem.exists(compat) && FileSystem.isDirectory(compat);
		addRootMapping(normalized, null, true, true, hasCompat ? "compat" : null);
		if (hasCompat)
			addRootMapping(directoryRoot(compat, "Standard library compatibility source root"), null, true, true, null);
	}

	/**
	 * The portable package that ships beside the standard library (`lib/portable` next to `stdlib`), which both builds of the compiler
	 * compile. It is part of the standard library for every purpose, and absent in a checkout that has not got it.
	 */
	public function addPortableLibraryRoot(standardLibraryPath:String):Void {
		var trimmed = standardLibraryPath;
		while (trimmed.length > 1 && (StringTools.endsWith(trimmed, "/") || StringTools.endsWith(trimmed, "\\")))
			trimmed = trimmed.substr(0, trimmed.length - 1);
		var portable = haxe.io.Path.join([haxe.io.Path.directory(trimmed), "lib", "portable"]);
		if (FileSystem.exists(portable) && FileSystem.isDirectory(portable))
			addStandardLibraryRoot(portable);
	}

	public function addPackageRoot(packageName:String, path:String, dependency = false):Void {
		if (packageName == null || packageName.length == 0)
			throw new InternalError("Package source root requires a package name");
		var normalized = directoryRoot(path, "Package source root");
		addRootMapping(normalized, packageName, false, dependency);
	}

	function addRootMapping(path:String, packagePrefix:Null<String>, isStandardLibrary:Bool, packageCode:Bool,
			excludedSubdir:Null<String> = null):Void {
		var keyPath = Paths.key(path);
		for (root in roots)
			if (root.keyPath == keyPath && root.packagePrefix == packagePrefix) {
				root.isStandardLibrary = root.isStandardLibrary || isStandardLibrary;
				root.packageCode = root.packageCode || packageCode;
				if (excludedSubdir != null)
					root.excludedSubdir = excludedSubdir;
				return;
			}
		roots.push({
			path: path,
			keyPath: keyPath,
			packagePrefix: packagePrefix,
			prefixNames: packagePrefix == null ? [] : packagePrefix.split("."),
			isStandardLibrary: isStandardLibrary,
			packageCode: packageCode,
			excludedSubdir: excludedSubdir
		});
		missing.clear();
		listings.clear();
	}

	/**
	 * The module `name`, read from the one root that holds it. A module held by two roots is an error: which file wins would
	 * depend on the order of the roots, and a file added to an earlier root would silently replace the module.
	 */
	public function load(name:String, modules:Map<String, ModuleState>):Null<ModuleState> {
		if (modules.exists(name))
			return modules.get(name);
		if (missing.exists(name))
			return null;
		var segments = name.split(".");
		var found:Null<{path:String, text:String, standard:Bool, packageCode:Bool}> = null;
		for (root in roots) {
			if (found != null) {
				if (found.standard)
					break;
				if (root.isStandardLibrary)
					continue;
			}
			var held = heldBy(root, segments, name);
			if (held == null)
				continue;
			var path = held.path, text = held.text;
			// The standard library overrides Haxe's std by design, so a second copy beside it is not a second root.
			if (found != null && !Paths.equals(found.path, path) && !found.standard && !root.isStandardLibrary)
				throw new InternalError('Module "$name" is in two source roots: ${found.path} and $path');
			if (found == null)
				found = {path: path, text: text, standard: root.isStandardLibrary, packageCode: root.packageCode};
		}
		if (found == null) {
			missing.set(name, true);
			return null;
		}
		var state = new ModuleState(name, new SourceFile(found.path, found.text, found.standard));
		state.packageCode = found.packageCode;
		modules.set(name, state);
		return state;
	}

	/** The file `root` holds the module `name`, of names `segments`, in, or null. */
	function heldBy(root:SourceRoot, segments:Array<String>, name:String):Null<{path:String, text:String}> {
		var path:Null<String> = null, stripped = false;
		if (root.packagePrefix == null)
			path = modulePath(root.path, segments, 0, root.excludedSubdir);
		else if (inPackage(segments, root.prefixNames)) {
			path = modulePath(root.path, segments, 0, root.excludedSubdir);
			if (path == null) {
				path = modulePath(root.path, segments, root.prefixNames.length, root.excludedSubdir);
				stripped = path != null;
			}
		}
		if (path == null)
			return null;
		var text = FileVersion.readSource(path);
		// A file is the module its package declaration names: under a package-scoped root, "Runner.hx" declaring
		// `package app` is app.Runner, not a root-package Runner that a plain root would also reach; and one declaring no
		// package is Runner alone (`ModulePath.inPackageRoot`), not app.Runner as well.
		return declaresOther(text, packageOf(name)) || (stripped && !scopedAs(text, segments, root.prefixNames, name))
			? null : {path: path, text: text};
	}

	/**
	 * Every root that holds the module `name`, with its file: `load` takes one of them, or finds the name ambiguous. For a compiler
	 * with the roots of several programs, which asks what each program's own roots give it (`Compiler.rootsHolding`).
	 */
	public function holding(name:String):Array<HeldModule> {
		var segments = name.split("."), result:Array<HeldModule> = [];
		for (root in roots) {
			var held = heldBy(root, segments, name);
			if (held != null)
				result.push({
					root: root.path,
					packageName: root.packagePrefix,
					path: held.path,
					standard: root.isStandardLibrary
				});
		}
		return result;
	}

	/** Uses a private loader so diagnostic searches cannot populate the build’s lookup caches. */
	public function visitSources(matches:(String) -> Bool, visit:(ModuleState) -> Void):Void {
		var seen:Map<String, ModuleState> = [];
		var loader = copy();
		for (root in loader.roots)
			loader.visitDirectory(root.path, "", root.packagePrefix, matches, seen, visit, [], root.excludedSubdir);
	}

	function visitDirectory(directory:String, packageName:String, packageRoot:Null<String>, matches:(String) -> Bool,
			seen:Map<String, ModuleState>, visit:(ModuleState) -> Void, ancestors:Array<String>,
			excludedSubdir:Null<String> = null):Void {
		var real = Paths.key(FileSystem.fullPath(directory));
		if (ancestors.indexOf(real) >= 0)
			return;
		var entries = listing(directory);
		if (entries == null)
			return;
		ancestors.push(real);
		var packageSegment = ~/^[a-z_][a-zA-Z0-9_]*$/,
			moduleFile = ~/^([a-zA-Z_][a-zA-Z0-9_]*)\.hx$/,
			prefix = packageName.length == 0 ? "" : packageName + ".";
		for (entry in entries.order) {
			var path = directory + "/" + entry;
			if (packageSegment.match(entry) && FileSystem.isDirectory(path)) {
				if (packageName.length == 0 && excludedSubdir != null && entry == excludedSubdir)
					continue;
				visitDirectory(path, prefix + entry, packageRoot, matches, seen, visit, ancestors, null);
			} else if (entry != "import.hx" && moduleFile.match(entry) && !FileSystem.isDirectory(path)) {
				var relative = prefix + moduleFile.matched(1);
				var names = packageRoot == null ? [relative] : [packageRoot + "." + relative];
				if (packageRoot != null && StringTools.startsWith(relative, packageRoot + "."))
					names.push(relative);
				try {
					if (!matches(sys.io.File.getContent(path)))
						continue;
					for (name in names)
						if (!seen.exists(name)) {
							var state = load(name, seen);
							if (state != null)
								visit(state);
						}
				} catch (_:haxe.Exception) {
					// An inaccessible, changing or shadowed file cannot provide a reliable suggestion.
				}
			}
		}
		ancestors.pop();
	}

	/**
	 * The name of each module the standard library roots hold whose source is `available`, sorted, whether or not this
	 * build loads it.
	 */
	public function standardModuleNames(available:(SourceFile) -> Bool):Array<String> {
		var seen:Map<String, ModuleState> = [], names:Array<String> = [], loader = copy();
		for (root in loader.roots)
			if (root.isStandardLibrary && root.packagePrefix == null)
				loader.visitDirectory(root.path, "", null, _ -> true, seen, state -> if (available(state.source))
					names.push(state.name), [], root.excludedSubdir);
		names.sort(Reflect.compare);
		return names;
	}

	/**
	 * Whether the file at `path` is under a standard library root: a standard library module an editor or a lint opens as a
	 * document of its own is still the standard library's.
	 */
	public function isStandardLibraryFile(path:String):Bool {
		if (!FileSystem.exists(path))
			return false;
		var file = Paths.key(FileSystem.fullPath(path));
		for (root in roots)
			if (root.isStandardLibrary && Paths.keyContains(root.keyPath, file))
				return true;
		return false;
	}

	/** Whether a standard library root holds module `name`, whether or not this build loads it. */
	public function isStandardModule(name:String):Bool {
		var segments = name.split(".");
		for (root in roots)
			if (root.isStandardLibrary && root.packagePrefix == null) {
				var path = modulePath(root.path, segments, 0, root.excludedSubdir);
				if (path != null && !declaresOther(FileVersion.readSource(path), packageOf(name)))
					return true;
			}
		return false;
	}

	/** Materialize all source modules directly contained by a package. */
	public function loadPackage(packageName:String, modules:Map<String, ModuleState>):Array<String> {
		var result:Array<String> = [];
		var prefix = packageName.length == 0 ? "" : packageName + ".";
		for (moduleName in modules.keys())
			if (StringTools.startsWith(moduleName, prefix)) {
				var nestedName = moduleName.substr(prefix.length);
				if (nestedName.length > 0 && nestedName.indexOf(".") < 0)
					result.push(moduleName);
			}
		for (root in roots) {
			var relativePackage:Null<String> = packageName;
			if (root.packagePrefix != null) {
				var prefix = root.packagePrefix + ".";
				if (packageName == root.packagePrefix)
					relativePackage = "";
				else if (StringTools.startsWith(packageName, prefix))
					relativePackage = packageName.substr(prefix.length);
				else
					continue;
			}
			var directory = root.path;
			if (relativePackage != null && relativePackage.length > 0) {
				var names = relativePackage.split(".");
				var resolved = packageDirectory(root.path, names, 0, names.length, root.excludedSubdir);
				if (resolved == null)
					continue;
				directory = resolved;
			}
			var listing = listing(directory);
			if (listing == null)
				continue;
			for (entry in listing.order) {
				if (!StringTools.endsWith(entry, ".hx") || entry == "import.hx")
					continue;
				var basename = entry.substring(0, entry.length - 3);
				if (basename.length == 0)
					continue;
				var moduleName = packageName.length == 0 ? basename : packageName + "." + basename;
				if (!modules.exists(moduleName)) {
					var path = directory + "/" + entry,
						text = FileVersion.readSource(path);
					if (declaresOther(text, packageName)
						|| (root.packagePrefix != null && relativePackage != packageName
						&& !scopedAs(text, moduleName.split("."), root.prefixNames, moduleName)))
						continue;
					var state = new ModuleState(moduleName, new SourceFile(path, text, root.isStandardLibrary));
					state.packageCode = root.packageCode;
					modules.set(moduleName, state);
				}
				if (result.indexOf(moduleName) < 0)
					result.push(moduleName);
			}
		}
		result.sort(Reflect.compare);
		return result;
	}

	/**
	 * Whether the file of `text`, found under a package-scoped root of the package `prefixNames` by the names of `segments` after
	 * them, is the module `name` (`ModulePath.inPackageRoot`): only when its declaration names the package.
	 */
	static function scopedAs(text:String, segments:Array<String>, prefixNames:Array<String>, name:String):Bool
		return ModulePath.inPackageRoot(segments.slice(prefixNames.length).join("."), prefixNames.join("."),
			ModulePath.declaredPackage(text)) == name;

	/** Whether `text` declares a package other than `expected` (a file without a declaration is taken as written). */
	static function declaresOther(text:String, expected:String):Bool {
		var declared = ModulePath.declaredPackage(text);
		return declared.length > 0 && declared != expected;
	}

	static function packageOf(moduleName:String):String {
		var dot = moduleName.lastIndexOf(".");
		return dot < 0 ? "" : moduleName.substring(0, dot);
	}

	/** The entries of a directory, listed at most once per loader; null when it is missing, not a directory or unreadable. */
	function listing(directory:String):Null<DirectoryListing> {
		if (listings.exists(directory))
			return listings.get(directory);
		var result:Null<DirectoryListing> = null;
		if (FileSystem.exists(directory) && FileSystem.isDirectory(directory)) {
			listingReads++;
			try {
				var order = FileSystem.readDirectory(directory);
				var names:Map<String, Bool> = [];
				for (entry in order)
					names.set(entry, true);
				result = {order: order, names: names};
			} catch (_:haxe.Exception) {}
		}
		listings.set(directory, result);
		return result;
	}

	/**
	 * The file of the module named by `segments` from `start` on (its package's names, then its own) under `root`, or null. Each
	 * name is looked up in its directory's listing, so a name that differs only in case is not there on any filesystem.
	 */
	function modulePath(root:String, segments:Array<String>, start:Int,
			excludedSubdir:Null<String> = null):Null<String> {
		var last = segments.length - 1;
		if (start > last)
			return null;
		var directory = packageDirectory(root, segments, start, last, excludedSubdir, false);
		if (directory == null)
			return null;
		var file = segments[last] + ".hx", entries = listing(directory);
		return entries != null && entries.names.exists(file) ? directory + "/" + file : null;
	}

	/** The directory of the package named by `segments[start...end]` under `root`, or null; `root` itself when that is empty. */
	function packageDirectory(root:String, segments:Array<String>, start:Int, end:Int,
			excludedSubdir:Null<String> = null, verifyLeaf:Bool = true):Null<String> {
		var current = root;
		for (index in start...end) {
			if (index == start && excludedSubdir != null && segments[index] == excludedSubdir)
				return null;
			var entries = listing(current);
			if (entries == null || !entries.names.exists(segments[index]))
				return null;
			current += "/" + segments[index];
		}
		return !verifyLeaf || listing(current) != null ? current : null;
	}

	/** Whether the module named by `segments` is in the package named by `names`, or in one inside it. */
	static function inPackage(segments:Array<String>, names:Array<String>):Bool {
		if (segments.length <= names.length)
			return false;
		for (index in 0...names.length)
			if (segments[index] != names[index])
				return false;
		return true;
	}

	/** What tells this loader's roots from another's. */
	public function rootsIdentity():String
		return [
			for (root in roots)
				root.path + "|" + (root.packagePrefix ?? "") + "|" + (root.packageCode ? "1" : "0")
		].join("\n");

	public function copy():ModuleSourceLoader {
		var result = new ModuleSourceLoader();
		for (root in roots)
			result.roots.push({
				path: root.path,
				keyPath: root.keyPath,
				packagePrefix: root.packagePrefix,
				prefixNames: root.prefixNames,
				isStandardLibrary: root.isStandardLibrary,
				packageCode: root.packageCode,
				excludedSubdir: root.excludedSubdir
			});
		return result;
	}

	/** `path` as a root, full and without a trailing separator, or an error naming it as `what` when it is not a directory. */
	static function directoryRoot(path:String, what:String):String {
		// Checked first: the full path of a missing directory is null.
		if (!FileSystem.exists(path) || !FileSystem.isDirectory(path))
			throw new UsageError('$what "$path" is not a directory');
		var result = Paths.normalize(FileSystem.fullPath(path));
		while (result.length > 1 && StringTools.endsWith(result, "/"))
			result = result.substring(0, result.length - 1);
		return result;
	}
}

/** A directory's entries in readDirectory order, with a name set for case-exact membership tests. */
private typedef DirectoryListing = {
	final order:Array<String>;
	final names:Map<String, Bool>;
}
