import driver.NamedMains;
import build.BuildEnvironment;
import build.BuildEnvironment.BuildProfile;
import build.BuildIntent;
import build.BuildPlanner;
import build.LoweringContext;
import build.NativeArtifactDemand;
import build.PlanLowerer;
import build.WorkspaceBuild;
import build.WorkspaceManifest;
import build.execution.ActionResult;
import build.execution.ExecutionAction;
import build.execution.ExecutionPlan;
import build.execution.Executor;
import build.provider.GeneratorProvider;
import haxe.Json;
import haxe.io.Path;
import lint.SharedLint.LintMember;
import platform.Target;
import platform.TargetLayout;
import project.ProjectDiscovery;
import project.ResolvedProject;
import std.fs.FileTree;
import sys.FileSystem;
import sys.io.File;
import sys.io.Process;
import workspace.EditorSources;
import workspace.ProjectWorkspace;

/**
 * The projects of a workspace that use one library's `[[generate]]` module compile one file, under the workspace's build root,
 * whichever command makes it: a build or check of one project, a workspace command, the linter or the language server. A project
 * built with `--build-dir`, and one outside any workspace, keeps its own.
 */
class WorkspaceSharedGeneratorsMain {
	static inline final MODULE = "ItemHxonGenerated.hx";

	final root = BuildSystemTestSupport.temporaryDirectory("shared-generators");
	final sdk = BuildSystemTestSupport.sdk();

	static function main():Void {
		var restore = NamedMains.keeping(["HAXEON_COMPILER_IDLE_SECONDS"]);
		// The projects' compile servers answer every check here after the first; then they are not needed.
		Sys.putEnv("HAXEON_COMPILER_IDLE_SECONDS", "20");
		var test = new WorkspaceSharedGeneratorsMain();
		try {
			test.run();
		} catch (error:haxe.Exception) {
			FileTree.removeAll(test.root).unwrap();
			throw error;
		}
		FileTree.removeAll(test.root).unwrap();
		Sys.println("PASS: a workspace's projects share the modules [[generate]] items make");
		restore();
	}

	function new() {}

	function run():Void {
		library("genlib", 1);
		for (name in ["alpha", "beta"])
			project(name, "../genlib", 1);
		write("demo.workspace.toml",
			'[[projects]]\nname = "alpha"\npath = "alpha/haxeon.toml"\n\n[[projects]]\nname = "beta"\npath = "beta/haxeon.toml"\n');
		testOnePath();
		testRevertedInput();
		testSameNamedPackages();
		testOutsideWorkspace();
		testCommands();
	}

	/** Every reader and maker of the module names one file, for each target. */
	function testOnePath():Void {
		var alpha = resolve("alpha"), beta = resolve("beta"), shared = moduleOf(alpha);
		expect(StringTools.startsWith(shared, Path.join([root, "build/workspace/generators/genlib-"])),
			'the workspace\'s build root holds the module, not $shared');
		same(shared, moduleOf(beta), "the other project's build");
		same(shared, moduleOf(alpha, Target.parse("wasm32")), "a build for another target");
		var workspace = WorkspaceManifest.load(Path.join([root, "demo.workspace.toml"]));
		for (checkOnly in [true, false]) {
			var lowered = WorkspaceBuild.lower(workspace, workspace.projects, ProjectDiscovery.discover, sdk, [],
				checkOnly),
				actions = generators(lowered.plan);
			expect(actions.length == 1 && (lowered.requestedBy.get(actions[0].id.key()) ?? []).length == 2,
				"a workspace plan has one action for both projects");
			same(shared, moduleIn(actions[0]), "a workspace plan");
			for (action in lowered.plan.actions)
				if (StringTools.startsWith(action.id.key(), "compile-"))
					expect(StringTools.startsWith(action.id.key(), "compile-project:") == false
						|| action.inputs.indexOf(shared) >= 0, '${action.id} reads the shared module');
		}

		// The linter makes the module where the builds do; the language server reads it there.
		expect(found().length == 0, "planning makes no module");
		var sourceRoot = TextOffsets.slice(shared, 0,
			shared.byteLength() - "/genlib/gen/".byteLength() - MODULE.byteLength()),
			member = new LintMember("alpha", alpha,
				new TargetLayout(BuildEnvironment.ofProject(alpha, BuildProfile.Debug, Target.detectHost())), _ -> []);
		expect(member.generatedRoots.join(" ") == sourceRoot,
			'the linter reads ${member.generatedRoots}, not $sourceRoot');
		onlyModule(shared);
		for (name in ["alpha", "beta"]) {
			var editor = new ProjectWorkspace();
			editor.initialize({rootUri: "file://" + Path.join([root, name])}, new EditorSources());
			var configuration = editor.configurationFor(Path.join([root, name, "src/Main.hx"]));
			expect(configuration != null && configuration.classPaths.contains(sourceRoot),
				'the language server reads $name\'s module from $sourceRoot');
		}
		expect(generate(alpha).skipped && generate(beta).skipped, "a build leaves the module the linter made");
	}

