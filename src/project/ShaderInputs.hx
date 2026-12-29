package project;

import platform.HostFiles;
import compiler.core.Paths;
import platform.Target;
import platform.TargetLayout;

/** The project's user-authored shader directories and the generated module root. */
class ShaderInputs {
	public static function roots(project:ResolvedProject):Array<String> {
		var roots = [];
		for (item in project.packages.packages)
			for (path in packageRoots(item))
				if (roots.indexOf(path) < 0)
					roots.push(path);
		return roots;
	}

	/** The shader directories of one package: a `shaders` directory in any of its source roots. */
	public static function packageRoots(item:ResolvedPackage):Array<String>
		return [for (sourceRoot in item.sourceRoots) {
			var path = Paths.join([sourceRoot, "shaders"]);
			if (HostFiles.exists(path) && HostFiles.isDirectory(path))
				path;
		}];

	public static function output(buildRoot:String, target:Target):String
		return Paths.join([buildRoot, TargetLayout.directoryFor(target), "generated"]);

	public static function sources(output:String):String
		return Paths.join([output, "shaders.sources"]);

	public static function dependencies(output:String):String
		return Paths.join([output, "shaders.dependencies"]);
}
