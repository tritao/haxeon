package build.native;

import compiler.core.Paths;
import platform.HostFiles;
import std.regex.Regex;

/** Finds project-local C headers that can affect one source action. */
class NativeDependencyScanner {
	public static function dependencies(source:String, includeDirs:Array<String>):Array<String> {
		var found:Map<String, Bool> = [],
			active:Map<String, Bool> = [],
			result:Array<String> = [];
		scan(HostFiles.fullPath(source), includeDirs, found, active, result);
		std.Comparison.sort(result);
		return result;
	}

	static function scan(file:String, includeDirs:Array<String>, found:Map<String, Bool>, active:Map<String, Bool>,
			result:Array<String>):Void {
		var canonical = Paths.normalize(HostFiles.fullPath(file));
		if (active.exists(canonical) || !HostFiles.exists(canonical) || HostFiles.isDirectory(canonical))
			return;
		active.set(canonical, true);
		var includePattern = Regex.compile("^\\s*#\\s*include\\s*[<\"]([^\">]+)[\">]").unwrap();
		for (line in HostFiles.readText(canonical).split("\n")) {
			var directive = includePattern.find(line);
			if (directive != null) {
				var included = directive.group(1) ?? "",
					resolved = resolve(canonical, included, includeDirs);
				if (resolved != null && !found.exists(resolved)) {
					found.set(resolved, true);
					result.push(resolved);
					scan(resolved, includeDirs, found, active, result);
				}
			}
		}
		active.remove(canonical);
	}

	static function resolve(source:String, included:String, includeDirs:Array<String>):Null<String> {
		var candidates = [Paths.join([Paths.directory(source), included])];
		for (directory in includeDirs)
			candidates.push(Paths.join([directory, included]));
		for (candidate in candidates) {
			var normalized = Paths.normalize(candidate);
			if (HostFiles.exists(normalized) && !HostFiles.isDirectory(normalized))
				return Paths.normalize(HostFiles.fullPath(normalized));
		}
		return null;
	}
}