	/** One project's build finds out that another's made the module from other input, though its own last input is back. */
	function testRevertedInput():Void {
		var alpha = resolve("alpha"), beta = resolve("beta"), shared = moduleOf(alpha);
		schema("genlib", 2);
		expect(!generate(alpha).skipped && defaultIn(shared) == 2, "an edit of the schema makes the module again");
		expect(generate(beta).skipped, "the second project finds the module made");
		schema("genlib", 3);
		expect(!generate(beta).skipped && defaultIn(shared) == 3, "the second project's build makes it too");
		schema("genlib", 2);
		expect(!generate(alpha).skipped && defaultIn(shared) == 2,
			"a build whose own last input is back does not take another's module for its own");
		File.saveContent(shared, "damaged");
		expect(!generate(beta).skipped && defaultIn(shared) == 2,
			"a module that is not what the schema makes is replaced");
		schema("genlib", 1);
		expect(!generate(alpha).skipped, "the first schema is back");
		onlyModule(shared);
	}

	/** Another package of the same name, which another project depends on, has a file of its own. */
	function testSameNamedPackages():Void {
		library("other/genlib", 9);
		project("gamma", "../other/genlib", 9);
		var gamma = resolve("gamma"), alpha = resolve("alpha"), own = moduleOf(gamma), shared = moduleOf(alpha);
		expect(own != shared, "two packages of one name have two modules");
		expect(!generate(gamma).skipped && defaultIn(own) == 9 && defaultIn(shared) == 1 && generate(alpha).skipped,
			"neither package's module replaces the other's");
		FileTree.removeAll(Path.join([root, "gamma"])).unwrap();
		FileTree.removeAll(Path.join([root, "other"])).unwrap();
		FileTree.removeAll(Path.join([root, "build"])).unwrap();
	}

	/** Without a workspace, a project's module is in its own build directory, whatever the target. */
	function testOutsideWorkspace():Void {
		var workspaceFile = Path.join([root, "demo.workspace.toml"]), content = File.getContent(workspaceFile);
		FileSystem.deleteFile(workspaceFile);
		for (name in ["alpha", "beta"])
			expect(StringTools.startsWith(moduleOf(resolve(name)), Path.join([root, name, "build/generators/genlib-"])),
				'$name alone keeps its module in its build directory');
		File.saveContent(workspaceFile, content);
	}

	/** The commands, several at once on a workspace nothing has built yet. */
	function testCommands():Void {
		var shared = moduleOf(resolve("alpha")),
			elsewhere = Path.join([
				root,
				"../",
				Path.withoutDirectory(root) + "-elsewhere"
			]);
		// `--build-dir` first, while there is no module in the workspace that it could have made or read.
		try {
			succeed([["check", "--project", "alpha", "--build-dir", elsewhere]]);
			expect(found().length == 0,
				"a build with --build-dir writes no module to the workspace: " + found().join(", "));
			var isolated = found(elsewhere);
			expect(isolated.length == 1 && isolated[0].contains("/generators/genlib-"),
				"a build with --build-dir makes the module there: " + isolated.join(", "));
		} catch (error:haxe.Exception) {
			FileTree.removeAll(elsewhere).unwrap();
			throw error;
		}
		FileTree.removeAll(elsewhere).unwrap();

		var check = ["workspace", "check", "--workspace", "demo.workspace.toml", "--jobs", "4"];
		succeed([["check", "--project", "alpha"], ["check", "--project", "beta"], check]);
		onlyModule(shared);

		// Both projects use a field the schema gains, so neither compiles with the module as it was.
		schema("genlib", 5, "revision");
		for (name in ["alpha", "beta"])
			program(name, 5, "revision");
		// Workspace tests do not run on Windows (`WorkspaceBuild.withTests`).
		succeed(Sys.systemName() == "Windows" ? [check]
			: [check, ["workspace", "test", "--workspace", "demo.workspace.toml", "--jobs", "4"]]);
		onlyModule(shared);
		expect(defaultIn(shared) == 5, "the edited schema's module replaced the first");

		// A project's `clean` leaves what others use, and the module is made again when it is gone.
		succeed([["clean", "--project", "alpha"]]);
		onlyModule(shared);
	}

	/** Runs the `haxeon` commands at once, in the workspace; each must succeed. */
	function succeed(commands:Array<Array<String>>):Void {
		var launcher = Path.join([sdk, "bin", Sys.systemName() == "Windows" ? "haxeon.exe" : "haxeon"]),
			previous = Sys.getCwd();
		Sys.setCwd(root);
		var running = [for (command in commands) new Process(launcher, command)];
		Sys.setCwd(previous);
		var failures:Array<String> = [];
		for (index in 0...running.length) {
			var process = running[index],
				output = process.stdout.readAll().toString() + process.stderr.readAll().toString(),
				status = process.exitCode();
			process.close();
			if (status != 0)
				failures.push('haxeon ${commands[index].join(" ")} exited with $status:\n$output');
		}
		expect(failures.length == 0, failures.join("\n"));
	}

