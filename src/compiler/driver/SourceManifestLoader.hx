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
@:nullSafety(Strict)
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

/** Loads a deterministic explicit source manifest into a compiler instance. */
@:nullSafety(Strict)
class SourceManifestLoader {
	/**
	 * `dependencyRoots`: the roots whose files are a dependency's, package code (`ModuleState.packageCode`). `places`, a session's,
	 * keeps where each file went for the next load of the same roots, which then places only the files new to it.
	 */
	public static function load(compiler:Compiler, roots:Array<String>, paths:Array<String>,
			?packageRoots:Array<PackageSourceRoot>,
			?readSource:String->Null<String>, ?dependencyRoots:Array<String>, ?places:SourcePlaces):Void {
		var ordered = paths.copy(),
			resolvedPackages = resolve(packageRoots == null ? [] : [for (root in packageRoots) root.path],
				packageRoots == null ? [] : [for (root in packageRoots) root.packageName]),
			resolvedRoots = resolve(roots),
			dependencies = resolve(dependencyRoots == null ? [] : dependencyRoots),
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
					var physical = canonicalPath(path),
						located = locate(path, physical, resolvedRoots, resolvedPackages);
					place = {
						module: ModulePath.fromFile(located),
						path: located,
						physical: physical,
						packageCode: within(physical, dependencies)
					};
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
			packageRoots == null ? [] : [for (root in packageRoots) root.packageName]));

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
	 * The path of a file `relative` to a source root whose files belong to `packageName`: under the package's directory, whether
	 * the root holds that directory (`ui/Button.hx`) or is it (`Button.hx`).
	 */
	public static function packagePath(relative:String, packageName:String):String
		return packagedPath(relative, packageName.split(".").join("/") + "/");

	static function packagedPath(relative:String, packagePrefix:String):String
		return StringTools.startsWith(relative, packagePrefix) ? relative : packagePrefix + relative;

	static function within(canonicalFile:String, roots:Array<ResolvedRoot>):Bool {
		for (root in roots)
			if (StringTools.startsWith(canonicalFile, root.prefix))
				return true;
		return false;
	}

	static function locate(path:String, canonicalFile:String, roots:Array<ResolvedRoot>,
			packageRoots:Array<ResolvedRoot>):String {
		for (root in packageRoots)
			if (StringTools.startsWith(canonicalFile, root.prefix)) {
				var packagePrefix = root.packagePrefix;
				if (packagePrefix == null)
					throw new InternalError('Package source root "${root.prefix}" is missing a package prefix');
				return packagedPath(canonicalFile.substring(root.prefix.length, canonicalFile.length),
					packagePrefix);
			}
		var owner:Null<ResolvedRoot> = null;
		for (root in roots)
			if (StringTools.startsWith(canonicalFile, root.prefix)
				&& (owner == null || root.prefix.length > owner.prefix.length))
				owner = root;
		return owner == null ? normalizePath(path) : canonicalFile.substring(owner.prefix.length, canonicalFile.length);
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
