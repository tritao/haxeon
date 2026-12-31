package compiler.modules;

import compiler.core.DiskFiles;
import compiler.core.FileVersion;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.QualifiedName;
import compiler.core.Source.SourceFile;
import compiler.core.UsageError;
import std.regex.Regex;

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
typedef CachedSourceEntry = {
	final module:String;
	final path:String;
	final text:String;
}

typedef ExportedDeclSummary = {
	final name:String;
	final isClass:Bool;
	final isInterface:Bool;
	final isAbstract:Bool;
	final isType:Bool;
	final isFunction:Bool;
}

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
	final stdlibDirectories:Map<String, Bool> = [];

	/** How many directories this loader has listed, for tests. */
	public var listingReads(default, null):Int = 0;

	/**
	 * Optional demand-driven workspace source providers (used by the LSP so closed workspace files are read
	 * on demand with their exact compiler/physical paths instead of eagerly populating `compiler.modules`).
	 */
	public var lazySourceProvider:Null<(String) -> Null<{path:String, text:String, physicalPath:Null<String>}>> = null;

	public var lazyPackageProvider:Null<(String) -> Array<String>> = null;
	public var lazyAllModulesProvider:Null<() -> Array<String>> = null;

	public function new() {}

	/** `dependency`: the root holds a dependency's sources, which are package code. */
	public function addRoot(path:String, dependency = false):Void {
		var normalized = directoryRoot(path, "Source root");
		addRootMapping(normalized, null, false, dependency);
	}

	/** Register the compiler-owned standard library root; sources loaded from it carry trusted provenance. */
	public function addStandardLibraryRoot(path:String):Void {
		var normalized = directoryRoot(path, "Standard library source root");
		addRootMapping(normalized, null, true, true);
	}

	public function addPackageRoot(packageName:String, path:String, dependency = false):Void {
		if (packageName == null || packageName.isEmpty())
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
		stdlibDirectories.clear();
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
		var provider = lazySourceProvider;
		if (provider != null) {
			var provided = provider(name);
			if (provided != null) {
				var isStd = isStandardLibraryFile(provided.physicalPath ?? provided.path);
				var state = new ModuleState(name,
					new SourceFile(provided.path, provided.text, isStd, provided.physicalPath));
				state.packageCode = isStd;
				modules.set(name, state);
				return state;
			}
		}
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
		var allProvider = loader.lazyAllModulesProvider;
		if (allProvider != null)
			for (moduleName in allProvider())
				if (!seen.exists(moduleName)) {
					var state = loader.load(moduleName, seen);
					if (state != null && matches(state.source.text))
						visit(state);
				}
		for (root in loader.roots)
			loader.visitDirectory(root.path, "", root.packagePrefix, matches, seen, visit, [], root.excludedSubdir);
	}

	static final PACKAGE_SEGMENT = Regex.compile("^[a-z_][a-zA-Z0-9_]*$").unwrap();
	static final MODULE_FILE = Regex.compile("^([a-zA-Z_][a-zA-Z0-9_]*)\\.hx$").unwrap();

	/**
	 * Session-persistent cache split by root provenance and shared across `copy()` snapshots:
	 * - Standard library and dependency package roots (`isStandardLibrary || packageCode`) are immutable for the
	 *   lifetime of the configured roots, so their file list and texts are cached once.
	 * - Mutable workspace roots are re-walked on demand (so files created or deleted on disk by `git` or codegen
	 *   are always seen) and each file's text is validated against `DiskFiles.status` before reuse.
	 * - Lazily parsed export summaries are keyed by exact `(path, text)`, so edits always invalidate stale entries.
	 */
	var sourceCache:{
		immutableFiles:Null<Array<CachedSourceEntry>>,
		mutableTexts:Map<String, {mtime:Float, size:Int, text:String}>,
		exportsByPath:Map<String, {text:String, items:Array<ExportedDeclSummary>}>
	} = {
		immutableFiles: null,
		mutableTexts: [],
		exportsByPath: []
	};

	public function invalidateMutableCache(?path:String):Void {
		if (path == null) {
			sourceCache.mutableTexts.clear();
			return;
		}
		var key = Paths.key(path);
		sourceCache.mutableTexts.remove(key);
		sourceCache.exportsByPath.remove(path);
	}

	function cachedImmutableFiles():Array<CachedSourceEntry> {
		var files = sourceCache.immutableFiles;
		if (files != null)
			return files;
		var built:Array<CachedSourceEntry> = [],
			seen:Map<String, Bool> = [],
			loader = copy();
		for (root in loader.roots)
			if (root.isStandardLibrary || root.packageCode)
				loader.scanDirectoryTexts(root.path, "", root.packagePrefix, seen, (moduleName, path, content) -> {
					built.push({module: moduleName, path: path, text: content});
				}, [], root.excludedSubdir, false);
		sourceCache.immutableFiles = built;
		return built;
	}

	/**
	 * Visits every source file across configured roots without allocating `ModuleState`s.
	 * Mutable workspace roots are walked fresh (with `FileStamp`-validated text reuse) so external disk edits are
	 * never stale; immutable stdlib/dependency roots come from the session cache with zero I/O.
	 */
	public function forEachSourceFile(visit:(CachedSourceEntry) -> Void):Void {
		var seen:Map<String, Bool> = [],
			hasMutable = false;
		for (root in roots)
			if (!root.isStandardLibrary && !root.packageCode) {
				hasMutable = true;
				break;
			}
		if (hasMutable) {
			var loader = copy();
			for (root in loader.roots)
				if (!root.isStandardLibrary && !root.packageCode)
					loader.scanDirectoryTexts(root.path, "", root.packagePrefix, seen, (moduleName, path, content) -> {
						visit({module: moduleName, path: path, text: content});
					}, [], root.excludedSubdir, true);
		}
		for (entry in cachedImmutableFiles())
			if (!seen.exists(entry.module)) {
				seen.set(entry.module, true);
				visit(entry);
			}
	}

	public function peekCachedExports(path:String, text:String):Null<Array<ExportedDeclSummary>> {
		var hit = sourceCache.exportsByPath.get(path);
		return hit != null && hit.text == text ? hit.items : null;
	}

	public function cachedExports(path:String, text:String,
			compute:() -> Array<ExportedDeclSummary>):Array<ExportedDeclSummary> {
		var hit = sourceCache.exportsByPath.get(path);
		if (hit != null && hit.text == text)
			return hit.items;
		var items = compute();
		sourceCache.exportsByPath.set(path, {text: text, items: items});
		return items;
	}

	/**
	 * Single-pass pre-filter: returns true if any identifier in `wanted` appears immediately after a declaration
	 * keyword (`class`, `struct`, `interface`, `enum`, `abstract`, `typedef`, `function`). Runs in O(text.length)
	 * regardless of how many unresolved names are being looked up.
	 */
	public static function mayDeclareAnyName(text:String, wanted:Map<String, Bool>):Bool {
		var bytes = text.utf8Bytes(), textLen = bytes.length, i = 0;
		while (i < textLen) {
			var ch = bytes.get(i);
			if (!isExportIdentStart(ch)) {
				if (ch == '/'.code && i + 1 < textLen) {
					var next = bytes.get(i + 1);
					if (next == '/'.code) {
						i = skipLineComment(bytes, i + 2, textLen);
						continue;
					}
					if (next == '*'.code) {
						i = skipBlockComment(bytes, i + 2, textLen);
						continue;
					}
				}
				i++;
				continue;
			}
			var start = i;
			i++;
			while (i < textLen && isExportIdentChar(bytes.get(i)))
				i++;
			if (!isDeclKeywordBytes(bytes, start, i))
				continue;
			var nextPos = skipForwardSpacesAndComments(bytes, i, textLen);
			if (nextPos >= textLen || !isExportIdentStart(bytes.get(nextPos)))
				continue;
			var nameEnd = nextPos + 1;
			while (nameEnd < textLen && isExportIdentChar(bytes.get(nameEnd)))
				nameEnd++;
			var buf = new std.text.StringBuilder();
			for (k in nextPos...nameEnd) buf.appendChar(bytes.get(k));
			var name = buf.toString();
			if (wanted.exists(name))
				return true;
			i = nameEnd;
		}
		return false;
	}

	static function skipLineComment(bytes:std.text.Utf8Bytes, from:Int, textLen:Int):Int {
		var i = from;
		while (i < textLen && bytes.get(i) != '\n'.code)
			i++;
		return i < textLen ? i + 1 : textLen;
	}

	static function skipBlockComment(bytes:std.text.Utf8Bytes, from:Int, textLen:Int):Int {
		var i = from;
		while (i + 1 < textLen) {
			if (bytes.get(i) == '*'.code && bytes.get(i + 1) == '/'.code)
				return i + 2;
			i++;
		}
		return textLen;
	}

	static function skipForwardSpacesAndComments(bytes:std.text.Utf8Bytes, pos:Int, textLen:Int):Int {
		var cursor = pos;
		while (cursor < textLen) {
			var ch = bytes.get(cursor);
			if (ch == ' '.code || ch == '\t'.code || ch == '\n'.code || ch == '\r'.code) {
				cursor++;
				continue;
			}
			if (ch == '/'.code && cursor + 1 < textLen) {
				var next = bytes.get(cursor + 1);
				if (next == '/'.code) {
					cursor = skipLineComment(bytes, cursor + 2, textLen);
					continue;
				}
				if (next == '*'.code) {
					cursor = skipBlockComment(bytes, cursor + 2, textLen);
					continue;
				}
			}
			break;
		}
		return cursor;
	}

	static function isDeclKeywordBytes(bytes:std.text.Utf8Bytes, start:Int, end:Int):Bool {
		var len = end - start;
		return switch len {
			case 4:
				bytes.get(start) == 'e'.code && bytes.get(start + 1) == 'n'.code
					&& bytes.get(start + 2) == 'u'.code && bytes.get(start + 3) == 'm'.code;
			case 5:
				bytes.get(start) == 'c'.code && bytes.get(start + 1) == 'l'.code
					&& bytes.get(start + 2) == 'a'.code && bytes.get(start + 3) == 's'.code
					&& bytes.get(start + 4) == 's'.code;
			case 6:
				bytes.get(start) == 's'.code && bytes.get(start + 1) == 't'.code
					&& bytes.get(start + 2) == 'r'.code && bytes.get(start + 3) == 'u'.code
					&& bytes.get(start + 4) == 'c'.code && bytes.get(start + 5) == 't'.code;
			case 7:
				bytes.get(start) == 't'.code && bytes.get(start + 1) == 'y'.code
					&& bytes.get(start + 2) == 'p'.code && bytes.get(start + 3) == 'e'.code
					&& bytes.get(start + 4) == 'd'.code && bytes.get(start + 5) == 'e'.code
					&& bytes.get(start + 6) == 'f'.code;
			case 8:
				(bytes.get(start) == 'f'.code && bytes.get(start + 1) == 'u'.code
					&& bytes.get(start + 2) == 'n'.code && bytes.get(start + 3) == 'c'.code
					&& bytes.get(start + 4) == 't'.code && bytes.get(start + 5) == 'i'.code
					&& bytes.get(start + 6) == 'o'.code && bytes.get(start + 7) == 'n'.code)
					|| (bytes.get(start) == 'a'.code && bytes.get(start + 1) == 'b'.code
					&& bytes.get(start + 2) == 's'.code && bytes.get(start + 3) == 't'.code
					&& bytes.get(start + 4) == 'r'.code && bytes.get(start + 5) == 'a'.code
					&& bytes.get(start + 6) == 'c'.code && bytes.get(start + 7) == 't'.code);
			case 9:
				bytes.get(start) == 'i'.code && bytes.get(start + 1) == 'n'.code
					&& bytes.get(start + 2) == 't'.code && bytes.get(start + 3) == 'e'.code
					&& bytes.get(start + 4) == 'r'.code && bytes.get(start + 5) == 'f'.code
					&& bytes.get(start + 6) == 'a'.code && bytes.get(start + 7) == 'c'.code
					&& bytes.get(start + 8) == 'e'.code;
			default: false;
		};
	}

	static inline function isExportIdentStart(ch:Int):Bool
		return (ch >= 'a'.code && ch <= 'z'.code) || (ch >= 'A'.code && ch <= 'Z'.code) || ch == '_'.code;

	static inline function isExportIdentChar(ch:Int):Bool
		return isExportIdentStart(ch) || (ch >= '0'.code && ch <= '9'.code);

	function readMutableText(path:String):String {
		var key = Paths.key(path),
			mtime = try DiskFiles.modifiedSeconds(path) catch (_:Exception) -1.0,
			size = mtime >= 0.0 ? (try DiskFiles.size(path) catch (_:Exception) -1) : -1,
			cached = sourceCache.mutableTexts.get(key);
		if (cached != null && mtime >= 0.0 && size >= 0 && cached.mtime == mtime && cached.size == size)
			return cached.text;
		var text = DiskFiles.readText(path);
		if (mtime >= 0.0 && size >= 0)
			sourceCache.mutableTexts.set(key, {mtime: mtime, size: size, text: text});
		return text;
	}

	function scanDirectoryTexts(directory:String, packageName:String, packageRoot:Null<String>,
			seen:Map<String, Bool>, visit:(String, String, String) -> Void, ancestors:Array<String>,
			excludedSubdir:Null<String>, mutableRoot:Bool):Void {
		var real = Paths.key(DiskFiles.fullPath(directory));
		if (ancestors.indexOf(real) >= 0)
			return;
		var entries = listing(directory);
		if (entries == null)
			return;
		ancestors.push(real);
		var prefix = packageName.isEmpty() ? "" : packageName + ".";
		for (entry in entries.order) {
			var path = directory + "/" + entry;
			if (PACKAGE_SEGMENT.isMatch(entry) && DiskFiles.isDirectory(path)) {
				if (packageName.isEmpty() && excludedSubdir != null && entry == excludedSubdir)
					continue;
				scanDirectoryTexts(path, prefix + entry, packageRoot, seen, visit, ancestors, null, mutableRoot);
			} else if (entry != "import.hx" && MODULE_FILE.isMatch(entry) && !DiskFiles.isDirectory(path)) {
				var relative = prefix + entry.removeSuffix(".hx");
				var names = packageRoot == null ? [relative] : [packageRoot + "." + relative];
				if (packageRoot != null && relative.startsWith(packageRoot + "."))
					names.push(relative);
				var missing = false;
				for (name in names)
					if (!seen.exists(name))
						missing = true;
				if (!missing)
					continue;
				var content = try (mutableRoot ? readMutableText(path) : DiskFiles.readText(path))
					catch (_:Exception) continue;
				for (name in names)
					if (!seen.exists(name)) {
						seen.set(name, true);
						visit(name, path, content);
					}
			}
		}
		ancestors.pop();
	}

	function visitDirectory(directory:String, packageName:String, packageRoot:Null<String>, matches:(String) -> Bool,
			seen:Map<String, ModuleState>, visit:(ModuleState) -> Void, ancestors:Array<String>,
			excludedSubdir:Null<String> = null):Void {
		var real = Paths.key(DiskFiles.fullPath(directory));
		if (ancestors.indexOf(real) >= 0)
			return;
		var entries = listing(directory);
		if (entries == null)
			return;
		ancestors.push(real);
		var prefix = packageName.isEmpty() ? "" : packageName + ".";
		for (entry in entries.order) {
			var path = directory + "/" + entry;
			if (PACKAGE_SEGMENT.isMatch(entry) && DiskFiles.isDirectory(path)) {
				if (packageName.isEmpty() && excludedSubdir != null && entry == excludedSubdir)
					continue;
				visitDirectory(path, prefix + entry, packageRoot, matches, seen, visit, ancestors, null);
			} else if (entry != "import.hx" && MODULE_FILE.isMatch(entry) && !DiskFiles.isDirectory(path)) {
				var relative = prefix + entry.removeSuffix(".hx");
				var names = packageRoot == null ? [relative] : [packageRoot + "." + relative];
				if (packageRoot != null && relative.startsWith(packageRoot + "."))
					names.push(relative);
				try {
					if (!matches(DiskFiles.readText(path)))
						continue;
					for (name in names)
						if (!seen.exists(name)) {
							var state = load(name, seen);
							if (state != null)
								visit(state);
						}
				} catch (_:Exception) {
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
		std.Comparison.sort(names);
		return names;
	}

	/**
	 * Whether the file at `path` is under a standard library root: a standard library module an editor or a lint opens as a
	 * document of its own is still the standard library's.
	 */
	public function isStandardLibraryFile(path:String):Bool {
		var directory = Paths.directory(path);
		if (!directory.isEmpty()) {
			var dirKey = Paths.key(directory), cached = stdlibDirectories.get(dirKey);
			if (cached != null)
				return cached && DiskFiles.exists(path);
			if (DiskFiles.exists(directory) && DiskFiles.isDirectory(directory)) {
				var resolvedDir = Paths.key(DiskFiles.fullPath(directory)), inStdlib = false;
				for (root in roots)
					if (root.isStandardLibrary && Paths.keyContains(root.keyPath, resolvedDir)) {
						inStdlib = true;
						break;
					}
				stdlibDirectories.set(dirKey, inStdlib);
				if (!inStdlib)
					return false;
			}
		}
		if (!DiskFiles.exists(path))
			return false;
		var file = Paths.key(DiskFiles.fullPath(path));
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
		var prefix = packageName.isEmpty() ? "" : packageName + ".";
		for (moduleName in modules.keys())
			if (moduleName.startsWith(prefix)) {
				var nestedName = moduleName.removePrefix(prefix);
				if (!nestedName.isEmpty() && !nestedName.contains("."))
					result.push(moduleName);
			}
		var pkgProvider = lazyPackageProvider;
		if (pkgProvider != null)
			for (moduleName in pkgProvider(packageName)) {
				if (!modules.exists(moduleName))
					load(moduleName, modules);
				if (modules.exists(moduleName) && result.indexOf(moduleName) < 0)
					result.push(moduleName);
			}
		for (root in roots) {
			var relativePackage:Null<String> = packageName;
			if (root.packagePrefix != null) {
				var prefix = root.packagePrefix + ".";
				if (packageName == root.packagePrefix)
					relativePackage = "";
				else if (packageName.startsWith(prefix))
					relativePackage = packageName.removePrefix(prefix);
				else
					continue;
			}
			var directory = root.path;
			if (relativePackage != null && !relativePackage.isEmpty()) {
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
				if (!entry.endsWith(".hx") || entry == "import.hx")
					continue;
				var basename = entry.removeSuffix(".hx");
				if (basename.isEmpty())
					continue;
				var moduleName = packageName.isEmpty() ? basename : packageName + "." + basename;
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
		std.Comparison.sort(result);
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
		return !declared.isEmpty() && declared != expected;
	}

	static function packageOf(moduleName:String):String {
		return QualifiedName.parentOrEmpty(moduleName);
	}

	/** The entries of a directory, listed at most once per loader; null when it is missing, not a directory or unreadable. */
	function listing(directory:String):Null<DirectoryListing> {
		if (listings.exists(directory))
			return listings.get(directory);
		var result:Null<DirectoryListing> = null;
		if (DiskFiles.exists(directory) && DiskFiles.isDirectory(directory)) {
			listingReads++;
			try {
				var order = DiskFiles.readDirectory(directory);
				var names:Map<String, Bool> = [];
				for (entry in order)
					names.set(entry, true);
				result = {order: order, names: names};
			} catch (_:Exception) {}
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
		result.lazySourceProvider = lazySourceProvider;
		result.lazyPackageProvider = lazyPackageProvider;
		result.lazyAllModulesProvider = lazyAllModulesProvider;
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
		if (!DiskFiles.exists(path) || !DiskFiles.isDirectory(path))
			throw new UsageError('$what "$path" is not a directory');
		var result = Paths.normalize(DiskFiles.fullPath(path));
		while (result.byteLength() > 1 && result.endsWith("/"))
			result = result.removeSuffix("/");
		return result;
	}
}

/** A directory's entries in readDirectory order, with a name set for case-exact membership tests. */
private typedef DirectoryListing = {
	final order:Array<String>;
	final names:Map<String, Bool>;
}
