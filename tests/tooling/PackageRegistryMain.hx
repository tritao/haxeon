import BuildSystemTestSupport.RecordingSourceAcquirer;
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
import driver.NamedMains;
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
import project.Sdk;
import project.sources.HaxelibSourceAcquirer;
import project.sources.PackageSourceCodec;
import project.sources.PackageSourceTools;
import project.sources.PathSourceAcquirer;
import project.sources.ProjectSourceAcquirer;
import project.sources.RegistryIndex;
import project.sources.RegistryPublisher;
import project.sources.RegistrySourceAcquirer;
import project.sources.SourceAcquirer;
import runtime.ValueText;
import std.bytes.Bytes;
import std.fs.FileTree;
import std.fs.Files;
import std.json.JsonObject;
import std.process.Environment;
import std.thread.Mutex;
import std.thread.Semaphore;
import std.thread.Thread;
#if (target.threaded && !eval)
#end

class PackageRegistryMain {
	static function main():Void {
		testProjectDiscovery();
		testCompilationUnitDagActions();
		testCompilationUnitsAfterTheirDependencies();
		testShaderPackagesCompileWithTheProject();
		testFfiProjectIntegration();
		testCompilerInputs();
		testOfflineGitResolution();
		testPackageSourceModel();
		testPathDependencyManifestFile();
		testLaunchIdentity();
		testPackageCompatibility();
		testHaxelibAdapter();
		testRegistryAdapter();
		testDefaultRegistryShorthand();
		testRegistryPublisher();
		testLiveRegistry();
		testCheckoutRegistry();
		testRegistryRepick();
		testRegistryPatch();
		testResolverDelegatesAcquisition();
		testAlternateRootManifest();
		testLockfileRoundTrip();
		testNativeDependencyScanning();
		println("PASS: package discovery, registry, lockfile, resolver, and native dependency scanning");
	}

	static function testProjectDiscovery():Void {
		var root = temporaryDirectory("discovery"),
			app = Paths.join([root, "app"]),
			foo = Paths.join([root, "foo"]),
			bar = Paths.join([root, "bar"]);
		writePackage(app,
			'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"dependencies":{"foo":{"path":"../foo"}}}',
			["src/Main.hx"]);
		writePackage(foo,
			'{"version":1,"package":{"name":"foo"},"sourceRoots":["src"],"dependencies":{"bar":{"path":"../bar"}},"native":{"sources":["native/foo.c"],"includeDirs":["native"],"std":"c++20"}}',
			[
				"src/Foo.hx",
				"native/foo.c",
				"native/foo.h"
			]);
		writePackage(bar, '{"version":1,"package":{"name":"bar"},"sourceRoots":["src"]}', ["src/Bar.hx"]);
		var project = ProjectDiscovery.discover(Paths.join([app, "haxeon.toml"]));
		expect(project.rootPackage.name == "app", "root package should be identified");
		expect(project.packages.names().join(",") == "bar,foo,app",
			"nested packages should be ordered dependency-first");
		expect(Needed.present(project.packages.get("foo"), "project.packages.get(\"foo\")").nativeSources.length == 1
			&& Needed.present(project.packages.get("foo"), "project.packages.get(\"foo\")").includeDirs.length == 1,
			"native package metadata should be resolved");
		expect(Needed.present(Needed.present(project.packages.get("foo"),
			"project.packages.get(\"foo\")").manifest.native,
			"Needed.present(project.packages.get(\"foo\"), \"project.packages.get(\\\"foo\\\")\").manifest.native")
			.standard == "c++20",
			"native language standards should be resolved from package metadata");
		expect(project.rootPackage.sources.length == 1 && project.rootPackage.sources[0].contains("Main.hx"),
			"source roots should expand into a deterministic Haxe source manifest");
		var environment = new BuildEnvironment(project.root, Paths.join([project.root, "build"])),
			plan = BuildPlanner.project(project, BuildIntent.Build, environment.target, NativeArtifactDemand.Shared),
			execution = PlanLowerer.lower(plan,
				new LoweringContext(environment, {
					project: project,
					output: new TargetLayout(environment).hashLinkModulePath("main"),
					compilerHome: sdk()
				})),
			executionText = execution.toDebugString();
		expect(plan.toExplainString().contains("reason: requested output")
			&& plan.toExplainString().contains("detail library: foo"),
			"plan explanations should identify requested outputs and provider details");
		expect(executionText.contains("kind: process")
			&& executionText.contains("kind: compiler")
			&& executionText.contains("outputs:"),
			"execution plans should expose action kinds and outputs");
		expect(plan.toDebugString().contains("foo:NativeSharedLibrary"),
			"the package build plan should require its shared native library");
		expect(!plan.toDebugString().contains("foo:NativeStaticLibrary"),
			"the package build plan should not create an unrequested native archive");
		expect(executionText.contains("Compile C")
			&& !executionText.contains("Archive foo")
			&& executionText.contains("Link shared library foo")
			&& executionText.contains("Compile Haxe package"),
			"native sources, the requested shared library, and Haxe compilation should lower to concrete actions");
		// The compiler reads only FFI interfaces and compilation units, so it does not wait for native package actions.
		var compileAction = compilerAction(execution);
		expect(compileAction != null && [
			for (dep in Needed.present(compileAction, "compileAction").dependencies)
				if (dep.key().startsWith("native-")) dep
		].length == 0,
			"the Haxe compiler request must not wait for native package actions");
		var hasDescriptorBinary = false, hasDescriptorJson = false;
		for (output in Needed.present(compileAction, "compileAction").outputs) {
			hasDescriptorBinary = hasDescriptorBinary || output.endsWith(".descriptors");
			hasDescriptorJson = hasDescriptorJson || output.endsWith(".descriptors.json");
		}
		expect(hasDescriptorBinary && hasDescriptorJson,
			"project module builds must track both descriptor sidecar outputs");
		expect(execution.actions.length > 1, "the native package actions are still part of the plan");
		// ... but whatever runs the module waits for everything built for it, the native libraries it loads included.
		if (HostSystem.systemName() != "Windows") {
			var member = new LoweredWorkspaceProject("app", project,
				new TargetLayout(environment).hashLinkModulePath("main"),
				[for (action in execution.actions) action.id]),
				tests = WorkspaceBuild.withTests(new LoweredWorkspace(environment, execution, [member],
					execution.actions.length, new Map()), sdk()),
				testAction = [
					for (action in tests.actions)
						if (action.id.key().startsWith("test:")) action
				][0];
			expect(testAction != null && [
				for (action in execution.actions)
					if (testAction.dependencies.indexOf(action.id) < 0) action
			].length == 0,
				"a workspace test must wait for the compile and the native actions of its project");
		}
		// Only live sessions ask the compiler to keep the history patches address a running module by.
		var compilerArguments = function(plan:ExecutionPlan):Array<String> {
			var compile = compilerAction(plan);
			return switch Needed.present(compile, "compile").action {
				case Compiler(_, arguments, _, _, _): arguments;
				default: [];
			};
		}, liveExecution = PlanLowerer.lower(plan,
			new LoweringContext(environment, {
				project: project,
				output: new TargetLayout(environment).hashLinkModulePath("main"),
				compilerHome: sdk(),
				live: true
			}));
		expect(compilerArguments(execution).indexOf("--live") < 0,
			"an ordinary build must not request live compiler history");
		expect(compilerArguments(liveExecution).indexOf("--live") >= 0,
			"a live build must request live compiler history");
		var wasmDiagnostic:Null<String> = null;
		try {
			BuildPlanner.project(project, BuildIntent.Build, Target.parse("wasm32"), NativeArtifactDemand.Shared);
		} catch (error:Dynamic) {
			wasmDiagnostic = ValueText.of(error);
		}
		expect(wasmDiagnostic != null
			&& wasmDiagnostic.contains("foo cannot be built for wasm32")
			&& wasmDiagnostic.contains("no wasm32 provider is available"),
			"unsupported native Wasm combinations should fail with a planning diagnostic");

		var staticPlan = BuildPlanner.project(project, BuildIntent.Build, environment.target,
			NativeArtifactDemand.Static),
			staticPlanText = staticPlan.toDebugString();
		expect(staticPlanText.contains("foo:NativeStaticLibrary")
			&& !staticPlanText.contains("foo:NativeSharedLibrary"),
			"an explicit static native demand should create only the archive");

		var missing = Paths.join([root, "missing-app"]);
		writePackage(missing,
			'{"version":1,"package":{"name":"missing-app"},"entry":"Main","dependencies":{"foo":{"path":"../absent"}}}',
			["src/Main.hx"]);
		expectThrows(() -> ProjectDiscovery.discover(Paths.join([missing, "haxeon.toml"])),
			"missing dependency paths should be reported");

		var duplicate = Paths.join([root, "duplicate"]),
			first = Paths.join([root, "first-shared"]),
			second = Paths.join([root, "second-shared"]),
			nested = Paths.join([duplicate, "foo"]);
		writePackage(duplicate,
			'{"version":1,"package":{"name":"duplicate"},"dependencies":{"foo":{"path":"foo"},"shared":{"path":"../first-shared"}}}',
			[]);
		writePackage(nested,
			'{"version":1,"package":{"name":"foo"},"dependencies":{"shared":{"path":"../../second-shared"}}}', []);
		writePackage(first, '{"version":1,"package":{"name":"shared"}}', []);
		writePackage(second, '{"version":1,"package":{"name":"shared"}}', []);
		expectThrows(() -> ProjectDiscovery.discover(Paths.join([duplicate, "haxeon.toml"])),
			"duplicate package names should be reported");

		var cycle = Paths.join([root, "cycle"]),
			child = Paths.join([cycle, "child"]);
		writePackage(cycle, '{"version":1,"package":{"name":"cycle"},"dependencies":{"child":{"path":"child"}}}', []);
		writePackage(child, '{"version":1,"package":{"name":"child"},"dependencies":{"cycle":{"path":".."}}}', []);
		expectThrows(() -> ProjectDiscovery.discover(Paths.join([cycle, "haxeon.toml"])),
			"path dependency cycles should be reported");
		FileTree.removeAll(root).unwrap();
	}

