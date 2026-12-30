import BuildSystemTestSupport.action;
import BuildSystemTestSupport.compilerAction;
import BuildSystemTestSupport.ensureDirectory;
import BuildSystemTestSupport.expect;
import BuildSystemTestSupport.expectThrows;
import BuildSystemTestSupport.sdk;
import BuildSystemTestSupport.temporaryDirectory;
import BuildSystemTestSupport.writePackage;
import build.Artifact;
import build.ArtifactId;
import build.BuildEnvironment;
import build.BuildEnvironment.BuildProfile;
import build.BuildIntent;
import build.BuildPlan;
import build.BuildPlanner;
import build.BuildSession;
import build.LoweringContext;
import build.NativeArtifactDemand.NativeArtifactDemand;
import build.PlanLowerer;
import build.ProjectBuild;
import build.WorkspaceBuild;
import build.WorkspaceBuild.LoweredWorkspace;
import build.WorkspaceBuild.LoweredWorkspaceProject;
import build.execution.ActionFingerprint;
import build.execution.ActionId;
import build.execution.ActionMerge;
import build.execution.ActionResult;
import build.execution.ArtifactCache;
import build.execution.CompilerClient;
import build.execution.ContentDigestCache;
import build.execution.DigestStore;
import build.execution.ExecutionAction;
import build.execution.ExecutionAction.ActionFlags;
import build.execution.ExecutionAction.ActionKind;
import build.execution.ExecutionBackend.ExecutionBackendFactory;
import build.execution.ExecutionPlan;
import build.execution.Executor;
import build.execution.JobServer;
import build.native.NativeCMakeProvider;
import build.native.NativeCache;
import build.native.NativeDependencyScanner;
import build.native.NativeToolchain;
import cli.live.LiveHostBuild;
import cli.live.WatchEventLines;
import cli.live.WatchEvents;
import cli.live.WatchRun;
import compiler.core.DynamicJson;
import compiler.core.Paths;
import platform.HostFiles;
import platform.HostSystem;
import platform.OutputCapture;
import platform.ProcessRunner;
import platform.Target;
import platform.TargetLayout;
import platform.ToolchainInfo;
import project.CompilerInputs;
import project.FfiManifest.FfiImportManifest;
import project.PackageLockfile;
import project.PackageLockfile.PackageLockEntry;
import project.PackageManifest;
import project.PackageManifest.InstrumentManifest;
import project.PackageResolver;
import project.ProjectDiscovery;
import project.sources.HaxelibSourceAcquirer;
import project.sources.PackageSourceCodec;
import project.sources.PackageSourceTools;
import project.sources.PathSourceAcquirer;
import project.sources.ProjectSourceAcquirer;
import project.sources.RegistryIndex;
import project.sources.RegistryPublisher;
import project.sources.RegistrySourceAcquirer;
import project.sources.SourceAcquirer;
import std.fs.FileTree;
import std.thread.Mutex;
import std.thread.Semaphore;
import std.thread.Thread;
#if (target.threaded && !eval)
#end

class WorkspaceGeneratorMain {
	static function main():Void {
		testWorkspaceManifestToml();
		testWorkspaceUnitCanonicalOrdering();
		testWorkspaceSharedCMakePrefixPathScope();
		testGenerateManifestValidation();
		testHxonSchemaGeneratorCodegen();
		testHxonSchemaGeneratorGrammar();
		testGeneratorBuildGraphIncrementalAndWorkspaceMerge();
		testWorkspaceCheckSubcommand();
		testCheckSkipsMissingNativeInputs();
		testWasmSkipsHostOnlyNativeCmake();
		println("PASS: workspace manifests, canonical units, CMake prefix scope, HXON schema codegen, and workspace check");
	}

	static function testWorkspaceUnitCanonicalOrdering():Void {
		var root = temporaryDirectory("workspace-unit-order");
		writePackage(Paths.join([root, "gpu"]), '{"version":1,"package":{"name":"gpu"}}', ["src/Gpu.hx"]);
		writePackage(Paths.join([root, "spatial"]), '{"version":1,"package":{"name":"spatial"}}', ["src/Spatial.hx"]);
		writePackage(Paths.join([root, "alpha"]),
			'{"version":1,"package":{"name":"alpha"},"dependencies":{"spatial":{"path":"../spatial"}}}',
			["src/Alpha.hx"]);
		writePackage(Paths.join([root, "scene"]),
			'{"version":1,"package":{"name":"scene"},"dependencies":{"gpu":{"path":"../gpu"},"spatial":{"path":"../spatial"}}}',
			["src/Scene.hx"]);
		// app1 visits gpu before spatial; app2 visits alpha -> spatial before scene -> gpu.
		writePackage(Paths.join([root, "app1"]),
			'{"version":1,"package":{"name":"app1"},"entry":"Main","dependencies":{"gpu":{"path":"../gpu"},"scene":{"path":"../scene"}}}',
			["src/Main.hx"]);
		writePackage(Paths.join([root, "app2"]),
			'{"version":1,"package":{"name":"app2"},"entry":"Main","dependencies":{"alpha":{"path":"../alpha"},"scene":{"path":"../scene"}}}',
			["src/Main.hx"]);
		var wsPath = Paths.join([root, "order.workspace.toml"]);
		HostFiles.writeText(wsPath,
			'version = 1\nbuildDir = "ws-build"\n[[projects]]\nname = "app1"\npath = "app1/haxeon.toml"\n[[projects]]\nname = "app2"\npath = "app2/haxeon.toml"\n');
		var wsManifest = build.WorkspaceManifest.load(wsPath);
		var lowered = WorkspaceBuild.lower(wsManifest, wsManifest.projects, ProjectDiscovery.discover, sdk(), []);
		var sceneUnits = [
			for (a in lowered.plan.actions)
				if (a.id.key().startsWith("compile-unit:scene:")) a
		];
		expect(sceneUnits.length == 1,
			'WorkspaceBuild.lower must deduplicate shared scene CompilationUnit despite opposite root DFS orders (got ${sceneUnits.length})');
		var sceneArgs = switch sceneUnits[0].action {
			case Compiler(_, args, _, _, _): args;
			case _: [];
		};
		var gpuIdx = -1, spatialIdx = -1, sceneIdx = -1;
		for (i in 0...sceneArgs.length) {
			if (sceneArgs[i].startsWith("--source-package=gpu="))
				gpuIdx = i;
			else if (sceneArgs[i].startsWith("--source-package=spatial="))
				spatialIdx = i;
			else if (sceneArgs[i].startsWith("--source-package=scene="))
				sceneIdx = i;
		}
		expect(gpuIdx >= 0 && spatialIdx > gpuIdx && sceneIdx > spatialIdx,
			'compile-unit:scene must emit transitive packages in canonical dependency-first order (gpu=$gpuIdx, spatial=$spatialIdx, scene=$sceneIdx)');
		FileTree.removeAll(root).unwrap();
	}

