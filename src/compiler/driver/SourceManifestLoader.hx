package compiler.driver;

import compiler.Compiler;
import compiler.core.InternalError;
import compiler.driver.CompilerRequest.PackageSourceRoot;
import compiler.modules.ModulePath;
import sys.FileSystem;
import sys.io.File;

/** A source root as every file under it is matched: its canonical path with a trailing slash, and the package its files belong to, if any. */
private typedef ResolvedRoot = {
	final prefix:String;
	final packagePrefix:Null<String>;
}

/** Where the loader puts a file of the manifest: its module, its path as the module sees it, its physical path, and whether it is package code. */
typedef SourcePlace = {
	final module:String;
	final path:String;
	final physical:String;
	final packageCode:Bool;
}

/**
 * Where a session's loads placed the manifest's files (`SourcePlace`), by the path the request names each file by, and back from
 * the path its module sees: the next load of the same roots places only the files new to it, and removes the modules of the
 * files the manifest no longer names.
 */
class SourcePlaces {
	final byFile:Map<String, SourcePlace> = [];
	final files:Map<String, String> = [];

	/** The files the last load placed, which a load that does not name one again removes (`leftSince`). */
	var loaded:Map<String, Bool> = [];

	public function new() {}

	public function get(file:String):Null<SourcePlace>
		return byFile.get(file);

	public function add(file:String, place:SourcePlace):Void {
		byFile.set(file, place);
		files.set(place.path, file);
	}

	/**
	 * Takes `current`, the files a load placed, as the manifest, and returns the modules of the files the last load placed that
	 * this one did not, sorted: they left the program, unless another file of this load gives the module (a file moved
	 * between roots that keeps its module's name).
	 */
	public function leftSince(current:Map<String, Bool>):Array<String> {
		var kept:Map<String, Bool> = [], left:Array<String> = [];
		for (file in current.keys()) {
			var place = byFile.get(file);
			if (place != null)
				kept.set(place.module, true);
		}
		for (file in loaded.keys()) {
			var place = byFile.get(file);
			if (current.exists(file) || place == null)
				continue;
			byFile.remove(file);
			if (files.get(place.path) == file)
				files.remove(place.path);
			if (!kept.exists(place.module))
				left.push(place.module);
		}
		loaded = current;
		left.sort(Reflect.compare);
		return left;
	}

	/** The manifest's file, as the request names it, whose module sees it as `path` (`SourceFile.path`); null for none. */
	public function file(path:String):Null<String>
		return files.get(path);
}

/** Places the files of one manifest by its source roots, which it resolves once (`SourceManifestLoader.load`). */
class SourcePlacer {
	final roots:Array<ResolvedRoot>;
	final packageRoots:Array<ResolvedRoot>;
	final dependencies:Array<ResolvedRoot>;

	public function new(roots:Array<String>, ?packageRoots:Array<PackageSourceRoot>,
			?dependencyRoots:Array<String>) {
		var scoped = packageRoots ?? [];
		this.roots = SourceManifestLoader.resolve(roots);
		this.packageRoots = SourceManifestLoader.resolve([for (root in scoped) root.path],
			[for (root in scoped) root.packageName]);
		dependencies = SourceManifestLoader.resolve(dependencyRoots ?? []);
	}

	/** Where the file at `path`, holding `source`, goes. */
	public function place(path:String, source:String):SourcePlace {
		var physical = SourceManifestLoader.canonicalPath(path),
			located = SourceManifestLoader.locate(path, physical, roots, packageRoots, source);
		return {
			module: ModulePath.fromFile(located),
			path: located,
			physical: physical,
			packageCode: SourceManifestLoader.dependencyCode(physical, roots, packageRoots, dependencies)
		};
	}
}

/** Loads a deterministic explicit source manifest into a compiler instance. */
@:allow(compiler.driver.SourcePlacer)
class SourceManifestLoader {
	/**
	 * `dependencyRoots`: the roots whose files are a dependency's, package code (`ModuleState.packageCode`). `places`, a session's,
	 * keeps where each file went for the next load of the same roots, which then places only the files new to it.
	 */
	public static function load(compiler:Compiler, roots:Array<String>, paths:Array<String>,
			?packageRoots:Array<PackageSourceRoot>,
			?readSource:(String) -> Null<String>, ?dependencyRoots:Array<String>, ?places:SourcePlaces):Void {
		var ordered = paths.copy(),
			placer = new SourcePlacer(roots, packageRoots, dependencyRoots),
			current = "";
		ordered.sort(Reflect.compare);
		var placed:Map<String, Bool> = [];
		// One handler for the whole manifest: entering a try costs an allocation.
		try {
			for (path in ordered) {
				current = path;
				var source = readSource == null ? File.getContent(path) : readSource(path);
				if (source == null)
					continue;
				placed.set(path, true);
				var place = places == null ? null : places.get(path);
				if (place == null) {
					place = placer.place(path, source);
					if (places != null)
						places.add(path, place);
				}
				compiler.update(place.path, source, place.module, place.physical, place.packageCode);
			}
		} catch (error:haxe.Exception) {
			throw new InternalError("Could not load compiler source " + current + ": " + Std.string(error));
		}
		// The manifest is the program's list of files, not the session's identity: a file it no longer names leaves the program
		// as though the session had never loaded it.
		if (places != null)
			for (name in places.leftSince(placed))
				compiler.removeModule(name);
	}

