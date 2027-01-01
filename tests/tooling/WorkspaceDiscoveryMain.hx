import compiler.core.Paths;
import platform.HostFiles;
import platform.HostSystem;
import runtime.SystemRandom;
import std.fs.FileTree;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.process.Command;
import std.process.Environment;
import workspace.EditorSources;
import workspace.FileUri;
import workspace.ProjectWorkspace;

/**
 * The language server's scan of a workspace, over enough files that they are read on several threads: every source is loaded
 * with its own text, links to directories are followed once, and module conflicts and package roots come out the same.
 */
class WorkspaceDiscoveryMain {
	/** The parameters of an `initialize` request that opens the folder at `uri`. */
	static function rootParams(uri:String):JsonValue
		return JsonValue.Object(JsonObject.of([new JsonField("rootUri", JsonValue.Text(uri))]));

	static inline final DIRECTORIES = 8;
	static inline final FILES = 40;

	static function main():Void {
		var tmp = Environment.variable("TMPDIR") ?? Environment.variable("TEMP") ?? "/tmp";
		var root = Paths.normalize(Paths.join([tmp, "haxeon-workspace-discovery-" + SystemRandom.next(0x7fffffff)]));
		var links = HostSystem.systemName() != "Windows";
		testScan(Paths.join([root, "scan"]), links);
		testConflicts(Paths.join([root, "conflict"]));
		testPackageRoot(Paths.join([root, "packages"]));
		FileTree.removeAll(root).unwrap();
		println("PASS: workspace discovery loads every source once, in a fixed order");
	}

	static function testScan(root:String, links:Bool):Void {
		var expected:Map<String, String> = [];
		write(Paths.join([root, "haxe.json"]), '{"classPath":["src"]}');
		for (directory in 0...DIRECTORIES)
			for (file in 0...FILES) {
				var text = 'package d$directory;\nclass C$file {}\n';
				write(Paths.join([root, 'src/d$directory/C$file.hx']), text);
				expected.set('d$directory.C$file', text);
			}
		if (links) {
			var shared = 'package linked;\nclass Shared {}\n';
			write(Paths.join([root, "outside/Shared.hx"]), shared);
			link(Paths.join([root, "outside"]), Paths.join([root, "src/linked"]));
			expected.set("linked.Shared", shared);
			link(Paths.join([root, "src"]), Paths.join([root, "src/d0/loop"]));
			write(Paths.join([root, "src/Real.hx"]), "class Real {}\n");
			link(Paths.join([root, "src/Real.hx"]), Paths.join([root, "src/Alias.hx"]));
			expected.set("Real", "class Real {}\n");
			expected.set("Alias", "class Real {}\n");
		}
		var sources = new EditorSources(), project = open(root, sources);
		expect(project.errors.length == 0, 'no errors: ${project.errors}');
		var modules = sources.modules(), count = 0;
		for (module => text in expected) {
			count++;
			var source = sources.sourceOf(module);
			expect(source != null && source.text == text, 'module $module holds its file\'s text');
		}
		expect(modules.length == count, '$count modules, not ${modules.length}');
	}

	static function testConflicts(root:String):Void {
		write(Paths.join([root, "haxe.json"]), '{"classPath":["a","b"]}');
		var expected:Array<String> = [];
		for (file in 0...FILES)
			for (side in ["a", "b"])
				write(Paths.join([root, '$side/C$file.hx']), 'class C$file {} // $side\n');
		var names = [for (file in 0...FILES) 'C$file.hx'];
		std.Comparison.sort(names);
		for (name in names)
			expected.push('Conflicting module identity $name: ${Paths.join([root, "a", name])} and ${Paths.join([root, "b", name])}');
		var sources = new EditorSources(), project = open(root, sources);
		expect(project.errors.join("\n") == expected.join("\n"), 'conflicts in name order: ${project.errors}');
		var first = sources.sourceOf("C0");
		expect(first != null && first.text == "class C0 {} // a\n", "the first class path wins");
	}

	static function testPackageRoot(root:String):Void {
		write(Paths.join([root, "app/haxeon.toml"]),
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n\n[dependencies]\nlibx = { path = "../libx" }\n');
		write(Paths.join([root, "app/src/Main.hx"]), "function main() {}\n");
		write(Paths.join([root, "libx/haxeon.toml"]),
			'version = 1\nsourceRoots = ["src"]\n\n[package]\nname = "libx"\n');
		write(Paths.join([root, "libx/src/Plain.hx"]), "class Plain {}\n");
		for (file in 0...FILES)
			write(Paths.join([root, 'libx/src/T$file.hx']), 'package libx;\nclass T$file {}\n');
		var sources = new EditorSources(), project = open(Paths.join([root, "app"]), sources);
		expect(project.errors.length == 0, 'no errors: ${project.errors}');
		for (file in 0...FILES)
			expect(sources.sourceOf('libx.T$file') != null, 'libx.T$file is its package\'s module');
		expect(sources.sourceOf("Plain") != null && sources.sourceOf("Main") != null,
			'files that declare no package keep their names: ${sources.modules()}');
	}

	static function open(root:String, sources:EditorSources):ProjectWorkspace {
		var project = new ProjectWorkspace();
		project.initialize(rootParams(FileUri.fromPath(root)), sources);
		return project;
	}

	static function write(path:String, text:String):Void {
		HostFiles.createDirectory(Paths.directory(path));
		HostFiles.writeText(path, text);
	}

	static function link(target:String, path:String):Void
		expect(new Command("ln").args(["-s", target, path]).output().unwrap().succeeded(), 'linked $path');

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			throw message;
}