	/**
	 * Workspace projects that share a CMake library package or point directly at the same `(source, target)` CMake tree
	 * while carrying different unrelated sibling CMake packages (or depending on another package that points at the same
	 * CMake tree) must emit canonical, self-free `CMAKE_PREFIX_PATH` entries so `WorkspaceBuild.lower` merges their
	 * `native-cmake-configure` and `native-cmake-build` actions cleanly.
	 */
	static function testWorkspaceSharedCMakePrefixPathScope():Void {
		var root = temporaryDirectory("workspace-cmake-prefix-scope");
		writePackage(Paths.join([root, "base"]),
			'{"version":1,"package":{"name":"base"},"sourceRoots":["src"],"native":{"cmake":{"source":"native","target":"base_lib","library":"base_lib"}}}',
			["src/Base.hx", "native/CMakeLists.txt"]);
		writePackage(Paths.join([root, "common"]),
			'{"version":1,"package":{"name":"common"},"sourceRoots":["src"],"dependencies":{"base":{"path":"../base"}},"native":{"cmake":{"source":"native","target":"common_lib","library":"common_lib"}}}',
			["src/Common.hx", "native/CMakeLists.txt"]);
		writePackage(Paths.join([root, "extra1"]),
			'{"version":1,"package":{"name":"extra1"},"sourceRoots":["src"],"native":{"cmake":{"source":"native","target":"extra1_lib","library":"extra1_lib"}}}',
			["src/Extra1.hx", "native/CMakeLists.txt"]);
		writePackage(Paths.join([root, "extra2"]),
			'{"version":1,"package":{"name":"extra2"},"sourceRoots":["src"],"native":{"cmake":{"source":"native","target":"extra2_lib","library":"extra2_lib"}}}',
			["src/Extra2.hx", "native/CMakeLists.txt"]);
		ensureDirectory(Paths.join([root, "shared-native"]));
		HostFiles.writeText(Paths.join([root, "shared-native", "CMakeLists.txt"]),
			"cmake_minimum_required(VERSION 3.21)\n");
		// app1 and app2 both point at ../shared-native (shared_target) and depend on common -> base,
		// while each also pulls in a different unrelated CMake package (extra1 vs extra2).
		writePackage(Paths.join([root, "app1"]),
			'{"version":1,"package":{"name":"app1"},"entry":"Main","sourceRoots":["src"],"dependencies":{"common":{"path":"../common"},"extra1":{"path":"../extra1"}},"native":{"cmake":{"source":"../shared-native","target":"shared_target","libraries":["shared_target"]}}}',
			["src/Main.hx"]);
		writePackage(Paths.join([root, "app2"]),
			'{"version":1,"package":{"name":"app2"},"entry":"Main","sourceRoots":["src"],"dependencies":{"common":{"path":"../common"},"extra2":{"path":"../extra2"}},"native":{"cmake":{"source":"../shared-native","target":"shared_target","libraries":["shared_target"]}}}',
			["src/Main.hx"]);
		// daemon and integration both point at daemon/native (daemon_target), and integration depends on daemon + extra1.
		writePackage(Paths.join([root, "daemon"]),
			'{"version":1,"package":{"name":"daemon"},"sourceRoots":["src"],"dependencies":{"base":{"path":"../base"}},"native":{"cmake":{"source":"native","target":"daemon_target","libraries":["daemon_target"]}}}',
			["src/Daemon.hx", "native/CMakeLists.txt"]);
		writePackage(Paths.join([root, "integration"]),
			'{"version":1,"package":{"name":"integration"},"entry":"Main","sourceRoots":["src"],"dependencies":{"daemon":{"path":"../daemon"},"extra1":{"path":"../extra1"}},"native":{"cmake":{"source":"../daemon/native","target":"daemon_target","libraries":["daemon_target"]}}}',
			["src/Main.hx"]);

		var wsPath = Paths.join([root, "cmake.workspace.toml"]);
		HostFiles.writeText(wsPath,
			'version = 1\nbuildDir = "ws-build"\n'
			+ '[[projects]]\nname = "app1"\npath = "app1/haxeon.toml"\n'
			+ '[[projects]]\nname = "app2"\npath = "app2/haxeon.toml"\n'
			+ '[[projects]]\nname = "integration"\npath = "integration/haxeon.toml"\n');
		var wsManifest = build.WorkspaceManifest.load(wsPath),
			lowered = WorkspaceBuild.lower(wsManifest, wsManifest.projects, ProjectDiscovery.discover, sdk(), []);

		function findConfigure(identity:String):ExecutionAction {
			var matches = [
				for (a in lowered.plan.actions)
					if (a.id.key().startsWith('native-cmake-configure:$identity:')) a
			];
			expect(matches.length == 1,
				'expected exactly one native-cmake-configure for $identity, got ${matches.length}');
			return matches[0];
		}
		function prefixPath(action:ExecutionAction):String {
			var args = switch action.action {
				case Process(_, arguments, _, _): arguments;
				case _: [];
			};
			for (arg in args)
				if (arg.startsWith("-DCMAKE_PREFIX_PATH="))
					return arg.removePrefix("-DCMAKE_PREFIX_PATH=");
			return "";
		}

		// common_lib depends on base only, unaffected by app1's extra1 or app2's extra2.
		var commonCfg = findConfigure("common-native--common_lib"),
			commonPrefix = prefixPath(commonCfg);
		expect(commonPrefix.contains("base-native--base_lib")
			&& !commonPrefix.contains("extra1") && !commonPrefix.contains("extra2"),
			'common_lib CMAKE_PREFIX_PATH must contain base_lib only, got "$commonPrefix"');

		// shared-native--shared_target is shared by app1 and app2: keeps their common transitive deps (base, common)
		// in canonical sorted order and excludes unrelated sibling deps (extra1, extra2).
		var sharedCfg = findConfigure("shared-native--shared_target"),
			sharedPrefix = prefixPath(sharedCfg),
			basePos = sharedPrefix.utf8Bytes().indexOf("base-native--base_lib"),
			commonPos = sharedPrefix.utf8Bytes().indexOf("common-native--common_lib");
		expect(basePos >= 0 && commonPos > basePos
			&& !sharedPrefix.contains("extra1") && !sharedPrefix.contains("extra2"),
			'shared_target CMAKE_PREFIX_PATH must have sorted common deps only, got "$sharedPrefix"');

		// daemon-native--daemon_target is shared by daemon and integration (which depends on daemon):
		// must have base_lib only, no extra1, and no self-dependency.
		var daemonCfg = findConfigure("daemon-native--daemon_target"),
			daemonPrefix = prefixPath(daemonCfg),
			daemonDeps = [for (dep in daemonCfg.dependencies) dep.key()];
		expect(daemonPrefix.contains("base-native--base_lib")
			&& !daemonPrefix.contains("extra1")
			&& !daemonPrefix.contains("daemon-native--daemon_target"),
			'daemon_target CMAKE_PREFIX_PATH must contain base_lib only without self, got "$daemonPrefix"');
		expect(daemonDeps.indexOf(daemonCfg.id.key()) < 0,
			'daemon_target configure must not depend on itself: ${daemonDeps.join(", ")}');

		// Single-project lowering of integration alone (sharedNative: true without WorkspaceBuild) must also succeed
		// cleanly without self-dependency or ActionMerge conflict.
		var integrationProject = ProjectDiscovery.discover(Paths.join([root, "integration", "haxeon.toml"])),
			singleEnv = new BuildEnvironment(root, Paths.join([root, "ws-build-single"])),
			singlePlan = BuildPlanner.project(integrationProject, BuildIntent.Build, singleEnv.target,
				NativeArtifactDemand.Shared),
			singleLowered = PlanLowerer.lower(singlePlan, new LoweringContext(singleEnv, {
				project: integrationProject,
				output: Paths.join([integrationProject.buildDirectory, "host", "main.hl"]),
				compilerHome: sdk(),
				sharedNative: true
			})),
			singleDaemon = [
				for (a in singleLowered.actions)
					if (a.id.key().startsWith("native-cmake-configure:daemon-native--daemon_target:")) a
			];
		expect(singleDaemon.length == 1
			&& [for (dep in singleDaemon[0].dependencies) dep.key()].indexOf(singleDaemon[0].id.key()) < 0,
			"single-project sharedNative lowering must deduplicate intra-project shared CMake tree without self-dependency");

		FileTree.removeAll(root).unwrap();
	}