	/** A package with shaders, and one that reads it, take no unit: their generated modules are the project's. */
	static function testShaderPackagesCompileWithTheProject():Void {
		var root = temporaryDirectory("cu-shaders"),
			plain = Paths.join([root, "plain"]),
			drawn = Paths.join([root, "drawn"]),
			scene = Paths.join([root, "scene"]),
			app = Paths.join([root, "app"]);
		writePackage(plain, '{"version":1,"package":{"name":"plain"},"sourceRoots":["src"]}', ["src/Plain.hx"]);
		writePackage(drawn, '{"version":1,"package":{"name":"drawn"},"sourceRoots":["src"]}',
			["src/Drawn.hx", "src/shaders/Quad.glsl"]);
		writePackage(scene,
			'{"version":1,"package":{"name":"scene"},"sourceRoots":["src"],"dependencies":{"drawn":{"path":"../drawn"}}}',
			["src/Scene.hx"]);
		writePackage(app,
			'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"dependencies":{"plain":{"path":"../plain"},"scene":{"path":"../scene"}}}',
			["src/Main.hx"]);
		var project = ProjectDiscovery.discover(Paths.join([app, "haxeon.toml"])),
			environment = new BuildEnvironment(project.root, Paths.join([project.root, "build"])),
			plan = BuildPlanner.project(project, BuildIntent.Build, environment.target, NativeArtifactDemand.Shared),
			units = [for (a in plan.artifacts) if (a.id.kind == ArtifactKind.CompilationUnit) a.id.packageId];
		expect(units.join(",") == "plain", 'only plain should compile as a unit, got ${units.join(",")}');
		FileTree.removeAll(root).unwrap();
	}

	/** A unit is lowered after the units it reads, whatever their names: the plan keeps its artifacts in key order. */
	static function testCompilationUnitsAfterTheirDependencies():Void {
		var root = temporaryDirectory("cu-order"),
			zeta = Paths.join([root, "zeta"]),
			alpha = Paths.join([root, "alpha"]),
			app = Paths.join([root, "app"]);
		writePackage(zeta, '{"version":1,"package":{"name":"zeta"},"sourceRoots":["src"]}', ["src/Zeta.hx"]);
		writePackage(alpha,
			'{"version":1,"package":{"name":"alpha"},"sourceRoots":["src"],"dependencies":{"zeta":{"path":"../zeta"}}}',
			["src/Alpha.hx"]);
		writePackage(app,
			'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"dependencies":{"alpha":{"path":"../alpha"}}}',
			["src/Main.hx"]);
		var project = ProjectDiscovery.discover(Paths.join([app, "haxeon.toml"])),
			environment = new BuildEnvironment(project.root, Paths.join([project.root, "build"])),
			plan = BuildPlanner.project(project, BuildIntent.Build, environment.target, NativeArtifactDemand.Shared),
			execution = PlanLowerer.lower(plan, new LoweringContext(environment, {
				project: project,
				output: new TargetLayout(environment).hashLinkModulePath("app"),
				compilerHome: sdk(),
				unitCache: Paths.join([root, "unit-cache"])
			}));
		function findUnit(name:String):Null<ExecutionAction> {
			for (a in execution.actions)
				if (a.id.key().startsWith('compile-unit:$name:'))
					return a;
			return null;
		}
		var zetaAct = Needed.present(findUnit("zeta"), "zeta unit action"),
			alphaAct = Needed.present(findUnit("alpha"), "alpha unit action");
		expect([for (id in alphaAct.dependencies) id.key()].indexOf(zetaAct.id.key()) >= 0,
			"alpha's unit must depend on zeta's, which sorts after it");
		FileTree.removeAll(root).unwrap();
	}

