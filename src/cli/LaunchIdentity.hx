package cli;

import build.execution.ContentDigestCache;
import compiler.core.Paths;
import compiler.core.TextDigest;
import sys.FileSystem;
import sys.io.File;

/**
 * What a launch plan runs, as one digest (`haxeon run --launch-plan`, its `identity`): the program's module, the executable that
 * runs it, and every shared library in the directories its library path names. Two launches with the same identity run the
 * same code, so a caller can keep what a program made under it (a generated artifact, say) and reuse it until the identity
 * changes. Files are read through the persistent content digest cache, so an unchanged library is not hashed again.
 */
class LaunchIdentity {
	/** The identity of running `module` with `command`, which loads the shared libraries in `libraryDirectories`. */
	public static function of(command:String, module:Null<String>, libraryDirectories:Array<String>):String {
		var digests = new ContentDigestCache(true), lines = ["haxeon-launch-identity-v1"];
		lines.push("command " + digests.file(command));
		if (module != null)
			lines.push("module " + moduleIdentity(module, digests));
		var seen:Map<String, Bool> = [];
		for (directory in libraryDirectories) {
			if (seen.exists(directory) || !FileSystem.exists(directory) || !FileSystem.isDirectory(directory))
				continue;
			seen.set(directory, true);
			var names = [for (name in FileSystem.readDirectory(directory)) if (isSharedLibrary(name)) name];
			names.sort(Reflect.compare);
			for (name in names) {
				var path = Paths.join([directory, name]);
				if (!FileSystem.isDirectory(path))
					lines.push('library $path ${digests.file(path)}');
			}
		}
		digests.save();
		return TextDigest.sha256(lines.join("\n"));
	}

	/** A module's build id when the build wrote one beside it (the digest of the whole module), else the digest of its bytes. */
	static function moduleIdentity(module:String, digests:ContentDigestCache):String {
		var buildId = module + ".build-id";
		return FileSystem.exists(buildId) ? StringTools.trim(File.getContent(buildId)) : digests.file(module);
	}

	/** A shared library's file name, as the native publish step copies them: `.so` (versioned too), `.dylib`, `.dll`, `.hdll`. */
	public static function isSharedLibrary(name:String):Bool
		return StringTools.endsWith(name, ".so") || (name.contains(".so.") && !name.startsWith(".so."))
			|| StringTools.endsWith(name, ".dylib")
			|| StringTools.endsWith(name, ".dll") || StringTools.endsWith(name, ".hdll");
}