	static function testWorkspaceManifestToml():Void {
		var root = temporaryDirectory("workspace-toml");
		writePackage(Paths.join([root, "kit/tests"]), '{"version":1,"package":{"name":"kit-tests"},"entry":"Main"}',
			["src/Main.hx"]);
		writePackage(Paths.join([root, "sim/tests"]), '{"version":1,"package":{"name":"sim-tests"},"entry":"Main"}',
			["src/Main.hx"]);

		var tomlPath = Paths.join([root, "demo.workspace.toml"]),
			jsonPath = Paths.join([root, "demo.workspace.json"]);
		var jsonContent = DynamicJson.stringify({
			version: 1,
			buildDir: "out/ws",
			format: {indent: "spaces", indentWidth: 2, lineWidth: 100},
			layering: {layers: [["kit-tests"], ["sim-tests"]], applicationOnly: ["sim-tests"]},
			projects: [
				{
					path: "kit/tests/haxeon.toml",
					name: "kit",
					tags: ["fast", "core"],
					cache: false,
					inputs: ["../fixtures"],
					shards: 3
				},
				{path: "sim/tests/haxeon.toml"}
			]
		});
		HostFiles.writeText(jsonPath, jsonContent);
		var migratedToml = build.WorkspaceManifest.migrateToToml(jsonPath, jsonContent);
		expect(migratedToml.contains("version = 1\nbuildDir = \"out/ws\"\n")
			&& migratedToml.contains("[format]\nindent = \"spaces\"\nindentWidth = 2\nlineWidth = 100\n")
			&& migratedToml.contains("[layering]\nlayers = [\n  [\"kit-tests\"],\n  [\"sim-tests\"],\n]\napplicationOnly = [\"sim-tests\"]\n")
			&& migratedToml.contains("[[projects]]\npath = \"kit/tests/haxeon.toml\"\nname = \"kit\"\ntags = [\"fast\", \"core\"]\ncache = false\ninputs = [\"../fixtures\"]\nshards = 3\n")
			&& migratedToml.contains("[[projects]]\npath = \"sim/tests/haxeon.toml\"\n"),
			'migrated workspace TOML must preserve schema in idiomatic TOML:\n$migratedToml');
		HostFiles.writeText(tomlPath, migratedToml);

		// Equivalence between .workspace.toml and .workspace.json.
		var fromToml = build.WorkspaceManifest.load(tomlPath),
			fromJson = build.WorkspaceManifest.load(jsonPath);
		expect(fromToml.root == fromJson.root && fromToml.buildRoot == fromJson.buildRoot
			&& fromToml.projects.length == 2 && fromJson.projects.length == 2,
			"TOML and JSON workspace manifests must produce identical roots and project counts");
		for (index in 0...2) {
			var left = fromToml.projects[index], right = fromJson.projects[index];
			expect(left.name == right.name && left.manifestPath == right.manifestPath
				&& left.tags.join(",") == right.tags.join(",") && left.cacheTests == right.cacheTests
				&& left.testInputs.join(",") == right.testInputs.join(",") && left.shards == right.shards,
				'workspace project $index must match identically between TOML and JSON');
		}
		expect(fromToml.projects[0].name == "kit" && fromToml.projects[0].hasTag("core")
			&& !fromToml.projects[0].cacheTests && fromToml.projects[0].shards == 3
			&& fromToml.projects[0].testInputs[0] == Paths.normalize(Paths.join([root, "kit/fixtures"]))
			&& fromToml.projects[1].name == "sim/tests" && fromToml.projects[1].cacheTests
			&& fromToml.projects[1].shards == 1,
			"TOML workspace project fields and defaults must parse accurately");

		// Error cases on .workspace.toml.
		function expectWorkspaceError(name:String, content:String, expected:String):Void {
			var badPath = Paths.join([root, '$name.workspace.toml']);
			HostFiles.writeText(badPath, content);
			var message:Null<String> = null;
			try {
				build.WorkspaceManifest.load(badPath);
			} catch (error:compiler.core.InternalError) {
				message = error.message;
			}
			expect(message != null && message.contains(expected),
				'workspace error "$name": expected "$expected", got $message');
			HostFiles.deleteFile(badPath);
		}
		expectWorkspaceError("syntax", "version = [1\n", "Invalid workspace file");
		expectWorkspaceError("version-other", 'version = 2\n[[projects]]\npath = "kit/tests/haxeon.toml"\n',
			'must declare "version": 1');
		expectWorkspaceError("version-float", 'version = 1.5\n[[projects]]\npath = "kit/tests/haxeon.toml"\n',
			'must declare "version": 1');
		expectWorkspaceError("no-projects", "version = 1\n", "must list at least one project");
		expectWorkspaceError("no-path", 'version = 1\n[[projects]]\nname = "kit"\n', 'needs a "path"');
		expectWorkspaceError("missing-manifest", 'version = 1\n[[projects]]\npath = "ghost/haxeon.toml"\n',
			"not found");
		expectWorkspaceError("duplicate-name",
			'version = 1\n[[projects]]\npath = "kit/tests/haxeon.toml"\nname = "dup"\n[[projects]]\npath = "sim/tests/haxeon.toml"\nname = "dup"\n',
			'Duplicate workspace project name "dup"');
		expectWorkspaceError("bad-shards",
			'version = 1\n[[projects]]\npath = "kit/tests/haxeon.toml"\nshards = 1.5\n',
			'"shards" must be a whole number of at least 1');

		// WorkspaceManifest.find prefers *.workspace.toml over *.workspace.json, falls back to JSON, and rejects duplicates.
		expect(build.WorkspaceManifest.find(root) == Paths.normalize(tomlPath),
			"WorkspaceManifest.find must prefer *.workspace.toml over *.workspace.json");
		HostFiles.deleteFile(tomlPath);
		expect(build.WorkspaceManifest.find(root) == Paths.normalize(jsonPath),
			"WorkspaceManifest.find must fall back to *.workspace.json");
		HostFiles.writeText(tomlPath, migratedToml);
		var secondToml = Paths.join([root, "other.workspace.toml"]);
		HostFiles.writeText(secondToml, migratedToml);
		var ambiguousError:Null<String> = null;
		try {
			build.WorkspaceManifest.find(root);
		} catch (error:compiler.core.UsageError) {
			ambiguousError = error.message;
		}
		expect(ambiguousError != null && ambiguousError.contains("Multiple workspace files"),
			'multiple *.workspace.toml files must be a usage error, got $ambiguousError');
		HostFiles.deleteFile(secondToml);

		// ProjectFormat prefers *.workspace.toml over *.workspace.json in the same directory.
		HostFiles.writeText(jsonPath,
			'{"version":1,"projects":[{"path":"kit/tests/haxeon.toml"}],"format":{"indent":"tabs","indentWidth":4,"lineWidth":120}}\n');
		var formatterConfig = new compiler.formatter.ProjectFormat().forFile(Paths.join([root, "Loose.hx"]));
		expect(!formatterConfig.useTabs && formatterConfig.indentWidth == 2 && formatterConfig.lineWidth == 100,
			"ProjectFormat must prefer *.workspace.toml over *.workspace.json in the same directory");

		// ProjectFormat stops at a repository root (.git file or dir), so a git submodule does not inherit its parent's style.
		var submoduleDir = Paths.join([root, "submodule", "src"]);
		HostFiles.createDirectory(Paths.join([root, "submodule"]));
		HostFiles.createDirectory(submoduleDir);
		HostFiles.writeText(Paths.join([root, "submodule", ".git"]), "gitdir: ../.git/modules/submodule\n");
		var subConfig = new compiler.formatter.ProjectFormat().forFile(Paths.join([submoduleDir, "Sub.hx"]));
		expect(subConfig.useTabs && subConfig.indentWidth == 4 && subConfig.lineWidth == 120,
			"ProjectFormat must stop at a .git boundary instead of inheriting an enclosing superproject's format");

		// migrateToToml works without requiring member project files to exist on disk.
		var offlineJson = '{"version":1,"projects":[{"path":"missing/haxeon.toml","name":"missing"}]}';
		var offlineToml = build.WorkspaceManifest.migrateToToml("virtual.workspace.json", offlineJson);
		expect(offlineToml.contains("[[projects]]\npath = \"missing/haxeon.toml\"\nname = \"missing\"\n"),
			"WorkspaceManifest.migrateToToml must validate schema without requiring disk paths");

		FileTree.removeAll(root).unwrap();
	}

	static function testGenerateManifestValidation():Void {
		var valid = PackageManifest.parse("haxeon.toml",
			'version = 1\n[package]\nname = "cad"\n\n[[generate]]\nkind = "hxon-schema"\ninput = "schemas/part.schema.hxon"\npackage = "cad.parametric"\nname = "PartHxonGenerated"\n\n[[generate]]\nkind = "hxon-schema"\ninput = "schemas/bim.schema.hxon"\npackage = "cad.bim"\nname = "BimHxonGenerated"\nprefix = "Hxon"\n');
		expect(valid.generators.length == 2, "manifest must parse both [[generate]] entries");
		expect(valid.generators[0].kind == "hxon-schema"
			&& valid.generators[0].input == "schemas/part.schema.hxon"
			&& valid.generators[0].packageName == "cad.parametric"
			&& valid.generators[0].name == "PartHxonGenerated"
			&& valid.generators[0].prefix == null,
			"first [[generate]] entry must preserve kind, input, package, name, and null prefix");
		expect(valid.generators[1].prefix == "Hxon", "optional prefix must be preserved");

		var withUnits = PackageManifest.parse("haxeon.toml",
			'version = 1\n[package]\nname = "cad"\n\n[[generate]]\nkind = "hxon-schema"\ninput = "schemas/part.schema.hxon"\npackage = "cad.parametric"\nname = "PartHxonGenerated"\nunitTypes = { length = "materia.units.Metres", angle = "materia.units.Radians" }\n');
		expect(withUnits.generators[0].unitTypes.get("length") == "materia.units.Metres"
			&& withUnits.generators[0].unitTypes.get("angle") == "materia.units.Radians",
			"unitTypes table must parse and preserve mapped physical unit types");
		expectThrows(() -> PackageManifest.parse("haxeon.toml",
			'version = 1\n[package]\nname = "cad"\n[[generate]]\nkind = "hxon-schema"\ninput = "a.hxon"\npackage = "cad"\nname = "Gen"\nunitTypes = { length = "not_a_type" }\n'),
			"invalid unitTypes value must fail validation");
		expectThrows(() -> PackageManifest.parse("haxeon.toml",
			'version = 1\n[package]\nname = "cad"\n[[generate]]\nkind = "hxon-schema"\ninput = "a.hxon"\npackage = "cad"\nname = "Gen"\nunitTypes = { "bad-kind" = "units.Metres" }\n'),
			"invalid unitTypes key must fail validation");

		expectThrows(() -> PackageManifest.parse("haxeon.toml",
			'version = 1\n[package]\nname = "cad"\n[[generate]]\nkind = "unknown"\ninput = "a.hxon"\npackage = "cad"\nname = "Gen"\n'),
			"unsupported generator kind must fail validation");
		expectThrows(() -> PackageManifest.parse("haxeon.toml",
			'version = 1\n[package]\nname = "cad"\n[[generate]]\nkind = "hxon-schema"\ninput = "a.hxon"\npackage = "BadPkg"\nname = "Gen"\n'),
			"invalid package path in [[generate]] must fail validation");
		expectThrows(() -> PackageManifest.parse("haxeon.toml",
			'version = 1\n[package]\nname = "cad"\n[[generate]]\nkind = "hxon-schema"\ninput = "a.hxon"\npackage = "cad"\nname = "lowercase"\n'),
			"lowercase class name in [[generate]] must fail validation");
		expectThrows(() -> PackageManifest.parse("haxeon.toml",
			'version = 1\n[package]\nname = "cad"\n[[generate]]\nkind = "hxon-schema"\ninput = "a.hxon"\npackage = "cad"\nname = "Gen"\nextra = true\n'),
			"unknown setting in [[generate]] must fail validation");
		expectThrows(() -> PackageManifest.parse("haxeon.toml",
			'version = 1\n[package]\nname = "cad"\n[[generate]]\nkind = "hxon-schema"\ninput = "a.hxon"\npackage = "cad"\nname = "Gen"\n[[generate]]\nkind = "hxon-schema"\ninput = "b.hxon"\npackage = "cad.sub"\nname = "Gen"\n'),
			"duplicate generator name within one package must fail validation");
	}