	static function testCompilationUnitDagActions():Void {
		var root = temporaryDirectory("cu-dag"),
			core = Paths.join([root, "core"]),
			left = Paths.join([root, "left"]),
			right = Paths.join([root, "right"]),
			app = Paths.join([root, "app"]),
			appTwo = Paths.join([root, "app2"]);
		writePackage(core, '{"version":1,"package":{"name":"core"},"sourceRoots":["src"]}', ["src/Core.hx"]);
		writePackage(left,
			'{"version":1,"package":{"name":"left"},"sourceRoots":["src"],"dependencies":{"core":{"path":"../core"}}}',
			["src/Left.hx"]);
		writePackage(right,
			'{"version":1,"package":{"name":"right"},"sourceRoots":["src"],"dependencies":{"core":{"path":"../core"}}}',
			["src/Right.hx"]);
		writePackage(app,
			'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"dependencies":{"left":{"path":"../left"},"right":{"path":"../right"}}}',
			["src/Main.hx"]);
		writePackage(appTwo,
			'{"version":1,"package":{"name":"app2"},"entry":"Main","sourceRoots":["src"],"dependencies":{"core":{"path":"../core"}}}',
			["src/Main.hx"]);

		var project = ProjectDiscovery.discover(Paths.join([app, "haxeon.toml"])),
			environment = new BuildEnvironment(project.root, Paths.join([project.root, "build"])),
			plan = BuildPlanner.project(project, BuildIntent.Build, environment.target, NativeArtifactDemand.Shared);

		var unitArtifacts = [for (a in plan.artifacts) if (a.id.kind == ArtifactKind.CompilationUnit) a];
		expect([for (a in unitArtifacts) a.id.packageId].join(",") == "core,left,right",
			'expected CompilationUnit artifacts in topological order core,left,right, got ${[for (a in unitArtifacts) a.id.packageId].join(",")}');

		var unitCacheDir = Paths.join([root, "unit-cache"]),
			execution = PlanLowerer.lower(plan, new LoweringContext(environment, {
				project: project,
				output: new TargetLayout(environment).hashLinkModulePath("app"),
				compilerHome: sdk(),
				unitCache: unitCacheDir
			}));
		function findUnit(name:String):Null<ExecutionAction> {
			for (a in execution.actions)
				if (a.id.key().startsWith('compile-unit:$name:'))
					return a;
			return null;
		}
		function hasDep(action:ExecutionAction, dep:ExecutionAction):Bool
			return [for (id in action.dependencies) id.key()].indexOf(dep.id.key()) >= 0;

		var coreAct = Needed.present(findUnit("core"), "core unit action"),
			leftAct = Needed.present(findUnit("left"), "left unit action"),
			rightAct = Needed.present(findUnit("right"), "right unit action"),
			projectAct = Needed.present(compilerAction(execution), "root project compile action");

		expect(coreAct.dependencies.length == 0, "leaf unit core must have no unit dependencies");
		expect(hasDep(leftAct, coreAct) && !hasDep(leftAct, rightAct),
			"left unit must depend only on core so left and right run in parallel");
		expect(hasDep(rightAct, coreAct) && !hasDep(rightAct, leftAct),
			"right unit must depend only on core so left and right run in parallel");
		expect(hasDep(projectAct, coreAct) && hasDep(projectAct, leftAct) && hasDep(projectAct, rightAct),
			"root module compile action must depend on all dependency CompilationUnit actions");

		var leftArgs = switch leftAct.action {
			case Compiler(_, args, _, _, _): args;
			case _: [];
		};
		expect(leftArgs.indexOf("--compile-unit=left") >= 0
			&& leftArgs.indexOf('--unit-cache=$unitCacheDir') >= 0
			&& [for (a in leftArgs) if (a.startsWith("--unit-stamp=")) a].length == 1,
			'unit action must invoke --compile-unit=left, --unit-cache=$unitCacheDir, and --unit-stamp=...');

		var projectArgs = switch projectAct.action {
			case Compiler(_, args, _, _, _): args;
			case _: [];
		};
		var projectUnitInputs = [for (a in projectArgs) if (a.startsWith("--unit-input=")) a];
		expect(projectUnitInputs.length == 3,
			'root project compile action must receive 3 --unit-input= stamps (core,left,right), got ${projectUnitInputs.join(", ")}');

		// Verify --unit-cache=off skips lowering CompilationUnit actions.
		var offExecution = PlanLowerer.lower(plan, new LoweringContext(environment, {
			project: project,
			output: new TargetLayout(environment).hashLinkModulePath("app"),
			compilerHome: sdk(),
			unitCache: "off"
		}));
		var offUnits = [for (a in offExecution.actions) if (a.id.key().startsWith("compile-unit:")) a];
		expect(offUnits.length == 0, "--unit-cache=off must not lower CompilationUnit actions");

		// Verify WorkspaceBuild.lower deduplicates shared library unit compilations (core) across projects.
		var wsPath = Paths.join([root, "workspace.json"]);
		HostFiles.writeText(wsPath, DynamicJson.stringify({
			version: 1,
			buildDir: "ws-build",
			projects: [
				{name: "app", path: "app/haxeon.toml", tags: []},
				{name: "app2", path: "app2/haxeon.toml", tags: []}
			]
		}));
		var wsManifest = build.WorkspaceManifest.load(wsPath);
		var loweredWs = WorkspaceBuild.lower(wsManifest, wsManifest.projects, ProjectDiscovery.discover, sdk(), []);
		var coreWsUnits = [
			for (a in loweredWs.plan.actions)
				if (a.id.key().startsWith("compile-unit:core:")) a
		];
		expect(coreWsUnits.length == 1,
			'WorkspaceBuild.lower must deduplicate shared core CompilationUnit action (got ${coreWsUnits.length})');
		FileTree.removeAll(root).unwrap();
	}

	/**
	 * Two workspace projects that traverse a shared library's dependencies in opposite DFS orders must still emit identical
	 * canonical `compile-unit` commands so `WorkspaceBuild.lower` merges them without conflict.
	 */
	static function testNativeDependencyScanning():Void {
		var root = temporaryDirectory("native-dependencies"),
			includeDirectory = Paths.join([root, "include"]),
			source = Paths.join([root, "source.c"]),
			first = Paths.join([includeDirectory, "first.h"]),
			second = Paths.join([includeDirectory, "second.h"]);
		ensureDirectory(includeDirectory);
		HostFiles.writeText(source, '#include "first.h"\nint value(void) { return SECOND; }\n');
		HostFiles.writeText(first, '#include "second.h"\n');
		HostFiles.writeText(second, '#define SECOND 42\n');
		var dependencies = NativeDependencyScanner.dependencies(source, [includeDirectory]);
		expect(dependencies.length == 2 && dependencies[0].contains("first.h")
			&& dependencies[1].contains("second.h"),
			"native dependency scanning should follow recursive local includes");
		FileTree.removeAll(root).unwrap();
	}

	static function testFfiProjectIntegration():Void {
		var root = temporaryDirectory("ffi-project"),
			app = Paths.join([root, "app"]),
			manifestPath = Paths.join([app, "ffi", "fixture.ffi.json"]),
			headerPath = Paths.join([app, "headers", "fixture.hpp"]);
		writePackage(app,
			'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"ffi":{"imports":["ffi/fixture.ffi.json"]}}',
			["src/Main.hx"]);
		ensureDirectory(Paths.directory(manifestPath));
		ensureDirectory(Paths.directory(headerPath));
		HostFiles.writeText(headerPath, "namespace fixture { class Widget { public: void reset() noexcept; }; }\n");
		HostFiles.writeText(manifestPath,
			'{"version":1,"name":"fixture","language":"c++","profile":"direct","header":"../headers/fixture.hpp","std":"c++20","library":"fixture","interface":"Fixture","select":["fixture::Widget::reset"],"projection":true}\n');
		var project = ProjectDiscovery.discover(Paths.join([app, "haxeon.toml"]));
		expect(project.rootPackage.ffiImports.length == 1
			&& project.rootPackage.ffiImports[0].config.name == "fixture"
			&& project.rootPackage.ffiImports[0].config.profile == "direct"
			&& project.rootPackage.ffiImports[0].header == HostFiles.fullPath(headerPath),
			"project resolution should load FFI recipes relative to the package");
		expectThrows(() -> FfiImportManifest.parse("/tmp/direct.ffi.json",
			'{"version":1,"name":"direct","language":"c++","profile":"direct","header":"fixture.hpp","library":"fixture","cxxThunks":true}'),
			"direct C++ FFI profiles should reject generated thunks");
		// The compiler home is the checkout's SDK: the FFI import runs its own `haxeon`, in the SDK's bin.
		var environment = new BuildEnvironment(project.root, Paths.join([project.root, "build"])),
			plan = BuildPlanner.project(project, BuildIntent.Build, environment.target, NativeArtifactDemand.Shared),
			execution = PlanLowerer.lower(plan,
				new LoweringContext(environment, {
					project: project,
					output: new TargetLayout(environment).hashLinkModulePath("main"),
					compilerHome: sdk()
				})),
			planText = plan.toDebugString(),
			executionText = execution.toDebugString();
		expect(planText.contains("app:FfiInterface")
			&& executionText.contains("Import c++ FFI fixture")
			&& executionText.contains("projection.sources")
			&& executionText.contains("Compile Haxe package"),
			"project FFI recipes should become build artifacts before Haxe compilation");
		FileTree.removeAll(root).unwrap();
	}

