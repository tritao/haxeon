import std.build.CodeIdentity;
import std.fs.Files;
import std.fs.Path;

// std.build.CodeIdentity.mappedLibraries: the loaded libraries are listed on Linux, Windows and macOS, each once, sorted and
// filtered by name; Wasm has none. The exit code is the first check that failed.

function main():Int {
	final all = CodeIdentity.mappedLibraries("");
	#if wasm
	return all.length == 0 ? 42 : 1;
	#else
	if (all.length == 0)
		return 2;
	final seen = Map<String, Bool>();
	for (path in all) {
		if (path == "" || seen.exists(path) || Files.metadata(path).isErr())
			return 3;
		seen.set(path, true);
	}
	// The collector's and VM's own code is a file like any other, so filtering by a listed name finds it.
	final name = Path.of(all[0]).name(),
		named = CodeIdentity.mappedLibraries(name);
	if (named.length == 0 || named.indexOf(all[0]) < 0)
		return 5;
	for (path in named)
		if (!Path.of(path).name().startsWith(name))
			return 6;
	if (CodeIdentity.mappedLibraries("no-such-library-").length != 0)
		return 7;
	if (CodeIdentity.loadedLibrariesContent("no-such-library-") != null)
		return 8;
	final content = CodeIdentity.loadedLibrariesContent(name);
	if (content == null || content != CodeIdentity.loadedLibrariesContent(name))
		return 9;
	return 42;
	#end
}