	static function testHxonSchemaGeneratorCodegen():Void {
		var schema =
			'
// Sample schema with quantities, optionals, defaults, lists, Any, and recursive children
schema "rig" {
  block "rig" {
    labels = 1
    children = ["param", "group"]
    field "version" { type = "Int" default = 2 }
    field "note" { type = "String" required = false }
  }
  block "param" {
    labels = 1
    field "value" { type = "Any" required = false }
    field "scale" { type = "Float" default = 1.0 }
  }
  block "group" {
    labels = 1
    children = ["group", "joint_axis"]
    field "tags" { type = "List<String>" required = false }
  }
  block "joint_axis" {
    labels = 1
    field "offset" { type = "quantity:length" default = 0mm }
    field "limit" { type = "quantity:angle" required = false }
    field "axis" { type = "List<Float>" default = [0, 0, 1] }
  }
}
';
		var code = build.generator.HxonSchemaGenerator.generate(schema, "rig.schema.hxon", "demo.hxon",
			"RigHxonGenerated");
		expect(code.contains("package demo.hxon;"), "generated code must declare target package");
		expect(code.contains("import std.json.JsonValue;"), "Any field must import std.json.JsonValue");
		expect(code.contains("import std.schema.Quantity;"), "quantity field must import std.schema.Quantity");
		expect(code.contains("struct HxonRigJointAxis {"), "snake_case child kind must map to PascalCase struct");
		expect(code.contains("public final value:Null<JsonValue>;"),
			"optional Any field must map to Null<JsonValue>");
		expect(code.contains("public final version:Int;"), "defaulted field must be non-null");
		expect(code.contains("public final note:Null<String>;"),
			"optional field without default must be Null<T>");
		expect(code.contains("public final tags:Null<Array<String>>;"),
			"optional List<String> must map to Null<Array<String>>");
		expect(code.contains("public final offset:Quantity;"), "defaulted quantity must be non-null Quantity");
		expect(code.contains("public final limit:Null<Quantity>;"),
			"optional quantity must be Null<Quantity>");
		expect(code.contains("public final group:Array<HxonRigGroup>;"),
			"recursive child block must bind cleanly");
		expect(code.contains("struct HxonRig {"), "root block must map to Hxon<Root>");
		expect(code.contains("class RigHxonGenerated {"), "generated entrypoint class must match requested name");
		expect(code.contains("public static function bind(") && code.contains("public static function open("),
			"generated class must expose bind() and open() entrypoints");

		// Custom prefix mode
		var prefixed = build.generator.HxonSchemaGenerator.generate(schema, "rig.schema.hxon", "demo.hxon",
			"RigHxonGenerated", "Hxon");
		expect(prefixed.contains("struct HxonJointAxis {") && prefixed.contains("struct HxonRig {"),
			"custom prefix must apply directly to every block kind");

		// Typed physical unit mapping mode
		var unitCode = build.generator.HxonSchemaGenerator.generate(schema, "rig.schema.hxon", "demo.hxon",
			"RigHxonGenerated", null, [
				"length" => "materia.units.Metres",
				"angle" => "demo.hxon.Radians"
			]);
		expect(unitCode.contains("import materia.units.Metres;"),
			"cross-package unitTypes entry must emit an import");
		expect(!unitCode.contains("import demo.hxon.Radians;"),
			"same-package unitTypes entry must not emit a redundant self-import");
		expect(!unitCode.contains("import std.schema.Quantity;"),
			"Quantity must not be imported when every quantity kind is mapped via unitTypes");
		expect(unitCode.contains("public final offset:Metres;"),
			"mapped defaulted quantity must emit its typed scalar abstract");
		expect(unitCode.contains("public final limit:Null<Radians>;"),
			"mapped optional quantity must emit Null<UnitType>");
		var partialUnitCode = build.generator.HxonSchemaGenerator.generate(schema, "rig.schema.hxon", "demo.hxon",
			"RigHxonGenerated", null, ["length" => "materia.units.Metres"]);
		expect(partialUnitCode.contains("import std.schema.Quantity;")
			&& partialUnitCode.contains("public final offset:Metres;")
			&& partialUnitCode.contains("public final limit:Null<Quantity>;"),
			"unmapped quantity kinds must fall back to Quantity alongside mapped types");
		expectThrows(() -> build.generator.HxonSchemaGenerator.generate(schema, "rig.schema.hxon", "demo.hxon",
			"RigHxonGenerated", null, [
				"length" => "a.Units",
				"angle" => "b.Units"
			]), "colliding unitTypes short names must be rejected");

		// References bind as the ID they name, and the grammar takes readable IDs.
		var references = build.generator.HxonSchemaGenerator
			.generate('schema "a" #the-contract { block "a" { children = ["b"] field "one" { type = "reference:b" default = #b-1 } field "many" { type = "List<reference>" required = false } } block "b" { } }',
			"ref.schema.hxon", "demo", "RefGen");
		expect(references.contains("public final one:String;")
			&& references.contains("public final many:Null<Array<String>>;"), "reference types must map to String");
		expect(references.contains("public static function bindWithImports("),
			"generated class must expose bindWithImports()");
		for (bad in [
			'schema "a" { block "a" { field "x" { type = "reference:b" } } }',
			'schema "a" { block "a" #a!b { } }',
			'schema "a" { block "a" # { } }',
			'schema "a" { block "a" { }',
			'schema "a" { import "b.hxon" block "a" { } }',
			'schema "a" { defaults field { required = false } block "a" { } }'
		])
			expectThrows(() -> build.generator.HxonSchemaGenerator.generate(bad, "bad.schema.hxon", "demo", "BadGen"),
				'must be rejected: $bad');

		// Validation errors
		expectThrows(() -> build.generator.HxonSchemaGenerator
			.generate('schema "a" { block "a" { field "header" { type = "String" } } }',
			"bad.schema.hxon", "demo", "BadGen"), "reserved header field must be rejected");
		expectThrows(() -> build.generator.HxonSchemaGenerator
			.generate('schema "a" { block "a" { children = ["missing"] } }',
			"bad.schema.hxon", "demo", "BadGen"), "unknown child block must be rejected");
		expectThrows(() -> build.generator.HxonSchemaGenerator
			.generate('schema "a" { block "a" { field "x" { type = "Int" required = true default = 1 } } }',
			"bad.schema.hxon", "demo", "BadGen"), "required field with default must be rejected");
	}

	/** The generator reads schemas with a parser of its own: it takes and refuses the ones `std.schema` does. */
	static function testHxonSchemaGeneratorGrammar():Void {
		function generate(field:String):String
			return build.generator.HxonSchemaGenerator.generate(schemaOf(field), "f.schema.hxon", "demo", "FieldGen");
		var code =
			generate('type = "String" values = ["power", "water",] default = "power" description = "What it\\n carries */."');
		expect(code.contains('\t/** What it carries * /. One of "power", "water". */\n\tpublic final x:String;'),
			'a field documents its description and values: $code');
		expect(generate('type = "Int"').utf8Bytes().indexOf("/**")
			> generate('type = "Int"').utf8Bytes().indexOf("public final x:Int;"),
			"a field without a description or values has no comment");
		for (good in [
			'type = "List<String>" values = ["a", "b"] default = ["a",]',
			'type = "Null<String>" values = ["a"] default = null',
			'type = "Record" default = { a = 1, b = [1, 2,], }',
			'type = "Bool" default = !false && 1mm + 2mm <= 3mm || a.b != null',
			'type = "Int" default = if (1 < 2) 1 else if (true) 2 else 3',
			'type = "Any" default = if.x + if',
			'type = "String" values = ["a", "b"] default = if (x.y) "a" else "b"'
		])
			agree(good, true);
		for (bad in [
			'type = "Int" values = ["1"]',
			'type = "String" values = []',
			'type = "String" values = "a"',
			'type = "String" values = ["a", 1]',
			'type = "String" values = ["a", "a"]',
			'type = "String" values = ["a"] default = "b"',
			'type = "List<String>" values = ["a"] default = ["a", "b"]',
			'type = "String" values = ["a"] default = if (x.y) "a" else "b"',
			'type = "String" description = 3',
			'type = "Bool" default = 1 < 2 < 3',
			'type = "Bool" default = 1 = 2',
			'type = "Bool" default = a & b',
			'type = "Int" default = if (true) 1',
			'type = "Any" default = [,]',
			'type = "Any" default = [1,,]',
			'type = "Any" default = {,}',
			'type = "Any" default = f(1,)'
		])
			agree(bad, false);
	}

	static function schemaOf(field:String):String
		return 'schema "a" { block "a" { field "x" { $field } } }';

	/** Both readers of the schema with this field say whether it is `valid`. */
	static function agree(field:String, valid:Bool):Void {
		var generated = try {
			build.generator.HxonSchemaGenerator.generate(schemaOf(field), "f.schema.hxon", "demo", "FieldGen");
			true;
		} catch (_:compiler.core.UsageError) false;
		expect(generated == valid, 'the generator must ${valid ? "take" : "refuse"} $field');
		expect(std.schema.Schema.parse(schemaOf(field)).isOk() == valid,
			'std.schema must ${valid ? "take" : "refuse"} $field');
	}