	/** The one translation of a project into compiler inputs, which the build renders and the language server reads. */
	static function testCompilerInputs():Void {
		var root = temporaryDirectory("compiler-inputs"),
			app = Paths.join([root, "app"]),
			lib = Paths.join([root, "lib"]);
		writePackage(app,
			'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"defines":["app-flag"],"inline":false,"dependencies":{"lib":{"path":"../lib"}},"ffi":{"imports":["ffi/fixture.ffi.json"]}}',
			["src/Main.hx", "src/Zed.hx", "headers/fixture.hpp"]);
		ensureDirectory(Paths.join([app, "ffi"]));
		HostFiles.writeText(Paths.join([app, "ffi", "fixture.ffi.json"]),
			'{"version":1,"name":"fixture","language":"c++","profile":"direct","header":"../headers/fixture.hpp","std":"c++20","library":"fixture","interface":"Fixture","select":["fixture::Widget::reset"],"projection":true}\n');
		writePackage(lib,
			'{"version":1,"package":{"name":"lib"},"sourceRoots":["src","examples"],"unscopedSourceRoots":["examples"]}',
			["src/Value.hx", "examples/Example.hx"]);
		var project = ProjectDiscovery.discover(Paths.join([app, "haxeon.toml"])),
			hostLayout = new TargetLayout(new BuildEnvironment(project.root, Paths.join([project.root, "build"]))),
			host = CompilerInputs.of(project, hostLayout),
			appRoot = Needed.present(project.packages.get("app"), "project.packages.get(\"app\")").sourceRoots[0],
			libRoot = Needed.present(project.packages.get("lib"), "project.packages.get(\"lib\")").sourceRoots[0];
		expect(host.target == "hl" && host.entry == "Main",
			"a host build compiles HashLink code from the manifest's entry");
		expect(host.roots.join(",") == Needed.present(project.packages.get("lib"),
			"project.packages.get(\"lib\")").sourceRoots.concat([appRoot]).join(","),
			"every package's source roots are compiler roots, dependencies first");
		expect(host.packageRoots.length == 1 && host.packageRoots[0].packageName == "lib"
			&& host.packageRoots[0].path == libRoot,
			"a dependency's scoped roots belong to its package; its unscoped roots and the root package's do not");
		var sorted = host.sources.copy();
		std.Comparison.sort(sorted);
		expect(host.sources.length == 4 && host.sources.join(",") == sorted.join(","),
			"the sources are every package's, sorted");
		expect(host.generatedFfi.length == 1
			&& host.generatedFfi[0].interfacePath == hostLayout.ffiInterfacePath("app", "fixture")
			&& host.generatedFfi[0].projectionRoot == hostLayout.ffiProjectionPath("app", "fixture"),
			"an FFI import is read from where the layout generates it");
		expect(host.defines.join(",") == "app-flag" && !host.inlineEnabled,
			"the manifest's defines and inlining carry over");
		var wasm = CompilerInputs.of(project,
			new TargetLayout(new BuildEnvironment(project.root, Paths.join([project.root, "build"]), BuildProfile.Debug,
			Target.parse("wasm32")))),
			android = CompilerInputs.of(project,
				new TargetLayout(new BuildEnvironment(project.root, Paths.join([project.root, "build"]),
				BuildProfile.Debug,
				Target.parse("android-arm64"))));
		expect(wasm.target == "wasm32" && wasm.generatedFfi[0].interfacePath.contains("wasm32"),
			"a Wasm layout compiles Wasm and reads FFI imports from its own directory");
		expect(android.target == "hl" && android.defines.join(",") == "android,app-flag",
			"an Android build compiles HashLink code with the android define");
		// The CLI builds wasm32 through the structured build, whatever target the manifest names.
		expect(BuildPlanner.project(ProjectDiscovery.discover(Paths.join([lib, "haxeon.toml"])), BuildIntent.Build,
			Target.parse("wasm32"), NativeArtifactDemand.Shared)
			.toDebugString()
			.contains("lib:WasmModule"), "a wasm32 build plans a Wasm module");
		// The build passes exactly these to the compiler.
		var environment = new BuildEnvironment(project.root, Paths.join([project.root, "build"])),
			execution = PlanLowerer.lower(BuildPlanner.project(project, BuildIntent.Build, environment.target,
				NativeArtifactDemand.Shared),
				new LoweringContext(environment, {
					project: project,
					output: hostLayout.hashLinkModulePath("main"),
					compilerHome: sdk()
				})),
			arguments = switch Needed.present(compilerAction(execution), "compilerAction(execution)").action {
				case Compiler(_, arguments, _, _, _): arguments;
				case _: [];
			};
		for (expected in [
			"--target=hl",
			'--package-root=lib=$libRoot',
			"--root=" + appRoot,
			"--ffi-interface=" + host.generatedFfi[0].interfacePath,
			"--define=app-flag",
			"--no-inline"
		])
			expect(arguments.indexOf(expected) >= 0, 'the compile request should pass $expected');
		expect(arguments.indexOf('--package-root=app=$appRoot') < 0,
			"the root package is not scoped when its entry is outside it");
		expect(arguments.indexOf("--live") < 0, "a host build is not live unless asked");
		// An Android module is built live for the debug host, with the baseline its edits compile against and main's stable ID.
		var androidTarget = Target.parse("android"),
			androidEnvironment = new BuildEnvironment(project.root, Paths.join([project.root, "build"]),
				BuildProfile.Release,
				androidTarget),
			module = new TargetLayout(androidEnvironment).hashLinkModulePath("app");
		function androidCompile(?baseline:String):ExecutionAction
			return Needed.present(compilerAction(PlanLowerer.lower(BuildPlanner.project(project, BuildIntent.Build,
				androidTarget,
				NativeArtifactDemand.Shared),
				new LoweringContext(androidEnvironment, {
					project: project,
					output: module,
					compilerHome: sdk(),
					developmentMetadata: false,
					baseline: baseline
				}))), "android compiler action");
		function compilerArguments(action:ExecutionAction):Array<String>
			return switch action.action {
				case Compiler(_, arguments, _, _, _): arguments;
				case _: [];
			};
		var androidBuild = androidCompile(), androidArguments = compilerArguments(androidBuild);
		for (expected in [
			"--live",
			"--build-mode=development",
			"--define=android",
			"--baseline-output=" + module + ".hcs"
		])
			expect(androidArguments.indexOf(expected) >= 0, 'an Android compile request should pass $expected');
		expect(androidBuild.outputs.indexOf(module + ".hcs") >= 0
			&& androidBuild.outputs.indexOf(module + ".hli") >= 0,
			"an Android build declares its baseline and runtime identity");
		expect(!androidArguments.exists(argument -> argument.startsWith("--baseline=")),
			"a build compiles against no baseline");
		var baseline = module + ".hcs", edit = androidCompile(baseline);
		expect(compilerArguments(edit).indexOf("--baseline=" + baseline) >= 0 && edit.inputs.indexOf(baseline) >= 0,
			"an edit compiles against the baseline, which is one of its inputs");
		expect(module == ProjectBuild.androidModulePath(project, androidTarget),
			"the CLI and Gradle find the module where the build writes it");
		FileTree.removeAll(root).unwrap();
	}