	/**
	 * The path of a source file as its module sees it: relative to the source root it is under, the innermost one when roots
	 * nest (`tests` and `tests/compiler`): a file under the inner root declares its package from there. A file and a root match
	 * however each is written (relative to the working directory, absolute, with `.` or `..` segments), so a file given
	 * by absolute path under a relative root still resolves to its module.
	 */
	public static function projectPath(path:String, roots:Array<String>, ?packageRoots:Array<PackageSourceRoot>):String
		return locate(path, canonicalPath(path), resolve(roots),
			resolve(packageRoots == null ? [] : [for (root in packageRoots) root.path],
			packageRoots == null ? [] : [for (root in packageRoots) root.packageName]), readable(path));

	/** The text of the file at `path`, or null when there is none to read. */
	static function readable(path:String):Null<String>
		return try (FileSystem.exists(path)
			&& !FileSystem.isDirectory(path)) ? File.getContent(path) : null catch (_:haxe.Exception) null;

	/** The roots in `paths` resolved once, so that placing each of many files does not canonicalize every root again. */
	static function resolve(paths:Array<String>, ?packageNames:Array<String>):Array<ResolvedRoot> {
		var result:Array<ResolvedRoot> = [];
		for (index in 0...paths.length) {
			var prefix = canonicalPath(paths[index]);
			if (!StringTools.endsWith(prefix, "/"))
				prefix += "/";
			result.push({
				prefix: prefix,
				packagePrefix: packageNames == null ? null : packageNames[index].split(".").join("/") + "/"
			});
		}
		return result;
	}

	/**
	 * The path of a file `relative` to a source root whose files belong to `packageName`, as its module sees it: a file is the
	 * module its package declaration names (`ModulePath.inPackageRoot`), so one that declares the package is under the package's
	 * directory, whether the root holds that directory (`ui/Button.hx`) or is it (`Button.hx`), and one that declares no package
	 * is where it is. Without its `source`, under the package's directory.
	 */
	public static function packagePath(relative:String, packageName:String, ?source:String):String
		return scopedPath(relative, packageName.split(".").join("/") + "/", source);

	static function scopedPath(relative:String, packagePrefix:String, source:Null<String>):String {
		var packaged = packagedPath(relative, packagePrefix);
		if (source == null || packaged == relative)
			return packaged;
		var relativeName = ModulePath.fromFile(relative),
			packageName = packagePrefix.substr(0, packagePrefix.length - 1).split("/").join(".");
		return ModulePath.inPackageRoot(relativeName, packageName, ModulePath.declaredPackage(source)) == relativeName
			? relative : packaged;
	}

	static function packagedPath(relative:String, packagePrefix:String):String
		return StringTools.startsWith(relative, packagePrefix) ? relative : packagePrefix + relative;

	/**
	 * The innermost of `roots` holding `canonicalFile`, or null. Roots nest (a package whose root is `.` holds a program's `src`
	 * below it), and the deepest root holding a file names its module, as a file belongs to the package whose root is nearest.
	 * The first of equally deep roots wins.
	 */
	static function innermost(canonicalFile:String, roots:Array<ResolvedRoot>):Null<ResolvedRoot> {
		var found:Null<ResolvedRoot> = null;
		for (root in roots)
			if (StringTools.startsWith(canonicalFile, root.prefix)
				&& (found == null || root.prefix.length > found.prefix.length))
				found = root;
		return found;
	}

	/**
	 * Whether the innermost root holding the file, among the program's `roots`, its `packageRoots` and the `dependencies`, is
	 * one of `dependencies`: whether the file is a dependency's code.
	 */
	static function dependencyCode(canonicalFile:String, roots:Array<ResolvedRoot>, packageRoots:Array<ResolvedRoot>,
			dependencies:Array<ResolvedRoot>):Bool {
		var dependency = innermost(canonicalFile, dependencies);
		if (dependency == null)
			return false;
		var own = innermost(canonicalFile, roots), packaged = innermost(canonicalFile, packageRoots);
		// A root the program and a dependency share is the dependency's, as a file under any dependency root was before roots
		// nested.
		return (own == null || own.prefix.length <= dependency.prefix.length)
			&& (packaged == null || packaged.prefix.length <= dependency.prefix.length);
	}

	/**
	 * The file's path relative to the innermost root holding it: a package root's under its package's directory when the file of
	 * `source` declares the package (`scopedPath`).
	 */
	static function locate(path:String, canonicalFile:String, roots:Array<ResolvedRoot>,
			packageRoots:Array<ResolvedRoot>, source:Null<String>):String {
		var packaged = innermost(canonicalFile, packageRoots), plain = innermost(canonicalFile, roots);
		// A package root wins over a plain root at the same place.
		if (packaged != null && (plain == null || packaged.prefix.length >= plain.prefix.length)) {
			var packagePrefix = packaged.packagePrefix;
			if (packagePrefix == null)
				throw new InternalError('Package source root "${packaged.prefix}" is missing a package prefix');
			return scopedPath(canonicalFile.substring(packaged.prefix.length, canonicalFile.length), packagePrefix,
				source);
		}
		if (plain != null)
			return canonicalFile.substring(plain.prefix.length, canonicalFile.length);
		return normalizePath(path);
	}

	/** An absolute path with forward slashes and no `.` or `..` segments; a path that does not exist is resolved against the working directory too. */
	static function canonicalPath(path:String):String {
		var normalized = normalizePath(path);
		return normalizePath(haxe.io.Path.normalize(haxe.io.Path.isAbsolute(normalized)
			? normalized : FileSystem.absolutePath(normalized)));
	}

	static function normalizePath(path:String):String
		return path.indexOf("\\") < 0 ? path : path.split("\\").join("/");
}