	/** Runs the one generator action of `project`'s build. */
	function generate(project:ResolvedProject):ActionResult {
		var environment = BuildEnvironment.ofProject(project, BuildProfile.Release, Target.detectHost()),
			result = new Executor(environment, 1).execute(new ExecutionPlan(generators(planOf(project, environment))));
		expect(result.exitCode == 0 && result.actions.length == 1, 'the module of ${project.rootPackage.name} is made');
		return result.actions[0];
	}

	function moduleOf(project:ResolvedProject, ?target:Target):String {
		var actions = generators(planOf(project,
			BuildEnvironment.ofProject(project, BuildProfile.Release, target ?? Target.detectHost())));
		expect(actions.length == 1, '${project.rootPackage.name} has one generator action');
		return moduleIn(actions[0]);
	}

	function planOf(project:ResolvedProject, environment:BuildEnvironment):ExecutionPlan
		return PlanLowerer.lower(BuildPlanner.project(project, BuildIntent.Build, environment.target,
			NativeArtifactDemand.None), new LoweringContext(environment, {
				project: project,
				output: Path.join([project.buildDirectory, "check", "main"]),
				compilerHome: sdk,
				checkOnly: true,
				nativesFromHost: true
			}));

	static function generators(plan:ExecutionPlan):Array<ExecutionAction>
		return [for (action in plan.actions) if (GeneratorProvider.owns(action.id)) action];

	static function moduleIn(action:ExecutionAction):String {
		for (output in action.outputs)
			if (StringTools.endsWith(output, ".hx"))
				return output;
		throw new haxe.Exception('${action.id} makes no module');
	}

	function resolve(name:String):ResolvedProject
		return ProjectDiscovery.discover(Path.join([root, name, "haxeon.toml"]));

	/** The default of the schema the module at `path` was made from. */
	static function defaultIn(path:String):Int {
		var text = File.getContent(path), declared = text.splitOnce("default = ");
		return declared == null || declared.after.isEmpty() ? -1
			: Std.parseInt(TextOffsets.slice(declared.after, 0, 1)) ?? -1;
	}

	function onlyModule(path:String):Void
		expect(found().join(", ") == path, 'the workspace has one module, $path, not: ${found().join(", ")}');

	/** Every copy of the module below `directory`, the workspace's by default. */
	function found(?directory:String):Array<String> {
		var copies:Array<String> = [];
		function search(path:String):Void {
			if (!FileSystem.isDirectory(path)) {
				if (Path.withoutDirectory(path) == MODULE)
					copies.push(path);
				return;
			}
			for (name in FileSystem.readDirectory(path))
				search(Path.join([path, name]));
		}
		search(directory ?? root);
		return copies;
	}

	function library(directory:String, count:Int):Void {
		schema(directory, count);
		write('$directory/src/README.md', "The module is generated.\n");
		write('$directory/haxeon.toml',
			'scopeSourceRoots = false\n\n[package]\nname = "genlib"\n\n[dependencies]\n' + schemaPackages()
			+ '\n[[generate]]\nkind = "hxon-schema"\ninput = "schemas/item.schema.hxon"\npackage = "genlib.gen"\nname = "ItemHxonGenerated"\n');
	}

	function schema(directory:String, count:Int, field:String = "count"):Void
		write('$directory/schemas/item.schema.hxon',
			'schema "item" {\n  block "item" {\n    labels = 1\n    field "$field" { type = "Int" default = $count }\n  }\n}\n');

	function project(name:String, library:String, count:Int):Void {
		program(name, count);
		write('$name/haxeon.toml',
			'entry = "Main"\nscopeSourceRoots = false\n\n[package]\nname = "$name"\n\n[dependencies]\n'
			+ schemaPackages()
			+ 'genlib = { path = "$library" }\n');
	}

	function program(name:String, count:Int, field:String = "count"):Void
		write('$name/src/Main.hx',
			'import genlib.gen.ItemHxonGenerated;\nimport std.expression.Units;\n\nfunction main():Void {\n'
			+ '\tfinal session = ItemHxonGenerated.openSession("item \\"A\\" #i0 {}", Units.metricMm()).unwrap();\n'
			+ '\tif (session.value.$field != $count)\n\t\tthrow new Exception("another schema\'s module");\n}\n');

	/** The packages of this checkout that a generated module imports. */
	static function schemaPackages():String {
		var packages = Path.join([FileSystem.fullPath("."), "packages"]);
		return [
			for (name in ["expression", "document", "schema"])
				'haxeon-$name = { path = ${Json.stringify(Path.join([packages, name]))} }\n'
		].join("");
	}

	static function same(expected:String, found:String, what:String):Void
		expect(expected == found, '$what makes the module at $found, not $expected');

	static function expect(condition:Bool, message:String):Void
		BuildSystemTestSupport.expect(condition, message);

	function write(relative:String, text:String):Void {
		var path = Path.join([root, relative]);
		FileSystem.createDirectory(Path.directory(path));
		File.saveContent(path, text);
	}
}