	/**
	 * Offline resolution (the editor's) takes a Git dependency only from the source cache, at the commit the lockfile names: it
	 * neither resolves a ref nor clones.
	 */
	static function testOfflineGitResolution():Void {
		var root = temporaryDirectory("offline-git"),
			repository = Paths.join([root, "repository"]),
			app = Paths.join([root, "app"]);
		var restore = NamedMains.keeping(["HAXEON_SOURCE_CACHE"]);
		writePackage(repository, '{"version":1,"package":{"name":"dep"},"sourceRoots":["src"]}', ["src/Dep.hx"]);
		var git = (arguments:Array<String>) -> ProcessRunner.capture("git", ["-C", repository].concat(arguments));
		for (command in [
			["init", "-q"],
			["add", "-A"],
			["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "dep"]
		])
			expect(git(command).status == 0, "could not prepare the Git fixture");
		var commit = git(["rev-parse", "HEAD"]).output.trim();
		Environment.setVariable("HAXEON_SOURCE_CACHE", Paths.join([root, "cache"]));
		try {
			writePackage(app,
				'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"dependencies":{"dep":{"git":"$repository","rev":"$commit"}}}',
				["src/Main.hx"]);
			var manifest = Paths.join([app, "haxeon.toml"]);
			expectThrows(() -> ProjectDiscovery.resolve(manifest, null, true),
				"offline resolution must not clone a dependency missing from the source cache");
			expect(ProjectDiscovery.resolve(manifest).packages.get("dep") != null,
				"online resolution clones the dependency");
			expect(ProjectDiscovery.resolve(manifest, null, true).packages.get("dep") != null,
				"offline resolution uses the cached checkout");
			writePackage(app,
				'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"dependencies":{"dep":{"git":"$repository","rev":"HEAD"}}}',
				["src/Main.hx"]);
			expectThrows(() -> ProjectDiscovery.resolve(manifest, null, true),
				"offline resolution must not ask the remote what a ref names");
			HostFiles.writeText(ProjectDiscovery.lockfilePath(manifest),
				ProjectDiscovery.resolve(manifest).lockfile.toJson());
			expect(ProjectDiscovery.resolve(manifest, null, true).packages.get("dep") != null,
				"offline resolution follows the lockfile's commit for a ref");
		} catch (error:Dynamic) {
			restore();
			FileTree.removeAll(root).unwrap();
			throw error;
		}
		restore();
		FileTree.removeAll(root).unwrap();
	}

	static function testPackageSourceModel():Void {
		var manifest = PackageManifest.parse("/tmp/example/haxeon.toml",
			'sourceRoots = ["src", "examples"]\nunscopedSourceRoots = ["examples"]\n\n[package]\nname = "app"\n\n[dependencies]\ngit-dependency = { git = "https://example.invalid/foo.git", rev = "main" }\npath-dependency = { path = "../path-dependency" }\n');
		expect(manifest.packageId.equals(new project.PackageId("app")),
			"package manifests should expose stable package identity");
		expect(manifest.unscopedSourceRoots.length == 1 && manifest.unscopedSourceRoots[0] == "examples",
			"packages should select source roots that remain outside their namespace");
		var git = manifest.dependencies.get("git-dependency"),
			path = manifest.dependencies.get("path-dependency");
		expect(git != null && path != null
			&& PackageSourceTools.describe(git.source) == "git:https://example.invalid/foo.git@main",
			"git dependency metadata should remain a source declaration");
		expect(switch Needed.present(path, "path").source {
			case project.sources.PackageSource.Path(value): value == "../path-dependency";
			case _: false;
		}, "path dependency metadata should remain a path source declaration");
	}

	static function testPathDependencyManifestFile():Void {
		var root = temporaryDirectory("path-manifest-file"),
			tools = Paths.join([root, "tools"]),
			app = Paths.join([root, "app"]);
		// One directory, two packages: its default manifest and a named one beside it.
		writePackage(tools, '{"version":1,"package":{"name":"tools"},"sourceRoots":["src"]}', ["src/Tools.hx"]);
		HostFiles.writeText(Paths.join([tools, "haxeon.preview.toml"]),
			'version = 1\nsourceRoots = ["preview"]\n\n[package]\nname = "tools-preview"\n');
		ensureDirectory(Paths.join([tools, "preview"]));
		writePackage(app,
			'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"dependencies":{"tools":{"path":"../tools"},"tools-preview":{"path":"../tools/haxeon.preview.toml"}}}',
			["src/Main.hx"]);
		var project = ProjectDiscovery.resolve(Paths.join([app, "haxeon.toml"]));
		var preview = project.packages.get("tools-preview"), plain = project.packages.get("tools");
		expect(preview != null
			&& Paths.normalize(preview.manifestPath) == Paths.normalize(HostFiles.fullPath(Paths.join([
				tools,
				"haxeon.preview.toml"
			])))
			&& preview.sourceRoots.length == 1
			&& Paths.normalize(preview.sourceRoots[0]).endsWith("/preview"),
			"a path dependency naming a manifest file resolves that manifest");
		expect(plain != null && preview != null
			&& Paths.normalize(plain.manifestPath)
			== Paths.normalize(HostFiles.fullPath(Paths.join([tools, "haxeon.toml"])))
			&& Paths.normalize(plain.root) == Paths.normalize(preview.root),
			"the directory's default manifest stays a package of its own");
		HostFiles.writeText(Paths.join([app, "haxeon.toml"]),
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n\n[dependencies]\ntools-preview = { path = "../tools/missing.toml" }\n');
		expectThrows(() -> ProjectDiscovery.resolve(Paths.join([app, "haxeon.toml"])),
			"a path dependency naming a missing manifest file is an error");
		FileTree.removeAll(root).unwrap();
	}

	static function testLaunchIdentity():Void {
		var root = temporaryDirectory("launch-identity"),
			command = Paths.join([root, "hl"]),
			module = Paths.join([root, "main.hl"]),
			libraries = Paths.join([root, "native"]);
		ensureDirectory(libraries);
		HostFiles.writeText(command, "vm");
		HostFiles.writeText(module, "module");
		HostFiles.writeText(module + ".build-id", "first-build\n");
		HostFiles.writeText(Paths.join([libraries, "libkit.so.1"]), "kit");
		HostFiles.writeText(Paths.join([libraries, "notes.txt"]), "notes");
		function identity():String
			return cli.LaunchIdentity.of(command, module, [libraries, Paths.join([root, "missing"])]);
		var first = identity();
		expect(identity() == first, "an unchanged launch keeps its identity");
		HostFiles.writeText(Paths.join([libraries, "notes.txt"]), "other notes");
		expect(identity() == first, "a file that is not a library does not change the identity");
		HostFiles.writeText(Paths.join([libraries, "libkit.so.1"]), "kit rebuilt");
		var library = identity();
		expect(library != first, "a library's content changes the identity");
		HostFiles.writeText(Paths.join([libraries, "libextra.dylib"]), "extra");
		var added = identity();
		expect(added != library, "an added library changes the identity");
		HostFiles.writeText(module + ".build-id", "second-build\n");
		var rebuilt = identity();
		expect(rebuilt != added, "a module with another build id changes the identity");
		HostFiles.writeText(command, "another vm");
		expect(identity() != rebuilt, "another executable changes the identity");
		FileTree.removeAll(root).unwrap();
	}

	static function testPackageCompatibility():Void {
		var manifest = PackageManifest.parse("/tmp/compatible/haxeon.toml",
			'[package]\nname = "compatible"\n\n[compatibility]\nhaxeon = ">=0.3"\ntargets = ["host"]\nruntimeAbi = "2"\n');
		manifest.compatibility.validate("compatible", Target.detectHost());
		var rejected:Null<String> = null;
		try {
			manifest.compatibility.validate("compatible", Target.parse("wasm32"));
		} catch (error:Dynamic) {
			rejected = ValueText.of(error);
		}
		expect(rejected != null && rejected.contains("does not support target wasm32"),
			"package compatibility should reject unsupported targets before compilation");
		var badVersion = PackageManifest.parse("/tmp/incompatible/haxeon.toml",
			'[package]\nname = "incompatible"\n\n[compatibility]\nhaxeon = ">=0.4"\n');
		rejected = null;
		try {
			badVersion.compatibility.validate("incompatible", Target.detectHost());
		} catch (error:Dynamic) {
			rejected = ValueText.of(error);
		}
		expect(rejected != null
			&& rejected.contains("requires Haxeon"),
			"package compatibility should reject incompatible Haxeon versions");
	}

	static function testHaxelibAdapter():Void {
		var root = temporaryDirectory("haxelib"),
			app = Paths.join([root, "app"]),
			cache = Paths.join([root, "cache"]),
			foo = Paths.join([cache, "foo", "1.0.0"]);
		writePackage(app, '{"package":{"name":"app"},"dependencies":{"foo":{"haxelib":"foo","version":"1.0.0"}}}', []);
		ensureDirectory(Paths.join([foo, "src"]));
		HostFiles.writeText(Paths.join([foo, "haxelib.json"]),
			'{"name":"foo","version":"1.0.0","classPath":"src","dependencies":{}}\n');
		HostFiles.writeText(Paths.join([foo, "src", "Foo.hx"]), "class Foo {}\n");
		var project = new PackageResolver(new HaxelibSourceAcquirer(cache)).resolve(Paths.join([app, "haxeon.toml"]));
		expect(Needed.present(project.packages.get("foo"), "project.packages.get(\"foo\")").source != null
			&& HostFiles.exists(Paths.join([
				foo,
				"haxeon.toml"
			])),
			"Haxelib metadata should be adapted into a cached Haxeon manifest");
		var bad = Paths.join([cache, "bad", "1.0.0"]);
		ensureDirectory(bad);
		HostFiles.writeText(Paths.join([bad, "haxelib.json"]),
			'{"name":"bad","version":"1.0.0","extraParams":["--macro","bad()"]}\n');
		var badApp = Paths.join([root, "bad-app"]);
		writePackage(badApp,
			'{"package":{"name":"bad-app"},"dependencies":{"bad":{"haxelib":"bad","version":"1.0.0"}}}', []);
		expectThrows(() -> new PackageResolver(new HaxelibSourceAcquirer(cache)).resolve(Paths.join([
			badApp,
			"haxeon.toml"
		])),
			"unsupported Haxelib compiler parameters should be diagnosed");
		FileTree.removeAll(root).unwrap();
	}

	static function testRegistryAdapter():Void {
		var root = temporaryDirectory("registry"),
			app = Paths.join([root, "app"]),
			cache = Paths.join([root, "cache"]),
			registryDirectory = Paths.join([cache, std.crypto.Sha256.digest(Bytes.ofString("local")).toHex()]),
			foo = Paths.join([registryDirectory, "foo", "1.1.0"]),
			checksum = "release-checksum";
		writePackage(app, '{"package":{"name":"app"},"dependencies":{"foo":{"registry":"local","version":"^1.0"}}}',
			[]);
		ensureDirectory(foo);
		HostFiles.writeText(Paths.join([foo, "haxeon.toml"]), 'sourceRoots = ["src"]\n\n[package]\nname = "foo"\n');
		ensureDirectory(Paths.join([foo, "src"]));
		HostFiles.writeText(Paths.join([foo, "src", "Foo.hx"]), "class Foo {}\n");
		HostFiles.writeText(Paths.join([foo, ".haxeon-checksum"]), checksum + "\n");
		ensureDirectory(registryDirectory);
		HostFiles.writeText(Paths.join([registryDirectory, "index.json"]),
			'{"version":1,"packages":{"foo":{"versions":[{"version":"1.2.0","checksum":"yanked","yanked":true},{"version":"1.1.0","checksum":"$checksum","targets":["host"]},{"version":"0.9.0","checksum":"old"}]}}}\n');
		var resolver = new PackageResolver(new RegistrySourceAcquirer(cache)),
			project = resolver.resolve(Paths.join([app, "haxeon.toml"])),
			entry = project.lockfile.get("foo");
		expect(entry != null && entry.resolvedRevision == "1.1.0" && entry.checksum == checksum,
			"registry resolution should select the highest non-yanked SemVer release and lock its checksum");
		var locked = resolver.resolve(Paths.join([app, "haxeon.toml"]), project.lockfile, true);
		expect(Needed.present(locked.packages.get("foo"), "locked.packages.get(\"foo\")").source != null,
			"locked registry releases should resolve through the same adapter");
		HostFiles.writeText(Paths.join([foo, ".haxeon-checksum"]), "tampered\n");
		expectThrows(() -> resolver.resolve(Paths.join([app, "haxeon.toml"])),
			"registry source checksums should be verified on every use");
		FileTree.removeAll(root).unwrap();
	}

	/** A dependency written as a bare version range comes from the registry named `haxeon`, in a JSON and in a TOML manifest. */
	static function testDefaultRegistryShorthand():Void {
		var root = temporaryDirectory("registry-shorthand"),
			cache = Paths.join([root, "cache"]),
			registryDirectory = Paths.join([cache, std.crypto.Sha256.digest(Bytes.ofString("haxeon")).toHex()]),
			foo = Paths.join([registryDirectory, "foo", "1.1.0"]),
			checksum = "release-checksum";
		ensureDirectory(Paths.join([foo, "src"]));
		HostFiles.writeText(Paths.join([foo, "haxeon.toml"]), 'sourceRoots = ["src"]\n\n[package]\nname = "foo"\n');
		HostFiles.writeText(Paths.join([foo, "src", "Foo.hx"]), "class Foo {}\n");
		HostFiles.writeText(Paths.join([foo, ".haxeon-checksum"]), checksum + "\n");
		HostFiles.writeText(Paths.join([registryDirectory, "index.json"]),
			'{"version":1,"packages":{"foo":{"versions":[{"version":"1.1.0","checksum":"$checksum"}]}}}\n');
		var json = Paths.join([root, "json"]), toml = Paths.join([root, "toml"]);
		ensureDirectory(Paths.join([json, "src"]));
		HostFiles.writeText(Paths.join([json, "haxeon.json"]),
			'{"package":{"name":"app"},"dependencies":{"foo":"^1.0"}}\n');
		ensureDirectory(Paths.join([toml, "src"]));
		HostFiles.writeText(Paths.join([toml, "haxeon.toml"]),
			'[package]\nname = "app"\n\n[dependencies]\nfoo = "^1.0"\n');
		var resolver = new PackageResolver(new RegistrySourceAcquirer(cache));
		var registrySource = project.sources.PackageSource.Registry("haxeon", "foo", "^1.0");
		for (manifest in [Paths.join([json, "haxeon.json"]), Paths.join([toml, "haxeon.toml"])]) {
			var entry = resolver.resolve(manifest).lockfile.get("foo");
			expect(entry != null && entry.resolvedRevision == "1.1.0" && entry.checksum == checksum,
				'a bare version range in $manifest should resolve from the haxeon registry');
			expect(entry != null && PackageSourceCodec.equal(entry.source, registrySource),
				'a bare version range in $manifest should lock as a haxeon registry source');
		}
		FileTree.removeAll(root).unwrap();
	}

	static function testRegistryPublisher():Void {
		var root = temporaryDirectory("registry-publish"),
			packageRoot = Paths.join([root, "package"]),
			registryRoot = Paths.join([root, "registry"]);
		writePackage(packageRoot,
			'{"package":{"name":"published"},"sourceRoots":["src"],"compatibility":{"targets":["host"]}}',
			["src/Published.hx"]);
		var checksum = RegistryPublisher.publish(Paths.join([packageRoot, "haxeon.toml"]), registryRoot, "published",
			"1.0.0",
			[]),
			destination = Paths.join([registryRoot, "published", "1.0.0"]);
		expect(checksum.byteLength() == 64 && HostFiles.exists(Paths.join([destination, ".haxeon-checksum"])),
			"registry publication should create a checksum-marked immutable release");
		expectThrows(() -> RegistryPublisher.publish(Paths.join([packageRoot, "haxeon.toml"]), registryRoot,
			"published",
			"1.0.0", []),
			"registry publication should reject replacing an existing version");
		FileTree.removeAll(root).unwrap();
	}

	/**
	 * A checkout's haxeon registry: live entries resolve from the package's directory under their registry name, with path
	 * dependencies between them as registry dependencies, as publishing writes them; a lockfile entry in range is kept as it is.
	 */
	static function testLiveRegistry():Void {
		var root = temporaryDirectory("live-registry"),
			registry = Paths.join([root, "sdk", "registry"]),
			foo = Paths.join([root, "packages", "foo"]),
			bar = Paths.join([root, "packages", "bar"]),
			app = Paths.join([root, "app"]);
		writePackage(foo,
			'{"package":{"name":"repo-foo"},"dependencies":{"repo-bar":{"path":"../bar"}},'
			+ '"publish":{"exclude":["tests","vendor/*/tests"]}}',
			["src/Foo.hx", "tests/FooTest.hx", "vendor/lib/src/Lib.hx", "vendor/lib/tests/LibTest.hx"]);
		writePackage(bar, '{"package":{"name":"repo-bar","friends":["repo-foo","foo-tests"]},'
			+ '"nativeFeatures":{"repo-foo":["io"],"other":["ui"]}}', ["src/Bar.hx"]);
		writePackage(app, '{"package":{"name":"app"},"dependencies":{"foo":"^0.3"}}', []);
		ensureDirectory(registry);
		HostFiles.writeText(Paths.join([registry, "index.json"]),
			'{"version":1,"packages":{"foo":{"versions":[{"version":"0.3.0","path":"../../packages/foo"}]},'
			+ '"bar":{"versions":[{"version":"0.3.0","path":"../../packages/bar"}]}}}\n');
		var resolver = new PackageResolver(new RegistrySourceAcquirer(Paths.join([root, "cache"]), registry)),
			manifest = Paths.join([app, "haxeon.toml"]),
			project = resolver.resolve(manifest),
			entry = project.lockfile.get("foo");
		expect(project.packages.get("foo") != null && project.packages.get("bar") != null
			&& Needed.present(project.packages.get("foo"), "project.packages.get(\"foo\")").root
			== Paths.normalize(HostFiles.fullPath(foo)),
			"a live registry package should resolve from its directory under its registry name, with its path dependency");
		expect(entry != null && entry.resolvedRevision == "0.3.0" && entry.checksum == null
			&& entry.dependencies.length == 1 && entry.dependencies[0].name == "bar",
			"a live registry package should lock its version, no checksum, and its dependencies by registry name");
		var released = new PackageLockfile([
			for (locked in project.lockfile.entries)
				locked.id.name == "foo" ? new PackageLockEntry(locked.id, locked.source, "0.3.7", "released-checksum",
				locked.dependencies) : locked
		]),
			kept = resolver.resolve(manifest, released, true).lockfile.get("foo");
		expect(kept != null && kept.resolvedRevision == "0.3.7" && kept.checksum == "released-checksum",
			"a live registry package should keep a lockfile's entry in range as it is");
		var loadedIndex = Needed.present(RegistryIndex.load(registry), "RegistryIndex.load");
		var published = PackageManifest.decode(Paths.join([foo, "haxeon.toml"]),
			RegistryPublisher.publishedManifest(Paths.join([foo, "haxeon.toml"]), "foo", "0.3.0",
			loadedIndex.liveDirectories()));
		var publishedPackage = published.object("package");
		expect(publishedPackage?.string("name") == "foo" && publishedPackage?.string("version") == "0.3.0"
			&& published.object("dependencies")?.string("bar") == "^0.3" && !published.has("publish"),
			"publishing should rename the package and turn its path dependency into a registry range");
		var publishedBar = PackageManifest.decode(Paths.join([bar, "haxeon.toml"]),
			RegistryPublisher.publishedManifest(Paths.join([bar, "haxeon.toml"]), "bar",
			"0.3.0",
			loadedIndex.liveDirectories()));
		function texts(table:Null<JsonObject>, name:String):String
			return [for (item in table?.array(name) ?? []) item.asText() ?? ""].join(",");
		expect(texts(publishedBar.object("package"), "friends") == "foo,foo-tests",
			"publishing should name a friend that is a registry package by its registry name, and keep any other friend's name");
		var features = publishedBar.object("nativeFeatures");
		expect(texts(features, "foo") == "io" && texts(features, "other") == "ui" && features?.has("repo-foo") == false,
			"publishing should name the packages of nativeFeatures by their registry names");
		var release = Paths.join([root, "release-registry"]),
			directories = Needed.present(RegistryIndex.load(registry), "RegistryIndex.load").liveDirectories();
		RegistryPublisher.publish(Paths.join([bar, "haxeon.toml"]), release, "bar", "0.3.0", directories);
		RegistryPublisher.publish(Paths.join([foo, "haxeon.toml"]), release, "foo", "0.3.0", directories);
		expect(HostFiles.exists(Paths.join([release, "foo", "0.3.0", "src", "Foo.hx"]))
			&& !HostFiles.exists(Paths.join([release, "foo", "0.3.0", "tests"]))
			&& HostFiles.exists(Paths.join([release, "foo", "0.3.0", "vendor", "lib", "src", "Lib.hx"]))
			&& !HostFiles.exists(Paths.join([release, "foo", "0.3.0", "vendor", "lib", "tests"])),
			"publishing should copy the package less its publish.exclude, a * segment matching any one");
		var fromRelease = new PackageResolver(new RegistrySourceAcquirer(Paths.join([root, "cache"]),
			release)).resolve(manifest);
		expect(Needed.present(fromRelease.lockfile.get("foo"), "fromRelease.lockfile.get(\"foo\")").checksum != null
			&& Needed.present(fromRelease.lockfile.get("bar"), "fromRelease.lockfile.get(\"bar\")").resolvedRevision
			== "0.3.0",
			"the published packages should resolve from the release's registry, with checksums");
		FileTree.removeAll(root).unwrap();
	}

	/**
	 * The checkout's haxeon registry, which `haxeon dev package` publishes into a release: it lists each package in packages/
	 * but those whose manifest says `publish = false`, and every listed package's path dependencies are listed too.
	 */
	static function testCheckoutRegistry():Void {
		var home = Files.workingDirectory().toString(),
			index = Needed.present(RegistryIndex.load(Needed.present(Sdk.registryRoot(sdk()), "Sdk.registryRoot")),
				"RegistryIndex.load"),
			directories = index.liveDirectories(),
			unpublished = 0;
		for (folder in HostFiles.readDirectory(Paths.join([home, "packages"]))) {
			var manifest = Paths.join([home, "packages", folder, "haxeon.toml"]);
			if (!HostFiles.exists(manifest))
				continue;
			var enabled = PackageManifest.parse(manifest, HostFiles.readText(manifest)).publish.enabled,
				live = index.live(folder);
			expect((live != null) == enabled,
				'the checkout\'s haxeon registry should ${enabled ? "list" : "leave out"} packages/$folder');
			if (live == null)
				unpublished++;
			else
				RegistryPublisher.publishedManifest(manifest, folder, live.version, directories);
		}
		expect(unpublished > 0, "packages/ should hold a publish = false package for this test to cover");
	}

	/** A locked registry version an upgrade removed is picked again within the range, unless the resolution is strict. */
	static function testRegistryRepick():Void {
		var root = temporaryDirectory("registry-repick"),
			registry = Paths.join([root, "registry"]),
			app = Paths.join([root, "app"]),
			foo = Paths.join([registry, "foo", "1.1.0"]);
		writePackage(foo, '{"package":{"name":"foo"}}', []);
		HostFiles.writeText(Paths.join([foo, ".haxeon-checksum"]), "new\n");
		HostFiles.writeText(Paths.join([registry, "index.json"]),
			'{"version":1,"packages":{"foo":{"versions":[{"version":"1.1.0","checksum":"new"}]}}}\n');
		writePackage(app, '{"package":{"name":"app"},"dependencies":{"foo":"^1.0"}}', []);
		var manifest = Paths.join([app, "haxeon.toml"]),
			resolver = new PackageResolver(new RegistrySourceAcquirer(Paths.join([root, "cache"]), registry)),
			current = resolver.resolve(manifest).lockfile,
			old = new PackageLockfile([
				for (entry in current.entries)
					entry.id.name == "foo" ? new PackageLockEntry(entry.id, entry.source, "1.0.0", "old",
					entry.dependencies) : entry
			]);
		expect(Needed.present(resolver.resolve(manifest, old, true).lockfile.get("foo"),
			"resolver.resolve(manifest, old, true).lockfile.get(\"foo\")").resolvedRevision == "1.1.0",
			"a locked registry version that is gone should be picked again within the range");
		expectThrows(() -> resolver.resolve(manifest, old, true, null, null, true),
			"a strict resolution should refuse a locked registry version that is gone");
		FileTree.removeAll(root).unwrap();
	}

	/** `[patch.haxeon]` resolves a registry dependency from a directory, without changing the dependency. */
	static function testRegistryPatch():Void {
		var root = temporaryDirectory("registry-patch"),
			app = Paths.join([root, "app"]),
			local = Paths.join([root, "local-foo"]);
		writePackage(local, '{"package":{"name":"foo"}}', ["src/Foo.hx"]);
		ensureDirectory(Paths.join([app, "src"]));
		HostFiles.writeText(Paths.join([app, "haxeon.toml"]),
			'[package]\nname = "app"\n\n[dependencies]\nfoo = "^1.0"\n\n[patch.haxeon]\nfoo = { path = "../local-foo" }\n');
		var project = new PackageResolver(new ProjectSourceAcquirer(Paths.join([root, "cache"]), null,
			Paths.join([root, "registry"]))).resolve(Paths.join([
				app,
				"haxeon.toml"
			]));
		expect(project.packages.get("foo") != null
			&& Needed.present(project.packages.get("foo"), "project.packages.get(\"foo\")").root
			== Paths.normalize(HostFiles.fullPath(local)),
			"[patch.haxeon] should resolve the package from its directory");
		FileTree.removeAll(root).unwrap();
	}

	static function testResolverDelegatesAcquisition():Void {
		var root = temporaryDirectory("resolver"),
			app = Paths.join([root, "app"]),
			foo = Paths.join([root, "foo"]);
		writePackage(app, '{"package":{"name":"app"},"dependencies":{"foo":{"path":"../foo"}}}', []);
		writePackage(foo, '{"package":{"name":"foo"}}', []);
		var acquirer = new RecordingSourceAcquirer(),
			project = new PackageResolver(acquirer).resolve(Paths.join([app, "haxeon.toml"]));
		expect(acquirer.calls == 1
			&& Needed.present(project.packages.get("foo"), "project.packages.get(\"foo\")").source != null,
			"package resolution should delegate source acquisition and retain the source identity");
		FileTree.removeAll(root).unwrap();
	}

	static function testAlternateRootManifest():Void {
		var root = temporaryDirectory("alternate-root-manifest"),
			app = Paths.join([root, "app"]),
			alternate = Paths.join([app, "test.haxeon.toml"]);
		writePackage(app, '{"package":{"name":"app"},"entry":"app.Main"}', ["src/Main.hx"]);
		HostFiles.writeText(alternate, 'entry = "app.TestMain"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n');
		var project = new PackageResolver(new PathSourceAcquirer()).resolve(alternate);
		expect(project.manifestPath == HostFiles.fullPath(alternate)
			&& project.manifest.entry == "app.TestMain"
			&& project.rootPackage.manifest.entry == "app.TestMain",
			"the requested root manifest must define the root package and build entry");
		FileTree.removeAll(root).unwrap();
	}

	static function testLockfileRoundTrip():Void {
		var lock = new PackageLockfile([
			new PackageLockEntry(new project.PackageId("app"), project.sources.PackageSource.Path("."), null, null,
				[new project.PackageId("foo")]),
			new PackageLockEntry(new project.PackageId("foo"),
				project.sources.PackageSource.Git("https://example.invalid/foo.git", "main"),
				"0123456789012345678901234567890123456789")
		]),
			parsed = PackageLockfile.parse("haxeon.lock", lock.toJson());
		lock.validateGraph(parsed);
		var fooEntry = Needed.present(parsed.get("foo"), "parsed.get(\"foo\")");
		expect(fooEntry.resolvedRevision == "0123456789012345678901234567890123456789"
			&& switch fooEntry.resolvedSource() {
				case project.sources.PackageSource.Git(_, revision): revision == fooEntry.resolvedRevision;
				case _: false;
			}, "lockfiles should round-trip immutable Git revisions and dependency edges");
	}

}
