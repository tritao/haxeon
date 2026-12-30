import compiler.core.Paths;
import compiler.driver.CompilerRequest.PackageSourceRoot;
import compiler.driver.SourceManifestLoader;
import std.fs.Files;

/** A source file belongs to the same module however the file and its root are written. */
class SourceManifestPathMain {
	static function expect(actual:String, expected:String, label:String):Void {
		if (actual != expected)
			throw '$label: expected "$expected", got "$actual"';
	}

	static function main():Void {
		var cwd = Paths.removeTrailingSlashes(Paths.normalize(Files.workingDirectory().toString())),
			root = "tests/programs";
		expect(SourceManifestLoader.projectPath("tests/programs/add.hx", [root]), "add.hx",
			"relative file, relative root");
		expect(SourceManifestLoader.projectPath(cwd + "/tests/programs/add.hx", [root]), "add.hx",
			"absolute file, relative root");
		expect(SourceManifestLoader.projectPath("tests/programs/add.hx", [cwd + "/tests/programs"]), "add.hx",
			"relative file, absolute root");
		expect(SourceManifestLoader.projectPath(cwd + "/tests/programs/add.hx", [cwd + "/tests/programs"]), "add.hx",
			"absolute file, absolute root");
		expect(SourceManifestLoader.projectPath("./tests/../tests/programs/pkg/Util.hx", ["tests/./programs/"]),
			"pkg/Util.hx", "dot segments");
		expect(SourceManifestLoader.projectPath("tests\\programs\\pkg\\Util.hx", [root]), "pkg/Util.hx", "backslashes");
		// A file outside every root keeps its own (normalized) path.
		expect(SourceManifestLoader.projectPath("elsewhere/Other.hx", [root]), "elsewhere/Other.hx",
			"outside every root");
		// A root that is only a prefix of a directory name is not that directory.
		expect(SourceManifestLoader.projectPath("tests/programs-extra/x.hx", [root]), "tests/programs-extra/x.hx",
			"sibling with a shared prefix");
		// Nested roots: a file belongs to the innermost root that holds it, in whichever order the roots are given; a file under
		// only the outer root keeps its path from there.
		expect(SourceManifestLoader.projectPath("tests/programs/pkg/Util.hx", [root, "tests/programs/pkg"]), "Util.hx",
			"inner root listed second");
		expect(SourceManifestLoader.projectPath("tests/programs/pkg/Util.hx", ["tests/programs/pkg", root]), "Util.hx",
			"inner root listed first");
		expect(SourceManifestLoader.projectPath("tests/programs/add.hx", [root, "tests/programs/pkg"]), "add.hx",
			"file under the outer root only");
		// A package root puts its files under the package, unless their path already starts with it, and wins over a plain root
		// that holds it.
		var packages:Array<PackageSourceRoot> = [{path: "tests/programs/pkg", packageName: "lib.util"}];
		expect(SourceManifestLoader.projectPath("tests/programs/pkg/Util.hx", [root], packages), "lib/util/Util.hx",
			"package root adds its package");
		expect(SourceManifestLoader.projectPath(cwd + "/tests/programs/pkg/lib/util/Util.hx", [root], packages),
			"lib/util/Util.hx",
			"package root keeps a path already under the package");
		expect(SourceManifestLoader.projectPath("tests/programs/add.hx", [root], packages), "add.hx",
			"file outside the package root");
		// Nested roots: the innermost root holding a file names its module, in either order and whatever kind of root it is.
		expect(SourceManifestLoader.projectPath("tests/programs/pkg/Util.hx", [root, "tests/programs/pkg"]), "Util.hx",
			"inner root after an outer one");
		expect(SourceManifestLoader.projectPath("tests/programs/pkg/Util.hx", ["tests/programs/pkg", root]), "Util.hx",
			"inner root before an outer one");
		var outerPackage:Array<PackageSourceRoot> = [{path: root, packageName: "lib"}];
		expect(SourceManifestLoader.projectPath("tests/programs/pkg/Util.hx", ["tests/programs/pkg"], outerPackage),
			"Util.hx",
			"a plain root inside a package root");
		// A file is the module its package declaration names: `add.hx` declares none, so the package does not prefix it.
		expect(SourceManifestLoader.projectPath("tests/programs/add.hx", ["tests/programs/pkg"], outerPackage),
			"add.hx",
			"a file of the outer package root that declares no package");
		println("PASS: source files resolve to their module under relative and absolute roots");
	}
}