	static function testGeneratorBuildGraphIncrementalAndWorkspaceMerge():Void {
		var root = temporaryDirectory("generator-build-graph"),
			repoRoot = HostFiles.fullPath("."),
			exprPkg = Paths.join([repoRoot, "packages", "expression"]),
			docPkg = Paths.join([repoRoot, "packages", "document"]),
			schemaPkg = Paths.join([repoRoot, "packages", "schema"]),
			libDir = Paths.join([root, "schemalib"]),
			app1Dir = Paths.join([root, "app1"]),
			app2Dir = Paths.join([root, "app2"]);

		ensureDirectory(Paths.join([libDir, "schemas"]));
		ensureDirectory(Paths.join([libDir, "src"]));
		var schemaPath = Paths.join([libDir, "schemas", "widget.schema.hxon"]);
		HostFiles.writeText(schemaPath,
			'schema "widget" {\n  block "widget" {\n    labels = 1\n    children = ["part"]\n    field "title" { type = "String" default = "Box" }\n    field "note" { type = "String" required = false }\n  }\n  block "part" {\n    labels = 1\n    field "width" { type = "quantity:length" }\n    field "meta" { type = "Any" required = false }\n  }\n}\n');
		HostFiles.writeText(Paths.join([libDir, "haxeon.toml"]),
			'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\nnullSafety = "strict"\npublish = false\n\n[package]\nname = "schemalib"\n\n[dependencies]\nhaxeon-expression = { path = ${DynamicJson.stringify(exprPkg)} }\nhaxeon-document = { path = ${DynamicJson.stringify(docPkg)} }\nhaxeon-schema = { path = ${DynamicJson.stringify(schemaPkg)} }\n\n[[generate]]\nkind = "hxon-schema"\ninput = "schemas/widget.schema.hxon"\npackage = "schemalib.gen"\nname = "WidgetHxonGenerated"\n');

		var mainSource =
			'import schemalib.gen.WidgetHxonGenerated;\nimport std.expression.Units;\nclass Main {\n  public static function main():Void {\n    final src = \'widget "Panel" #a0 { part "Rib" #a1 { width = 25mm } }\';\n    final session = WidgetHxonGenerated.openSession(src, Units.metricMm()).unwrap();\n    if (session.value.title != "Box" || session.value.part[0].width.amount != 25.0) throw "bad bind";\n    session.editField("a1", "width", Units.lengthMm(40)).unwrap();\n    if (session.value.part[0].width.amount != 40.0) throw "bad edit";\n    final merged = WidgetHxonGenerated.bindWithImports(\'widget "Panel" { import "ribs.hxon" }\', Units.metricMm(), _ -> Ok(\'part "Rib" #rib-1 { width = 5mm }\')).unwrap();\n    if (merged.value.part[0].header.id != "rib-1") throw "bad import";\n  }\n}\n';
		for (appInfo in [{dir: app1Dir, name: "app1"}, {dir: app2Dir, name: "app2"}]) {
			ensureDirectory(Paths.join([appInfo.dir, "src"]));
			HostFiles.writeText(Paths.join([appInfo.dir, "src", "Main.hx"]), mainSource);
			HostFiles.writeText(Paths.join([appInfo.dir, "haxeon.toml"]),
				'version = 1\nentry = "Main"\nsourceRoots = ["src"]\nscopeSourceRoots = false\nnullSafety = "strict"\npublish = false\n\n[package]\nname = "${appInfo.name}"\n\n[dependencies]\nhaxeon-expression = { path = ${DynamicJson.stringify(exprPkg)} }\nhaxeon-document = { path = ${DynamicJson.stringify(docPkg)} }\nhaxeon-schema = { path = ${DynamicJson.stringify(schemaPkg)} }\nschemalib = { path = "../schemalib" }\n');
		}

		// 1. Workspace lowering deduplicates the shared generator action across app1 and app2.
		var wsPath = Paths.join([root, "gen.workspace.toml"]);
		HostFiles.writeText(wsPath,
			'version = 1\nbuildDir = "ws-build"\n[[projects]]\nname = "app1"\npath = "app1/haxeon.toml"\n[[projects]]\nname = "app2"\npath = "app2/haxeon.toml"\n');
		var wsManifest = build.WorkspaceManifest.load(wsPath);
		var lowered = WorkspaceBuild.lower(wsManifest, wsManifest.projects, ProjectDiscovery.discover, sdk(), []);
		var genActions = [
			for (a in lowered.plan.actions)
				if (a.id.key().startsWith("generate:schemalib:")) a
		];
		expect(genActions.length == 1,
			'WorkspaceBuild.lower must deduplicate shared generator action across members (got ${genActions.length})');
		var requesters = lowered.requestedBy.get(genActions[0].id.key());
		expect(requesters != null && requesters.length == 2,
			"shared generator action must be requested by both app1 and app2");
		var libUnits = [
			for (a in lowered.plan.actions)
				if (a.id.key().startsWith("compile-unit:schemalib:")) a
		];
		expect(libUnits.length == 1
			&& libUnits[0].dependencies.exists(dep -> dep.key() == genActions[0].id.key()),
			"schemalib CompilationUnit must depend on its GeneratedSource action");

		// 2. Execute generator action, verify incremental cache skip on second run, and invalidation on input edit.
		var executor = new Executor(lowered.environment, 1);
		var genOnlyPlan = new ExecutionPlan([genActions[0]]);
		var firstRun = executor.execute(genOnlyPlan);
		expect(firstRun.exitCode == 0 && firstRun.actions[0].succeeded() && !firstRun.actions[0].skipped,
			"first generator run must execute");
		var emittedHx = genActions[0].outputs[0];
		for (out in genActions[0].outputs)
			if (out.endsWith(".hx"))
				emittedHx = out;
		expect(HostFiles.exists(emittedHx) && HostFiles.readText(emittedHx).contains("struct HxonWidgetPart {"),
			"generator must emit typed HxonWidgetPart struct");

		var secondRun = executor.execute(genOnlyPlan);
		expect(secondRun.exitCode == 0 && secondRun.actions[0].skipped,
			"unchanged generator input must skip via fingerprint cache");

		// Modify .schema.hxon -> fingerprint invalidates and regenerates with new field.
		HostFiles.writeText(schemaPath,
			HostFiles.readText(schemaPath).split('field "note"')
			.join('field "revision" { type = "Int" default = 1 }\n    field "note"'));
		var thirdRun = executor.execute(genOnlyPlan);
		expect(thirdRun.exitCode == 0 && thirdRun.actions[0].succeeded() && !thirdRun.actions[0].skipped,
			"edited .schema.hxon must invalidate cache and re-run generator");
		expect(HostFiles.readText(emittedHx).contains("public final revision:Int;"),
			"regenerated .hx must include newly added schema field");

		// 3. Full ProjectBuild.build under strict null safety + run compiled HL module.
		var resolvedApp1 = ProjectDiscovery.discover(Paths.join([app1Dir, "haxeon.toml"]));
		var appOutput = Paths.join([app1Dir, "build", "host", "main.hl"]);
		var status = ProjectBuild.build(resolvedApp1, sdk(), appOutput, {jobs: 2});
		expect(status == 0 && HostFiles.exists(appOutput),
			'ProjectBuild.build with [[generate]] must compile cleanly under strict null safety (status=$status)');
		var hl = Paths.join([build.HashLinkPath.directory(sdk()), "hl"]);
		var runStatus = ProcessRunner.run(hl, [appOutput], app1Dir, CompilerClient.runtimeLibraryEnvironment(sdk()));
		expect(runStatus == 0,
			'Compiled module using generated WidgetHxonGenerated must run cleanly (exit=$runStatus)');
		FileTree.removeAll(root).unwrap();
	}

	static function testWorkspaceCheckSubcommand():Void {
		var root = temporaryDirectory("workspace-check"),
			repoRoot = HostFiles.fullPath("."),
			exprPkg = Paths.join([repoRoot, "packages", "expression"]),
			docPkg = Paths.join([repoRoot, "packages", "document"]),
			schemaPkg = Paths.join([repoRoot, "packages", "schema"]),
			genLibDir = Paths.join([root, "genlib"]),
			nativeLibDir = Paths.join([root, "nativelib"]),
			okDir = Paths.join([root, "app_ok"]),
			taggedDir = Paths.join([root, "app_tagged"]),
			badDir = Paths.join([root, "app_bad"]),
			launcher = Paths.join([sdk(), "bin", HostSystem.systemName() == "Windows" ? "haxeon.exe" : "haxeon"]);

		// Shared library with [[generate]] hxon-schema.
		ensureDirectory(Paths.join([genLibDir, "schemas"]));
		ensureDirectory(Paths.join([genLibDir, "src"]));
		HostFiles.writeText(Paths.join([genLibDir, "schemas", "item.schema.hxon"]),
			'schema "item" {\n  block "item" {\n    labels = 1\n    field "count" { type = "Int" default = 1 }\n  }\n}\n');
		HostFiles.writeText(Paths.join([genLibDir, "haxeon.toml"]),
			'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\nnullSafety = "strict"\npublish = false\n\n[package]\nname = "genlib"\n\n[dependencies]\nhaxeon-expression = { path = ${DynamicJson.stringify(exprPkg)} }\nhaxeon-document = { path = ${DynamicJson.stringify(docPkg)} }\nhaxeon-schema = { path = ${DynamicJson.stringify(schemaPkg)} }\n\n[[generate]]\nkind = "hxon-schema"\ninput = "schemas/item.schema.hxon"\npackage = "genlib.gen"\nname = "ItemHxonGenerated"\n');

		// Native CMake package whose CMakeLists.txt fails if ever configured (workspace check must skip it).
		ensureDirectory(Paths.join([nativeLibDir, "src", "nativelib"]));
		ensureDirectory(Paths.join([nativeLibDir, "native"]));
		HostFiles.writeText(Paths.join([nativeLibDir, "src", "nativelib", "NativeHelper.hx"]),
			"package nativelib;\nclass NativeHelper {\n\tpublic static function answer():Int return 7;\n}\n");
		HostFiles.writeText(Paths.join([nativeLibDir, "native", "CMakeLists.txt"]),
			'cmake_minimum_required(VERSION 3.21)\nmessage(FATAL_ERROR "workspace check must not configure CMake")\n');
		HostFiles.writeText(Paths.join([nativeLibDir, "haxeon.toml"]),
			'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\nnullSafety = "strict"\n\n[package]\nname = "nativelib"\n\n[native.cmake]\nsource = "native"\ntarget = "nativelib_lib"\nlibrary = "nativelib_lib"\n');

		var okSource =
			'import genlib.gen.ItemHxonGenerated;\nimport nativelib.NativeHelper;\nimport std.expression.Units;\nclass Main {\n\tpublic static function main():Void {\n\t\tfinal s = ItemHxonGenerated.openSession(\'item "A" #i0 {}\', Units.metricMm()).unwrap();\n\t\tif (s.value.count + NativeHelper.answer() != 8) throw "bad";\n\t}\n}\n';
		for (info in [
			{dir: okDir, name: "app_ok", source: okSource},
			{dir: taggedDir, name: "app_tagged",
				source: okSource}
		]) {
			ensureDirectory(Paths.join([info.dir, "src"]));
			HostFiles.writeText(Paths.join([info.dir, "src", "Main.hx"]), info.source);
			HostFiles.writeText(Paths.join([info.dir, "haxeon.toml"]),
				'version = 1\nentry = "Main"\nsourceRoots = ["src"]\nscopeSourceRoots = false\nnullSafety = "strict"\npublish = false\n\n[package]\nname = "${info.name}"\n\n[dependencies]\nhaxeon-expression = { path = ${DynamicJson.stringify(exprPkg)} }\nhaxeon-document = { path = ${DynamicJson.stringify(docPkg)} }\nhaxeon-schema = { path = ${DynamicJson.stringify(schemaPkg)} }\ngenlib = { path = "../genlib" }\nnativelib = { path = "../nativelib" }\n');
		}
		ensureDirectory(Paths.join([badDir, "src"]));
		HostFiles.writeText(Paths.join([badDir, "src", "Main.hx"]),
			'class Main {\n\tpublic static function main():Void {\n\t\tvar x:Int = "type-error";\n\t}\n}\n');
		HostFiles.writeText(Paths.join([badDir, "haxeon.toml"]),
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\nscopeSourceRoots = false\nnullSafety = "strict"\n\n[package]\nname = "app_bad"\n');

		var wsPath = Paths.join([root, "check.workspace.toml"]);
		HostFiles.writeText(wsPath,
			'version = 1\nbuildDir = "ws-build"\n'
			+ '[[projects]]\nname = "app_ok"\npath = "app_ok/haxeon.toml"\n'
			+ '[[projects]]\nname = "app_tagged"\npath = "app_tagged/haxeon.toml"\ntags = ["slow"]\n'
			+ '[[projects]]\nname = "app_bad"\npath = "app_bad/haxeon.toml"\ntags = ["broken"]\n');

		// 1. Lowering in checkOnly mode deduplicates [[generate]], omits native CMake and compilation units, and passes --no-output.
		var wsManifest = build.WorkspaceManifest.load(wsPath),
			lowered = WorkspaceBuild.lower(wsManifest, [wsManifest.projects[0], wsManifest.projects[1]],
				ProjectDiscovery.discover, sdk(), [], true),
			genActions = [
				for (a in lowered.plan.actions)
					if (a.id.key().startsWith("generate:genlib:")) a
			];
		expect(genActions.length == 1,
			'workspace check must deduplicate shared [[generate]] action (got ${genActions.length})');
		for (a in lowered.plan.actions) {
			expect(!a.id.key().startsWith("native-cmake-"),
				'workspace check must not emit native CMake action ${a.id.key()}');
			expect(!a.id.key().startsWith("compile-unit:"),
				'workspace check must not emit compilation unit action ${a.id.key()}');
			if (a.id.key().startsWith("compile-project:")) {
				var args = switch a.action {
					case Compiler(_, aargs, _, _, _): aargs;
					case _: [];
				};
				expect(args.indexOf("--no-output") >= 0,
					'workspace check compile action ${a.id.key()} must pass --no-output');
				expect(a.dependencies.exists(dep -> dep.key() == genActions[0].id.key()),
					'workspace check compile action ${a.id.key()} must depend on shared [[generate]] action');
			}
		}

		// 2. End-to-end CLI: valid workspace subset with --skip-tag passes and skips failing CMake.
		var okRun = ProcessRunner.captureBytes(launcher, [
			"workspace",
			"check",
			"--workspace",
			wsPath,
			"--skip-tag",
			"broken",
			"--jobs",
			"2"
		], root);
		expect(okRun.status == 0,
			'haxeon workspace check --skip-tag broken must pass (exit=${okRun.status}):\n${okRun.stdout.toString()}${okRun.stderr.toString()}');

		// 3. End-to-end CLI: --only app_ok passes.
		var onlyOk = ProcessRunner.captureBytes(launcher, [
			"workspace",
			"check",
			"--workspace",
			wsPath,
			"--only",
			"app_ok",
			"--jobs",
			"2"
		], root);
		expect(onlyOk.status == 0,
			'haxeon workspace check --only app_ok must pass (exit=${onlyOk.status}):\n${onlyOk.stdout.toString()}${onlyOk.stderr.toString()}');

		// 4. End-to-end CLI: --only app_bad fails with exit code != 0.
		var badRun = ProcessRunner.captureBytes(launcher, [
			"workspace",
			"check",
			"--workspace",
			wsPath,
			"--only",
			"app_bad",
			"--jobs",
			"2"
		], root);
		expect(badRun.status != 0,
			'haxeon workspace check --only app_bad must fail when a member has a type error');

		FileTree.removeAll(root).unwrap();
	}

	static function testCheckSkipsMissingNativeInputs():Void {
		var root = temporaryDirectory("check-skip-native-inputs"),
			cmakeLib = Paths.join([root, "cmake_lib"]),
			cargoLib = Paths.join([root, "cargo_lib"]),
			sourcesLib = Paths.join([root, "sources_lib"]),
			appDir = Paths.join([root, "app"]),
			badHaxeDir = Paths.join([root, "bad_haxe"]),
			badGenDir = Paths.join([root, "bad_gen"]),
			badFfiDir = Paths.join([root, "bad_ffi"]),
			launcher = Paths.join([sdk(), "bin", HostSystem.systemName() == "Windows" ? "haxeon.exe" : "haxeon"]),
			resolver = new PackageResolver(new PathSourceAcquirer());

		// CMake package with missing source directory and uninitialized vendor input, plus valid Haxe source and .hxi.
		ensureDirectory(Paths.join([cmakeLib, "src", "cmakelib"]));
		ensureDirectory(Paths.join([cmakeLib, "ffi"]));
		HostFiles.writeText(Paths.join([cmakeLib, "src", "cmakelib", "CmakeApi.hx"]),
			"package cmakelib;\nclass CmakeApi {\n\tpublic static function value():Int return 10;\n}\n");
		HostFiles.writeText(Paths.join([cmakeLib, "ffi", "cmakelib.hxi"]),
			'interface CmakeLib @target("portable") @library("cmakelib_native") {\n\textern fn value() -> i32 @symbol("cmakelib_value");\n}\n');
		HostFiles.writeText(Paths.join([cmakeLib, "haxeon.toml"]),
			'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\nnullSafety = "strict"\n\n'
			+ '[package]\nname = "cmakelib"\n\n'
			+ '[native.cmake]\nsource = "native/missing-dir"\ntarget = "cmakelib_native"\nlibrary = "cmakelib_native"\n'
			+ 'inputs = ["native/vendor/proxsuite/include"]\n\n'
			+ '[ffi]\ninterfaces = ["ffi/cmakelib.hxi"]\n');

		// Cargo package with missing Cargo.toml and inputs.
		ensureDirectory(Paths.join([cargoLib, "src", "cargolib"]));
		HostFiles.writeText(Paths.join([cargoLib, "src", "cargolib", "CargoApi.hx"]),
			"package cargolib;\nclass CargoApi {\n\tpublic static function value():Int return 20;\n}\n");
		HostFiles.writeText(Paths.join([cargoLib, "haxeon.toml"]),
			'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\nnullSafety = "strict"\n\n'
			+ '[package]\nname = "cargolib"\n\n'
			+ '[native.cargo]\nmanifest = "rust/Cargo.toml"\nlibrary = "cargolib_native"\n'
			+ 'inputs = ["rust/src/lib.rs"]\n');

		// Native sources package with missing C file and include directory.
		ensureDirectory(Paths.join([sourcesLib, "src", "sourceslib"]));
		HostFiles.writeText(Paths.join([sourcesLib, "src", "sourceslib", "SourcesApi.hx"]),
			"package sourceslib;\nclass SourcesApi {\n\tpublic static function value():Int return 12;\n}\n");
		HostFiles.writeText(Paths.join([sourcesLib, "haxeon.toml"]),
			'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\nnullSafety = "strict"\n\n'
			+ '[package]\nname = "sourceslib"\n\n'
			+ '[native]\nsources = ["native/missing.c"]\nincludeDirs = ["native/include"]\n');

		// App depending on all three native packages.
		ensureDirectory(Paths.join([appDir, "src"]));
		HostFiles.writeText(Paths.join([appDir, "src", "Main.hx"]),
			'import cmakelib.CmakeApi;\nimport cargolib.CargoApi;\nimport sourceslib.SourcesApi;\n'
			+ 'class Main {\n\tpublic static function main():Void {\n'
			+ '\t\tif (CmakeApi.value() + CargoApi.value() + SourcesApi.value() != 42) throw "bad";\n'
			+ '\t}\n}\n');
		var appManifest = Paths.join([appDir, "haxeon.toml"]);
		HostFiles.writeText(appManifest,
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\nscopeSourceRoots = false\nnullSafety = "strict"\n\n'
			+ '[package]\nname = "native_check_app"\n\n'
			+ '[dependencies]\ncmakelib = { path = "../cmake_lib" }\ncargolib = { path = "../cargo_lib" }\n'
			+ 'sourceslib = { path = "../sources_lib" }\n');

		// 1. PackageResolver: default (true) rejects missing native inputs; false accepts them and preserves normalized paths.
		expectThrows(() -> resolver.resolve(appManifest), "native");
		expectThrows(() -> resolver.resolve(Paths.join([cmakeLib, "haxeon.toml"])), "native CMake");
		expectThrows(() -> resolver.resolve(Paths.join([cargoLib, "haxeon.toml"])), "native Cargo");
		expectThrows(() -> resolver.resolve(Paths.join([sourcesLib, "haxeon.toml"])), "native source");

		var resolved = resolver.resolve(appManifest, null, false, null, null, false, false);
		var resolvedCmake = resolved.packages.get("cmakelib"),
			resolvedCargo = resolved.packages.get("cargolib"),
			resolvedSources = resolved.packages.get("sourceslib");
		expect(resolvedCmake != null && resolvedCmake.nativeCMakeInputs.length == 1
			&& resolvedCmake.nativeCMakeInputs[0].endsWith("native/vendor/proxsuite/include"),
			"requireNativeInputs=false should preserve normalized nativeCMakeInputs");
		expect(resolvedCargo != null && resolvedCargo.nativeCargoManifest != null
			&& resolvedCargo.nativeCargoManifest.endsWith("rust/Cargo.toml")
			&& resolvedCargo.nativeCargoInputs.length == 1,
			"requireNativeInputs=false should preserve normalized Cargo manifest and inputs");
		expect(resolvedSources != null && resolvedSources.nativeSources.length == 1
			&& resolvedSources.includeDirs.length == 1,
			"requireNativeInputs=false should preserve normalized native sources and includeDirs");

		// 2. Even with requireNativeInputs=false, Haxe sourceRoots, [[generate]] inputs, and checked-in .hxi must still exist.
		ensureDirectory(badHaxeDir);
		HostFiles.writeText(Paths.join([badHaxeDir, "haxeon.toml"]),
			'version = 1\nsourceRoots = ["missing-src"]\n\n[package]\nname = "bad_haxe"\n');
		expectThrows(() -> resolver.resolve(Paths.join([badHaxeDir, "haxeon.toml"]), null, false, null, null, false,
			false), "source root");

		ensureDirectory(Paths.join([badGenDir, "src"]));
		HostFiles.writeText(Paths.join([badGenDir, "haxeon.toml"]),
			'version = 1\nsourceRoots = ["src"]\n\n[package]\nname = "bad_gen"\n\n'
			+ '[[generate]]\nkind = "hxon-schema"\ninput = "schemas/missing.schema.hxon"\npackage = "bad"\nname = "Missing"\n');
		expectThrows(() -> resolver.resolve(Paths.join([badGenDir, "haxeon.toml"]), null, false, null, null, false,
			false), "generator input");

		ensureDirectory(Paths.join([badFfiDir, "src"]));
		HostFiles.writeText(Paths.join([badFfiDir, "haxeon.toml"]),
			'version = 1\nsourceRoots = ["src"]\n\n[package]\nname = "bad_ffi"\n\n'
			+ '[ffi]\ninterfaces = ["ffi/missing.hxi"]\n');
		expectThrows(() -> resolver.resolve(Paths.join([badFfiDir, "haxeon.toml"]), null, false, null, null, false,
			false), "FFI interface");

		// 3. Only missing native.cmake.inputs (existing CMake source dir) — realistic uninitialized submodule case.
		var cmakeSubmoduleDir = Paths.join([cmakeLib, "native"]);
		ensureDirectory(cmakeSubmoduleDir);
		HostFiles.writeText(Paths.join([cmakeSubmoduleDir, "CMakeLists.txt"]),
			'cmake_minimum_required(VERSION 3.21)\nmessage(FATAL_ERROR "check must not configure CMake")\n');
		HostFiles.writeText(Paths.join([cmakeLib, "haxeon.toml"]),
			'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\nnullSafety = "strict"\n\n'
			+ '[package]\nname = "cmakelib"\n\n'
			+ '[native.cmake]\nsource = "native"\ntarget = "cmakelib_native"\nlibrary = "cmakelib_native"\n'
			+ 'inputs = ["native/vendor/proxsuite/include"]\n\n'
			+ '[ffi]\ninterfaces = ["ffi/cmakelib.hxi"]\n');

		var wsPath = Paths.join([root, "native-inputs.workspace.toml"]);
		HostFiles.writeText(wsPath,
			'version = 1\nbuildDir = "ws-build"\n'
			+ '[[projects]]\nname = "native_check_app"\npath = "app/haxeon.toml"\n');

		// haxeon workspace check succeeds despite missing native CMake input, Cargo manifest, and C source.
		var wsCheck = ProcessRunner.captureBytes(launcher, [
			"workspace",
			"check",
			"--workspace",
			wsPath,
			"--jobs",
			"2"
		], root);
		expect(wsCheck.status == 0,
			'haxeon workspace check must succeed with missing native inputs (exit=${wsCheck.status}):\n${wsCheck.stdout.toString()}${wsCheck.stderr.toString()}');

		// haxeon check succeeds despite missing native inputs (and does not invoke NativeDependencyScanner on missing.c).
		var singleCheck = ProcessRunner.captureBytes(launcher, [
			"check",
			"--project",
			appDir
		], root);
		expect(singleCheck.status == 0,
			'haxeon check must succeed with missing native inputs (exit=${singleCheck.status}):\n${singleCheck.stdout.toString()}${singleCheck.stderr.toString()}');

		// haxeon workspace plan still fails with clear missing native input error (cargolib sorts before cmakelib).
		var wsPlanCargo = ProcessRunner.captureBytes(launcher, [
			"workspace",
			"plan",
			"--workspace",
			wsPath
		], root);
		var wsPlanCargoErr = wsPlanCargo.stderr.toString() + wsPlanCargo.stdout.toString();
		expect(wsPlanCargo.status != 0 && wsPlanCargoErr.contains("native Cargo manifest"),
			'haxeon workspace plan must fail with missing native Cargo manifest error (exit=${wsPlanCargo.status}):\n$wsPlanCargoErr');

		// Restore Cargo and C-source placeholders so the next plan/build checks hit the missing native CMake input directly.
		ensureDirectory(Paths.join([cargoLib, "rust", "src"]));
		HostFiles.writeText(Paths.join([cargoLib, "rust", "Cargo.toml"]), "");
		HostFiles.writeText(Paths.join([cargoLib, "rust", "src", "lib.rs"]), "");
		ensureDirectory(Paths.join([sourcesLib, "native", "include"]));
		HostFiles.writeText(Paths.join([sourcesLib, "native", "missing.c"]), "");

		// haxeon workspace plan still fails with clear missing native CMake input error.
		var wsPlan = ProcessRunner.captureBytes(launcher, [
			"workspace",
			"plan",
			"--workspace",
			wsPath
		], root);
		var wsPlanErr = wsPlan.stderr.toString() + wsPlan.stdout.toString();
		expect(wsPlan.status != 0 && wsPlanErr.contains("native CMake input"),
			'haxeon workspace plan must fail with missing native CMake input error (exit=${wsPlan.status}):\n$wsPlanErr');

		// haxeon build --compiler-only succeeds even when native CMake/Cargo inputs are absent.
		var buildCompilerOnly = ProcessRunner.captureBytes(launcher, [
			"build",
			"--compiler-only",
			"--project",
			appDir
		], root);
		expect(buildCompilerOnly.status == 0,
			'haxeon build --compiler-only should succeed with missing native inputs (exit=${buildCompilerOnly.status}):\n${buildCompilerOnly.stderr.toString()}\n${buildCompilerOnly.stdout.toString()}');

		// haxeon build --plan still fails with clear missing native CMake input error.
		var buildPlan = ProcessRunner.captureBytes(launcher, [
			"build",
			"--plan",
			"--project",
			appDir
		], root);
		var buildPlanErr = buildPlan.stderr.toString() + buildPlan.stdout.toString();
		expect(buildPlan.status != 0 && buildPlanErr.contains("native CMake input"),
			'haxeon build --plan must fail with missing native CMake input error (exit=${buildPlan.status}):\n$buildPlanErr');

		FileTree.removeAll(root).unwrap();
	}

	/**
	 * A pure-Haxeon `--target wasm-gc` or `--target wasm32` build must skip transitive host-only `[native]` CMake
	 * dependencies (including missing CMake source directories or uninitialized vendor submodule inputs) while preserving
	 * host input validation and explicit Wasm-targeted `[native]` providers.
	 */
	static function testWasmSkipsHostOnlyNativeCmake():Void {
		var root = temporaryDirectory("wasm-skip-host-native"),
			nativeDep = Paths.join([root, "collisionkit_native"]),
			missingDirDep = Paths.join([root, "missing_cmake_dir"]),
			midLib = Paths.join([root, "mid"]),
			appDir = Paths.join([root, "app"]),
			wasmNativeDep = Paths.join([root, "wasm_native"]),
			wasmAppDir = Paths.join([root, "wasm_app"]),
			launcher = Paths.join([sdk(), "bin", HostSystem.systemName() == "Windows" ? "haxeon.exe" : "haxeon"]),
			resolver = new PackageResolver(new PathSourceAcquirer());

		// Transitive host-only CMake package with a CMakeLists that fails if configured and missing vendor submodule inputs.
		ensureDirectory(Paths.join([nativeDep, "src", "collisionkit"]));
		ensureDirectory(Paths.join([nativeDep, "native"]));
		ensureDirectory(Paths.join([nativeDep, "ffi"]));
		HostFiles.writeText(Paths.join([nativeDep, "src", "collisionkit", "NativeApi.hx"]),
			"package collisionkit;\nclass NativeApi {\n\tpublic static function unused():Int return 7;\n}\n");
		HostFiles.writeText(Paths.join([nativeDep, "native", "CMakeLists.txt"]),
			'cmake_minimum_required(VERSION 3.21)\nmessage(FATAL_ERROR "wasm build must not configure host CMake")\n');
		HostFiles.writeText(Paths.join([nativeDep, "ffi", "collisionkit.hxi"]),
			'interface CollisionKit @target("portable") @library("collisionkit_core") {\n\textern fn ck_ping() -> i32;\n}\n');
		HostFiles.writeText(Paths.join([nativeDep, "haxeon.toml"]),
			'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\nnullSafety = "strict"\n\n'
			+ '[package]\nname = "collisionkit_native"\n\n'
			+ '[native.cmake]\nsource = "native"\ntarget = "collisionkit_core"\nlibrary = "collisionkit_core"\n'
			+ 'inputs = ["native/vendor/coal/CMakeLists.txt"]\n\n'
			+ '[ffi]\ninterfaces = ["ffi/collisionkit.hxi"]\n');

		// Second host-only CMake package whose CMake source directory itself does not exist.
		ensureDirectory(Paths.join([missingDirDep, "src", "missingdir"]));
		HostFiles.writeText(Paths.join([missingDirDep, "src", "missingdir", "Helper.hx"]),
			"package missingdir;\nclass Helper {\n\tpublic static function value():Int return 1;\n}\n");
		HostFiles.writeText(Paths.join([missingDirDep, "haxeon.toml"]),
			'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\nnullSafety = "strict"\n\n'
			+ '[package]\nname = "missing_cmake_dir"\n\n'
			+ '[native]\ntargets = ["host"]\n\n'
			+ '[native.cmake]\nsource = "native/absent"\ntarget = "absent_native"\nlibrary = "absent_native"\n');

		// Intermediate pure-Haxeon library depending on both host-only native packages.
		ensureDirectory(Paths.join([midLib, "src", "mid"]));
		HostFiles.writeText(Paths.join([midLib, "src", "mid", "Math.hx"]),
			"package mid;\nclass Math {\n\tpublic static function answer():Int return 42;\n}\n");
		HostFiles.writeText(Paths.join([midLib, "haxeon.toml"]),
			'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\nnullSafety = "strict"\n\n'
			+ '[package]\nname = "mid"\n\n'
			+ '[dependencies]\ncollisionkit_native = { path = "../collisionkit_native" }\n'
			+ 'missing_cmake_dir = { path = "../missing_cmake_dir" }\n');

		// Pure-Haxeon entry app using only `mid.Math`.
		ensureDirectory(Paths.join([appDir, "src"]));
		HostFiles.writeText(Paths.join([appDir, "src", "Main.hx"]),
			'import mid.Math;\nclass Main {\n\tpublic static function main():Void {\n'
			+ '\t\tif (Math.answer() != 42) throw "bad";\n\t}\n}\n');
		var appManifest = Paths.join([appDir, "haxeon.toml"]);
		HostFiles.writeText(appManifest,
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\nscopeSourceRoots = false\nnullSafety = "strict"\n\n'
			+ '[package]\nname = "pure_wasm_app"\n\n'
			+ '[dependencies]\nmid = { path = "../mid" }\n');

		// 1. PackageResolver skips host-only native inputs on wasm-gc and wasm32, but still enforces them on host.
		var wasmGc = Target.parse("wasm-gc"), wasm32 = Target.parse("wasm32");
		var resolvedWasmGc = resolver.resolve(appManifest, null, false, wasmGc);
		var resolvedCmake = resolvedWasmGc.packages.get("collisionkit_native");
		expect(resolvedCmake != null && resolvedCmake.nativeCMakeInputs.length == 1
			&& resolvedCmake.nativeCMakeInputs[0].endsWith("native/vendor/coal/CMakeLists.txt"),
			"wasm-gc resolution should skip missing host-only CMake inputs while keeping normalized paths");
		var resolvedWasm32 = resolver.resolve(appManifest, null, false, wasm32);
		expect(resolvedWasm32.packages.get("missing_cmake_dir") != null,
			"wasm32 resolution should skip missing host-only CMake source directories");
		expectThrows(() -> resolver.resolve(appManifest), "native CMake");

		// 2. BuildPlanner + PlanLowerer skip host-only native artifacts/actions on wasm-gc when requested.
		var wasmEnv = new BuildEnvironment(resolvedWasmGc.root, Paths.join([resolvedWasmGc.root, "build"]),
			BuildProfile.Release, wasmGc),
			wasmPlan = BuildPlanner.project(resolvedWasmGc, BuildIntent.Build, wasmGc, NativeArtifactDemand.Shared,
				false, false, false, true),
			wasmExecution = PlanLowerer.lower(wasmPlan,
				new LoweringContext(wasmEnv, {
					project: resolvedWasmGc,
					output: new TargetLayout(wasmEnv).wasmModulePath("main"),
					compilerHome: sdk(),
					skipUnsupportedWasmNative: true
				}));
		expect(!wasmPlan.toDebugString().contains("NativeSharedLibrary"),
			"wasm-gc plan must not include host-only NativeSharedLibrary artifacts");
		for (act in wasmExecution.actions)
			expect(!act.id.key().startsWith("native-cmake-"),
				'wasm-gc lowered plan must not include host-only CMake action ${act.id.key()}');

		// 3. A package explicitly targeting wasm32 still validates inputs and plans native artifacts for wasm32.
		ensureDirectory(Paths.join([wasmNativeDep, "src", "wasmnative"]));
		HostFiles.writeText(Paths.join([wasmNativeDep, "src", "wasmnative", "Api.hx"]),
			"package wasmnative;\nclass Api {\n\tpublic static function ok():Int return 1;\n}\n");
		HostFiles.writeText(Paths.join([wasmNativeDep, "haxeon.toml"]),
			'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\nnullSafety = "strict"\n\n'
			+ '[package]\nname = "wasm_native"\n\n'
			+ '[native]\ntargets = ["host", "wasm32"]\nsources = ["native/missing_wasm.c"]\n');
		ensureDirectory(Paths.join([wasmAppDir, "src"]));
		HostFiles.writeText(Paths.join([wasmAppDir, "src", "Main.hx"]),
			'import wasmnative.Api;\nclass Main {\n\tpublic static function main():Void { Api.ok(); }\n}\n');
		var wasmAppManifest = Paths.join([wasmAppDir, "haxeon.toml"]);
		HostFiles.writeText(wasmAppManifest,
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\nscopeSourceRoots = false\nnullSafety = "strict"\n\n'
			+ '[package]\nname = "explicit_wasm_native_app"\n\n'
			+ '[dependencies]\nwasm_native = { path = "../wasm_native" }\n');
		expectThrows(() -> resolver.resolve(wasmAppManifest, null, false, wasm32), "native source");
		// On wasm-gc, wasm_native (targets = ["host", "wasm32"]) does NOT target wasm-gc, so it is skipped.
		var resolvedExplicitOnGc = resolver.resolve(wasmAppManifest, null, false, wasmGc);
		expect(resolvedExplicitOnGc.packages.get("wasm_native") != null,
			"wasm-gc resolution should skip a native package whose targets list only host and wasm32");

		// 4. End-to-end CLI: wasm-gc check, plan, and full build succeed; wasm32 build succeeds; host plan still fails.
		var checkGc = ProcessRunner.captureBytes(launcher, [
			"check",
			"--target",
			"wasm-gc",
			"--project",
			appDir
		], root);
		expect(checkGc.status == 0,
			'haxeon check --target wasm-gc must succeed with host-only CMake deps (exit=${checkGc.status}):\n${checkGc.stderr.toString()}\n${checkGc.stdout.toString()}');

		var planGc = ProcessRunner.captureBytes(launcher, [
			"build",
			"--target",
			"wasm-gc",
			"--plan",
			"--project",
			appDir
		], root);
		var planGcOut = planGc.stdout.toString() + planGc.stderr.toString();
		expect(planGc.status == 0 && !planGcOut.contains("native-cmake-"),
			'haxeon build --target wasm-gc --plan must succeed without host CMake actions (exit=${planGc.status}):\n$planGcOut');

		var buildGc = ProcessRunner.captureBytes(launcher, [
			"build",
			"--target",
			"wasm-gc",
			"--project",
			appDir
		], root);
		expect(buildGc.status == 0 && HostFiles.exists(Paths.join([appDir, "build", "wasm-gc", "main.wasm"])),
			'haxeon build --target wasm-gc must produce main.wasm (exit=${buildGc.status}):\n${buildGc.stderr.toString()}\n${buildGc.stdout.toString()}');

		var buildWasm32 = ProcessRunner.captureBytes(launcher, [
			"build",
			"--target",
			"wasm32",
			"--project",
			appDir
		], root);
		expect(buildWasm32.status == 0 && HostFiles.exists(Paths.join([appDir, "build", "wasm32", "main.wasm"])),
			'haxeon build --target wasm32 must produce main.wasm (exit=${buildWasm32.status}):\n${buildWasm32.stderr.toString()}\n${buildWasm32.stdout.toString()}');

		var hostPlan = ProcessRunner.captureBytes(launcher, [
			"build",
			"--plan",
			"--project",
			appDir
		], root);
		var hostPlanOut = hostPlan.stderr.toString() + hostPlan.stdout.toString();
		expect(hostPlan.status != 0 && hostPlanOut.contains("native CMake"),
			'host haxeon build --plan must still fail on missing native CMake inputs (exit=${hostPlan.status}):\n$hostPlanOut');

		FileTree.removeAll(root).unwrap();
	}

}
