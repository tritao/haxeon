import build.Artifact;
import build.ArtifactId;
import build.BuildEnvironment;
import build.BuildEnvironment.BuildProfile;
import build.BuildEnvironment.ToolchainInfo;
import build.BuildIntent;
import build.BuildPlan;
import build.BuildPlanner;
import build.BuildSession;
import build.LoweringContext;
import build.NativeArtifactDemand.NativeArtifactDemand;
import build.PlanLowerer;
import build.ProjectBuild;
import build.Target;
import build.TargetLayout;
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
import build.execution.OutputCapture;
import build.execution.ProcessRunner;
import build.native.NativeCMakeProvider;
import build.native.NativeCache;
import build.native.NativeDependencyScanner;
import build.native.NativeToolchain;
import cli.live.LiveHostBuild;
import cli.live.WatchEventLines;
import cli.live.WatchEvents;
import cli.live.WatchRun;
import haxe.Json;
import haxe.crypto.Sha256;
import haxe.io.Path;
import portable.io.FileTree;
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
import sys.FileSystem;
import sys.io.File;
#if (target.threaded && !eval)
import sys.thread.Lock;
import sys.thread.Mutex;
import sys.thread.Thread;
#end

class BuildSystemMain {
	/** The SDK the builds lower against: the test driver's (`HAXEON_SDK`), else the checkout's. */
	static function sdk():String {
		var current = build.Sdk.current();
		return current != null ? current : build.Sdk.ofCheckout(Sys.getCwd());
	}

	static function main():Void {
		// testWatchBuildsSavesMadeDuringABuild launches this program as its watched app.
		var args = Sys.args();
		if (args.length == 2 && args[0] == "--watch-test-app") {
			Sys.sleep(Std.parseFloat(args[1]));
			return;
		}
		testArtifactAndPlanDeterminism();
		testExecutorOrderingAndFailure();
		testExecutorBackendSelection();
		testLaunchEnvironmentCopies();
		testIndependentProcessActionsRunConcurrently();
		#if (target.threaded && !eval)
		testIndependentActionsRunConcurrently();
		testDependentStartsWithoutWaitingForSlowSibling();
		testCompilerConcurrencyLimit();
		testJobServerTokens();
		testExecutorSharesJobServerTokens();
		#end
		testFingerprintsAndSkipping();
		testPersistentDigestCache();
		testDigestStore();
		testSharedDigestsAcrossExecutions();
		testWorkerVersionMemo();
		testIdleWork();
		testWatchChangeClassification();
		testWatchSnapshot();
		testLiveEntryPoints();
		testWatchEventsFile();
		#if (target.threaded && !eval)
		testWatchBuildsSavesMadeDuringABuild();
		#end
		testArtifactCache();
		testDelegatedNativeInvalidation();
		testAlwaysRunFingerprintsWhatItProduced();
		#if (target.threaded && !eval)
		testSharedLockSlots();
		testCompilesStartFirst();
		#end
		testLockedStepsCoalesce();
		testToolchainProbeRetries();
		testSeededTreeSkipsDetection();
		testNativePackagePrune();
		testNativeConfigureOrderingAndDedupe();
		testCMakeLibraryOutputs();
		testMissingDeclaredOutputs();
		testDirectoryOutputs();
		testTargetsAndToolchains();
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
		testRegistryRepick();
		testRegistryPatch();
		testResolverDelegatesAcquisition();
		testAlternateRootManifest();
		testLockfileRoundTrip();
		testNativeDependencyScanning();
		testZigToolchain();
		testRootPackage();
		testWorkspaceManifestToml();
		testWorkspaceUnitCanonicalOrdering();
		testWorkspaceSharedCMakePrefixPathScope();
		testGenerateManifestValidation();
		testHxdSchemaGeneratorCodegen();
		testGeneratorBuildGraphIncrementalAndWorkspaceMerge();
		Sys.println("PASS: build model, executor, fingerprints, target toolchains, demand-driven native outputs, and package discovery");
	}

	static function testZigToolchain():Void {
		var prev = Sys.getEnv("HAXEON_ZIG_HOME");
		var dir = temporaryDirectory("zig-toolchain");
		Sys.putEnv("HAXEON_ZIG_HOME", dir);
		try {
			expect(!build.native.ZigToolchain.isInstalled(sdk()), "empty HAXEON_ZIG_HOME must not report installed");
			var threw = false;
			try {
				build.native.ZigToolchain.cmakeArguments(sdk());
			} catch (e:compiler.core.UsageError) {
				threw = e.message.indexOf("haxeon setup zig") >= 0;
			}
			expect(threw, "missing Zig toolchain must tell user to run haxeon setup zig");
			var zigExe = build.native.ZigToolchain.executable(sdk());
			File.saveContent(zigExe, "#!/bin/sh\necho 0.14.1\n");
			expect(build.native.ZigToolchain.isInstalled(sdk()), "present zig binary must report installed");
			var wrappers = build.native.ZigToolchain.ensureWrappers(sdk());
			expect(wrappers != null, "ensureWrappers must return wrappers when zig exists");
			if (wrappers != null) {
				expect(FileSystem.exists(wrappers.cc), "zig-cc wrapper must exist");
				expect(FileSystem.exists(wrappers.cxx), "zig-cxx wrapper must exist");
				expect(FileSystem.exists(wrappers.ar), "zig-ar wrapper must exist");
				expect(FileSystem.exists(wrappers.ranlib), "zig-ranlib wrapper must exist");
			}
			var args = build.native.ZigToolchain.cmakeArguments(sdk(), true);
			expect(args.length == 4, "cmakeArguments(true) must emit C, CXX, AR, and RANLIB");
			var cOnly = build.native.ZigToolchain.cmakeArguments(sdk(), false);
			expect(cOnly.length == 3, "cmakeArguments(false) must emit C, AR, and RANLIB");
		} catch (e:Dynamic) {
			Sys.putEnv("HAXEON_ZIG_HOME", prev == null ? "" : prev);
			throw e;
		}
		Sys.putEnv("HAXEON_ZIG_HOME", prev == null ? "" : prev);
	}

	static function testRootPackage():Void {
		// 1. Manifest parsing, validation, and preservation across helpers.
		var parsed = PackageManifest.parse("haxeon.toml",
			'version = 1\nrootPackage = "haxeon.ui"\n\n[package]\nname = "haxeon-ui"\n');
		expect(parsed.rootPackage == "haxeon.ui", "rootPackage must parse dotted package names");
		expect(parsed.withInlining(false).rootPackage == "haxeon.ui",
			"withInlining must preserve rootPackage");
		expect(parsed.withCompatHaxe(true).rootPackage == "haxeon.ui",
			"withCompatHaxe must preserve rootPackage");
		expect(parsed.withGeneratedEntry("Tests", ".generated").rootPackage == "haxeon.ui",
			"withGeneratedEntry must preserve rootPackage");
		var single = PackageManifest.parse("acme/haxeon.toml", 'version = 1\nrootPackage = "acme"\n');
		expect(single.rootPackage == "acme", "rootPackage must accept single-segment package names");
		var absent = PackageManifest.parse("acme/haxeon.toml", 'version = 1\n');
		expect(absent.rootPackage == null, "omitted rootPackage must be null");
		for (invalid in [
			"",
			"haxeon-ui",
			"haxeon..ui",
			"Haxeon.ui",
			"haxeon.Ui",
			".haxeon",
			"haxeon.",
			"haxeon/ui",
			"1haxeon"
		])
			expectThrows(() -> PackageManifest.parse("acme/haxeon.toml", 'version = 1\nrootPackage = "$invalid"\n'),
				'invalid rootPackage "$invalid" must be rejected');

		// 2. CompilerInputs.of & CompilerProvider.unitAction mapping with rootPackage and unscopedSourceRoots.
		var root = temporaryDirectory("root-package"),
			lib = Path.join([root, "acme-ui"]),
			app = Path.join([root, "app"]);
		writePackage(lib,
			'{"version":1,"package":{"name":"acme-ui"},"sourceRoots":["src","extras"],"unscopedSourceRoots":["extras"],"scopeSourceRoots":false,"rootPackage":"acme.ui"}',
			["src/Widget.hx", "src/layout/Box.hx", "src/acme/ui/Legacy.hx", "extras/Helper.hx"]);
		File.saveContent(Path.join([lib, "src/Widget.hx"]),
			"package acme.ui;\n\nimport acme.ui.layout.Box;\n\nclass Widget {\n\tpublic static function label():String {\n\t\treturn \"widget:\" + Box.size();\n\t}\n}\n");
		File.saveContent(Path.join([lib, "src/layout/Box.hx"]),
			"package acme.ui.layout;\n\nclass Box {\n\tpublic static function size():Int {\n\t\treturn 42;\n\t}\n}\n");
		File.saveContent(Path.join([lib, "src/acme/ui/Legacy.hx"]),
			"package acme.ui;\n\nclass Legacy {\n\tpublic static final tag = \"legacy\";\n}\n");
		File.saveContent(Path.join([lib, "extras/Helper.hx"]),
			"class Helper {\n\tpublic static final ok = true;\n}\n");

		writePackage(app,
			'{"version":1,"package":{"name":"demo-app"},"entry":"Main","sourceRoots":["src"],"scopeSourceRoots":false,"rootPackage":"demo.app","dependencies":{"acme-ui":{"path":"../acme-ui"}}}',
			["src/Main.hx"]);
		File.saveContent(Path.join([app, "src/Main.hx"]),
			"package demo.app;\n\nimport acme.ui.Widget;\n\nclass Main {\n\tpublic static function main():Void {\n\t\tSys.println(Widget.label());\n\t}\n}\n");

		var project = ProjectDiscovery.discover(Path.join([app, "haxeon.toml"])),
			layout = new TargetLayout(new BuildEnvironment(project.root, Path.join([project.root, "build"]))),
			inputs = CompilerInputs.of(project, layout),
			libPkg = Needed.present(project.packages.get("acme-ui"), "acme-ui"),
			appPkg = Needed.present(project.packages.get("demo-app"), "demo-app");
		expect(inputs.packageRoots.length == 2,
			"both root package and dependency with rootPackage must map their scoped source roots");
		expect(inputs.packageRoots[0].packageName == "acme.ui" && inputs.packageRoots[0].path == libPkg.sourceRoots[0],
			"dependency rootPackage must map src to acme.ui and exclude unscopedSourceRoots");
		expect(inputs.packageRoots[1].packageName == "demo.app" && inputs.packageRoots[1].path == appPkg.sourceRoots[0],
			"root package rootPackage must map src to demo.app regardless of scopeSourceRoots or entry");

		// 3. CompilationUnitBuilder.scanPackageUnit handles dotted packagePrefix without double-prefixing.
		var scan = compiler.modules.CompilationUnitBuilder.scanPackageUnit([libPkg.sourceRoots[0]], "acme.ui", null);
		expect(scan.moduleNames.join(",") == "acme.ui.Legacy,acme.ui.Widget,acme.ui.layout.Box",
			'scanPackageUnit must map rootPackage files without double-prefixing (got ${scan.moduleNames.join(",")})');

		// 4. CompilerProvider.unitAction emits --package-root=acme.ui=<src> for dependency units.
		var env = new BuildEnvironment(project.root, Path.join([project.root, "build"])),
			unitAct = build.provider.CompilerProvider.unitAction(libPkg, project,
				new LoweringContext(env, {project: project, compilerHome: sdk()}),
				new ActionId("compile-unit:acme-ui"), []),
			unitArgs = switch unitAct.action {
				case Compiler(_, args, _, _, _): args;
				case _: [];
			};
		expect(unitArgs.indexOf('--package-root=acme.ui=${libPkg.sourceRoots[0]}') >= 0,
			"unitAction must emit --package-root with rootPackage");
		expect(unitArgs.indexOf('--package-root=acme.ui=${libPkg.sourceRoots[1]}') < 0,
			"unitAction must not emit --package-root for unscopedSourceRoots");

		// 5. LintCommand resolves imports across rootPackage (both own and path dependency).
		var widgetPath = Path.join([lib, "src/Widget.hx"]),
			appMainPath = Path.join([app, "src/Main.hx"]),
			unusedPath = Path.join([app, "src/UnusedCheck.hx"]);
		expect(cli.lint.LintCommand.run([widgetPath]) == 0,
			"lint must accept used rootPackage import acme.ui.layout.Box");
		expect(cli.lint.LintCommand.run([appMainPath]) == 0,
			"lint must accept used dependency rootPackage import acme.ui.Widget");
		File.saveContent(unusedPath,
			"package demo.app;\n\nimport acme.ui.layout.Box;\n\nclass UnusedCheck {\n\tpublic static final x = 1;\n}\n");
		expect(cli.lint.LintCommand.run([unusedPath]) == 1,
			"lint must detect unused import resolved through rootPackage");

		FileTree.remove(root);
	}

	static function testCMakeLibraryOutputs():Void {
		var root = temporaryDirectory("cmake-libraries");
		var manifest = '{"version":1,"package":{"name":"aggregate"},"entry":"Main","sourceRoots":["src"],'
			+ '"native":{"cmake":{"source":"native","target":"aggregate_native","libraries":["alpha","beta"]}}}';
		writePackage(root, manifest, ["src/Main.hx", "native/CMakeLists.txt"]);
		var project = ProjectDiscovery.discover(Path.join([root, "haxeon.toml"]));
		for (triple in ["linux-x86_64-gnu", "macos-arm64", "windows-x86_64-msvc"])
			for (shared in [false, true]) {
				var target = Target.parse(triple),
					environment = new BuildEnvironment(root, root + "/build", BuildProfile.Debug, target),
					context = new LoweringContext(environment, {
						project: project,
						compilerHome: sdk(),
						sharedNative: shared
					}),
					artifact = new Artifact(new ArtifactId("aggregate", ArtifactKind.NativeSharedLibrary, target)),
					lowered = build.native.NativeCMakeProvider.lowerPackage(project.rootPackage, [artifact], context),
					action = lowered.actions[1],
					prefix = target.os == build.Target.TargetOs.Windows ? "" : "lib";
				expect(action.outputs.length == 2, "aggregate must declare both library outputs");
				for (name in ["alpha", "beta"])
					expect([
						for (output in action.outputs)
							if (Path.withoutDirectory(output)
							== prefix + name + environment.toolchain.sharedLibrarySuffix) output
					].length == 1, "aggregate outputs must use the target's real library filenames");
				expect(action.outputs.join("\n").indexOf(".hdll") < 0,
					"aggregate outputs must not include a synthetic HDLL");
				for (output in action.outputs) {
					ensureDirectory(Path.directory(output));
					File.saveContent(output, "library");
				}
				expect(ActionFingerprint.outputsExist(action), "all declared outputs complete the action");
				FileSystem.deleteFile(action.outputs[1]);
				expect(!ActionFingerprint.outputsExist(action), "a missing secondary library invalidates the action");
			}
		for (declaration in [
			'"libraries":[]',
			'"libraries":["alpha","alpha"]',
			'"libraries":["../alpha"]',
			'"library":"alpha","libraries":["beta"]'
		])
			expectThrows(() -> PackageManifest.parse(root + "/invalid.json",
				'{"version":1,"native":{"cmake":{"source":"native","target":"aggregate",' + declaration + '}}}'),
				"invalid CMake library declarations must be rejected");
		FileTree.remove(root);
	}

	static function testMissingDeclaredOutputs():Void {
		var root = temporaryDirectory("missing-output"),
			environment = new BuildEnvironment(root, root + "/build"),
			output = root + "/absent.so",
			action = new ExecutionAction(new ActionId("native-cmake-build:missing"), [], [], [output], "missing output",
				Compiler("fixture", [], root, new Map(), () -> 0), true, true),
			result = new Executor(environment, 1, _ -> {}).execute(new ExecutionPlan([action]));
		var message = result.actions[0].message;
		expect(result.exitCode != 0 && message != null && message.indexOf(output) >= 0,
			"a successful command missing a declared output must fail with its path");
		if (Sys.systemName() != "Windows") {
			var ran = false,
				process = new ExecutionAction(new ActionId("missing-process-output"), [], [], [output],
					"missing process output",
					Process("sh", [
						"-c",
						"exit 0"
					], root, new Map())),
				dependent = new ExecutionAction(new ActionId("dependent"), [process.id], [], [], "dependent",
					Compiler("fixture", [], root, new Map(),
					() -> {
						ran = true;
						return 0;
					})), failure = new Executor(environment, 2,
						_ -> {}).execute(new ExecutionPlan([process, dependent]));
			expect(failure.exitCode != 0 && !ran,
				"a missing process output must block dependents in either executor backend");
		}
		FileTree.remove(root);
	}

	static function testDirectoryOutputs():Void {
		var root = temporaryDirectory("directory-output"),
			directory = root + "/projection",
			environment = new BuildEnvironment(root, root + "/build"),
			invocations = 0,
			action = new ExecutionAction(new ActionId("projection-fixture"), [], [], [directory], "directory output",
				Compiler("fixture", [], root, new Map(), () -> {
					invocations++;
					ensureDirectory(directory);
					return 0;
				}), true, false, false, [directory]),
					plan = new ExecutionPlan([action]);
		expect(!ActionFingerprint.outputsExist(action), "a missing directory output invalidates the action");
		expect(new Executor(environment, 1, _ -> {}).execute(plan).exitCode == 0,
			"declared directory outputs must pass execution validation");
		expect(ActionFingerprint.outputsExist(action), "an existing declared directory completes the action");
		expect(new Executor(environment, 1, _ -> {}).execute(plan).exitCode == 0 && invocations == 1,
			"complete directory outputs permit project-local skipping");
		var fileAction = new ExecutionAction(action.id, [], [], [directory], action.description, action.action);
		expect(!ActionFingerprint.outputsExist(fileAction), "a directory cannot satisfy a file output");
		expect(ActionFingerprint.compute(action, environment.buildRoot, environment.target.toString(),
			[]) != ActionFingerprint.compute(fileAction, environment.buildRoot, environment.target.toString(), []),
			"output kinds participate in the fingerprint");
		var processAction = new ExecutionAction(new ActionId("projection-process"), [], [], [directory],
			"directory output",
			Process("fixture", [], root, new Map()), true, false, false, [directory]);
		expect(!ArtifactCache.isShareable(processAction),
			"directory outputs are excluded from the portable file artifact cache");
		FileTree.remove(directory);
		File.saveContent(directory, "wrong kind");
		expect(!ActionFingerprint.outputsExist(action), "a file cannot satisfy a directory output");
		var wrongKind = new ExecutionAction(new ActionId("wrong-output-kind"), [], [], [directory], "directory output",
			Compiler("fixture", [], root, new Map(), () -> 0), true, true, false, [directory]);
		expect(new Executor(environment, 1, _ -> {}).execute(new ExecutionPlan([wrongKind])).exitCode != 0,
			"a successful process with the wrong output kind fails validation");
		expectThrows(() -> new ExecutionAction(action.id, [], [], [], "invalid", action.action, true, false, false,
			[directory]),
			"directory outputs must also appear in declared outputs");
		FileTree.remove(root);
	}

	static function testTargetsAndToolchains():Void {
		var windows = Target.parse("windows-x86_64-msvc"),
			linux = Target.parse("linux-x86_64-gnu"),
			mac = Target.parse("macos-aarch64"),
			android = Target.parse("android-aarch64"),
			wasm = Target.parse("wasm32");
		expect(windows.toString() == "windows-x86_64-msvc", "Windows target triples should be canonical");
		expect(linux.toString() == "linux-x86_64-gnu", "Linux target triples should be canonical");
		expect(mac.toString() == "macos-arm64"
			&& mac.equals(Target.parse("macos-arm64-darwin")), "Apple targets should accept architecture aliases");
		expect(android.isAndroid() && android.toString() == "android-arm64",
			"Android targets should have a stable short identity");
		expect(wasm.isWasm() && wasm.toString() == "wasm32", "Wasm should be a first-class target");
		var wasm64Error:Null<String> = null;
		try {
			Target.parse("wasm64");
		} catch (error:Dynamic) {
			wasm64Error = Std.string(error);
		}
		expect(wasm64Error != null && wasm64Error.indexOf("not implemented") >= 0,
			"wasm64 should be rejected as not implemented");
		var androidToolchain = ToolchainInfo.detect(android),
			wasmToolchain = ToolchainInfo.detect(wasm);
		expect(androidToolchain.targetTriple == "aarch64-linux-android21"
			&& androidToolchain.compileFlags[0] == "--target=aarch64-linux-android21",
			"Android toolchains should centralize their ABI and compiler flags");
		expect(wasmToolchain.targetTriple == "wasm32-wasi" && wasmToolchain.compileFlags[0] == "--target=wasm32-wasi",
			"Wasm toolchains should centralize their target flags");
		var root = temporaryDirectory("target-layout"),
			environment = new BuildEnvironment(root, Path.join([root, "build"]), BuildProfile.Debug, android),
			layout = new TargetLayout(environment);
		expect(layout.targetDirectory() == "android-arm64" && layout.packageRoot("foo").indexOf("android-arm64") >= 0,
			"non-host artifacts should be isolated by target");
		var msvcToolchain = new NativeToolchain(new BuildEnvironment(root, Path.join([root, "build-msvc"]),
			BuildProfile.Debug, windows)),
			gnuWindows = Target.parse("windows-x86_64-gnu"),
			gnuToolchain = new NativeToolchain(new BuildEnvironment(root, Path.join([root, "build-gnu"]),
				BuildProfile.Debug, gnuWindows)),
			msvcCompile = msvcToolchain.compileArguments("fixture.cpp", "fixture.obj", [], "c++20"),
			gnuCompile = gnuToolchain.compileArguments("fixture.cpp", "fixture.o", [], "c++20"),
			msvcLink = msvcToolchain.sharedArguments("fixture.dll", ["fixture.obj"], ["foo.lib"]),
			gnuLink = gnuToolchain.sharedArguments("fixture.dll", ["fixture.o"], ["libfoo.dll.a"]);
		expect(msvcCompile.indexOf("/std:c++20") >= 0 && msvcLink.indexOf("/LD") >= 0
			&& msvcLink.indexOf("foo.lib") >= 0,
			"MSVC C++ toolchains should use cl standard, DLL, and import-library arguments");
		expect(gnuCompile.indexOf("-std=c++20") >= 0 && gnuLink.indexOf("-shared") >= 0
			&& gnuLink.indexOf("libfoo.dll.a") >= 0,
			"MinGW C++ toolchains should use GNU standard, DLL, and import-library arguments");
		testLinuxNativeInstrumentation(root);
		FileTree.remove(root);
	}

	/** Linux instruments the sources in the native scope with the compiler's flags and links the hooks into each module. */
	static function testLinuxNativeInstrumentation(root:String):Void {
		var linux = Target.parse("linux-x86_64-gnu"),
			scope = new InstrumentManifest(null, null, ["native/**"], ["native/vendor/skipped.c"]);
		function toolchain(clang:Bool, ?instrument:InstrumentManifest, ?home:String):NativeToolchain {
			var info = new ToolchainInfo("cc", "c++", "ar", ".o", ".a", ".so", null, null, null, null, null, clang);
			return new NativeToolchain(new BuildEnvironment(root, Path.join([root, "build-linux"]), BuildProfile.Debug,
				linux, info, instrument), home);
		}
		var home = sdk(),
			clang = toolchain(true, scope, home),
			gcc = toolchain(false, scope, home),
			plain = toolchain(true, null, home),
			noHome = toolchain(true, scope),
			clangCompile = clang.compileArguments("native/a.c", "a.o", [], null, root),
			gccCompile = gcc.compileArguments("native/a.c", "a.o", [], null, root);
		expect(clang.instrumenting() && !plain.instrumenting() && !noHome.instrumenting(),
			"Linux instruments only the instrumented flavor, and only when the hooks can be found");
		expect(clangCompile.indexOf("-finstrument-functions-after-inlining") >= 0
			&& clangCompile.indexOf("-finstrument-functions") < 0,
			"Clang should leave out functions it inlines");
		expect(gccCompile.indexOf("-finstrument-functions") >= 0
			&& gccCompile.indexOf("-finstrument-functions-exclude-file-list=/usr/include,/c++/") >= 0
			&& gccCompile.indexOf("-finstrument-functions-after-inlining") < 0,
			"GCC should skip functions defined in system headers");
		expect(clang.compileArguments("native/vendor/skipped.c", "s.o", [], null,
			root).indexOf("-finstrument-functions-after-inlining") < 0
			&& clang.compileArguments("other/b.c", "b.o", [], null,
			root).indexOf("-finstrument-functions-after-inlining") < 0,
			"sources outside the native scope, or excluded from it, are left alone");
		expect(clang.compileArguments("native/a.c", "a.o", []).indexOf("-finstrument-functions-after-inlining") < 0,
			"a source without an instrument root is left alone");
		var hooks = Path.join([build.HashLinkPath.libraryDirectory(home), "libhlprof_hooks.a"]),
			link = clang.sharedArguments("a.so", ["a.o"], ["-lm"]);
		expect(clang.instrumentHooks() == hooks && link.indexOf(hooks) > link.indexOf("a.o")
			&& link.indexOf(hooks) > link.indexOf("-lm"),
			"an instrumented module links the hooks after its objects and libraries");
		expect(!clang.writesDebugDatabase() && plain.sharedArguments("a.so", ["a.o"], ["-lm"]).indexOf(hooks) < 0,
			"a module is linked without a PDB, and without the hooks outside the instrumented flavor");
	}

	static function testArtifactAndPlanDeterminism():Void {
		var target = Target.detectHost(),
			library = new ArtifactId("foo", ArtifactKind.NativeStaticLibrary, target),
			module = new ArtifactId("app", ArtifactKind.HashLinkModule, target),
			first = new BuildPlan([module], [new Artifact(module, [library]), new Artifact(library)]),
			second = new BuildPlan([new ArtifactId("app", ArtifactKind.HashLinkModule, target)], [
				new Artifact(new ArtifactId("app", ArtifactKind.HashLinkModule, target),
					[new ArtifactId("foo", ArtifactKind.NativeStaticLibrary, target)]),
				new Artifact(new ArtifactId("foo", ArtifactKind.NativeStaticLibrary, target))
			]);
		expect(module.equals(new ArtifactId("app", ArtifactKind.HashLinkModule, target)),
			"artifact identity should be deterministic");
		expect(!module.equals(new ArtifactId("app", ArtifactKind.HashLinkModule, target, "debug")),
			"artifact variants should distinguish identity");
		expect(module.toString().indexOf(target.toString()) >= 0, "artifact display should expose its target");
		expect(first.toDebugString() == second.toDebugString(), "plan output should not depend on insertion order");
		var cycleDetected = false;
		try {
			var left = new ArtifactId("left", ArtifactKind.Executable, target),
				right = new ArtifactId("right", ArtifactKind.Executable, target);
			new BuildPlan([left], [new Artifact(left, [right]), new Artifact(right, [left])]);
		} catch (_:Dynamic) {
			cycleDetected = true;
		}
		expect(cycleDetected, "artifact dependency cycles should be rejected");
	}

	static function testExecutorOrderingAndFailure():Void {
		var root = temporaryDirectory("executor"),
			environment = new BuildEnvironment(root, Path.join([root, "build"])),
			order:Array<String> = [];
		#if (target.threaded && !eval)
		var orderMutex = new Mutex();
		#end
		var record = function(value:String):Void {
			#if (target.threaded && !eval)
			orderMutex.acquire();
			#end
			order.push(value);
			#if (target.threaded && !eval)
			orderMutex.release();
			#end
		}, first = action("first", [], "first", () -> {
			record("first");
			0;
		}), second = action("second", [], "second", () -> {
			record("second");
			0;
		}), last = action("last", [first.id, second.id], "last", () -> {
			record("last");
			0;
		});
		var result = new Executor(environment, 4, _ -> {}).execute(new ExecutionPlan([last, second, first]));
		expect(result.exitCode == 0 && result.actions.length == 3,
			"independent actions should succeed before their dependent");
		expect(order.indexOf("last") > order.indexOf("first")
			&& order.indexOf("last") > order.indexOf("second"), "dependencies must complete first");

		var dependentRan = false,
			deepDependentRan = false,
			independentRan = false,
			failure = action("failure", [], "failure", () -> 37),
			independent = action("independent", [], "independent", () -> {
				independentRan = true;
				0;
			}),
				dependent = action("dependent", [failure.id], "dependent", () -> {
			dependentRan = true;
			0;
		}),
			deepDependent = action("deep-dependent", [dependent.id], "deep dependent", () -> {
			deepDependentRan = true;
			0;
		});
		var failed = new Executor(environment, 2, _ -> {}).execute(new ExecutionPlan([
			deepDependent,
			dependent,
			failure,
			independent
		]));
		expect(failed.exitCode == 37, "the original action exit status should propagate");
		expect(!dependentRan, "a failed dependency must prevent its consumer from executing");
		expect(!deepDependentRan, "failure should block every level of dependent actions");
		expect(independentRan, "actions unrelated to the failure should still be allowed to complete");
		FileTree.remove(root);
	}

	static function testExecutorBackendSelection():Void {
		var root = temporaryDirectory("executor-backend"),
			environment = new BuildEnvironment(root, Path.join([root, "build"])),
			backend = ExecutionBackendFactory.create(environment, 1, _ -> {});
		expect(backend.name() == "native",
			"the native executor should be selected behind a replaceable backend boundary");
		FileTree.remove(root);
	}

	/**
	 * A launch sets its process's variables in this process and restores the previous values. On HashLink for Windows,
	 * Sys.getEnv returns a String over the C runtime's copy, which Sys.putEnv frees, so a saved value must be a copy.
	 */
	static function testLaunchEnvironmentCopies():Void {
		var name = "HAXEON_TEST_LAUNCH_ENVIRONMENT";
		Sys.putEnv(name, "original value");
		var saved = ProcessRunner.environmentValue(name);
		Sys.putEnv(name, "a replacement long enough to need new storage for the variable");
		expect(saved == "original value",
			'a value read through ProcessRunner should outlive the variable being set again, got "$saved"');
		Sys.putEnv(name, "original value");
		// HashLink itself is a program that is sure to start on Windows, where cmd's quoting rules get in the way.
		var windows = Sys.systemName() == "Windows",
			status = ProcessRunner.run(windows ? Sys.executablePath() : "sh",
				windows ? ["--version"] : ["-c", "exit 0"], null, [name => "launch override"],
				false);
		expect(status == 0, 'the launch should succeed, got $status');
		expect(ProcessRunner.environmentValue(name) == "original value",
			"a launch should restore the variable it overrode");
	}

	static function testIndependentProcessActionsRunConcurrently():Void {
		if (Sys.systemName() != "Linux" && Sys.systemName() != "Mac")
			return;
		var root = temporaryDirectory("parallel-processes"),
			environment = new BuildEnvironment(root, Path.join([root, "build"])),
			leftStarted = Path.join([root, "left.started"]),
			rightStarted = Path.join([root, "right.started"]),
			leftDone = Path.join([root, "left.done"]),
			rightDone = Path.join([root, "right.done"]),
			leftScript =
				'touch "$leftStarted"; for unused in 1 2 3 4 5 6 7 8 9 10; do if [ -f "$rightStarted" ]; then break; fi; sleep 0.05; done; test -f "$rightStarted" || exit 17; touch "$leftDone"',
			rightScript =
				'touch "$rightStarted"; for unused in 1 2 3 4 5 6 7 8 9 10; do if [ -f "$leftStarted" ]; then break; fi; sleep 0.05; done; test -f "$leftStarted" || exit 19; touch "$rightDone"',
			left = new ExecutionAction(new ActionId("process-left"), [], [], [leftDone], "concurrent process left",
				Process("sh", [
					"-c",
					leftScript
				], root, new Map())),
			right = new ExecutionAction(new ActionId("process-right"), [], [], [rightDone], "concurrent process right",
				Process("sh", [
					"-c",
					rightScript
				], root, new Map())),
			result = new Executor(environment, 2, _ -> {}).execute(new ExecutionPlan([left, right]));
		expect(result.exitCode == 0 && FileSystem.exists(leftDone) && FileSystem.exists(rightDone),
			'independent external process actions should overlap on host targets (exit ${result.exitCode}, action statuses ${[for (action in result.actions) action.exitCode].join(",")}, '
			+ 'markers: left=${FileSystem.exists(leftDone)}, right=${FileSystem.exists(rightDone)})');
		FileTree.remove(root);
	}

	#if (target.threaded && !eval)
	static function testIndependentActionsRunConcurrently():Void {
		var root = temporaryDirectory("parallel"),
			environment = new BuildEnvironment(root, Path.join([root, "build"])),
			mutex = new Mutex(),
			active = 0,
			peakActive = 0;
		var invoke = function():Int {
			mutex.acquire();
			active++;
			if (active > peakActive)
				peakActive = active;
			mutex.release();
			Sys.sleep(0.15);
			mutex.acquire();
			active--;
			mutex.release();
			return 0;
		};
		var result = new Executor(environment, 2, _ -> {}).execute(new ExecutionPlan([
			action("parallel-a", [], "parallel A", invoke),
			action("parallel-b", [], "parallel B", invoke)
		]));
		expect(result.exitCode == 0 && peakActive == 2, "independent ready actions should overlap on threaded targets");
		FileTree.remove(root);
	}

	static function testDependentStartsWithoutWaitingForSlowSibling():Void {
		var root = temporaryDirectory("work-queue"),
			environment = new BuildEnvironment(root, Path.join([root, "build"])),
			slowFinished = false,
			slowFinishedWhenDependentStarted = true,
			slow = action("slow", [], "slow", () -> {
				Sys.sleep(0.4);
				slowFinished = true;
				0;
			}),
				quick = action("quick", [], "quick", () -> {
			Sys.sleep(0.02);
			0;
		}),
			dependent = action("dependent", [quick.id], "dependent", () -> {
			slowFinishedWhenDependentStarted = slowFinished;
			0;
		}),
			result = new Executor(environment, 2, _ -> {}).execute(new ExecutionPlan([slow, quick, dependent]));
		expect(result.exitCode == 0 && result.actions.length == 3, "the work queue should finish every action");
		expect(!slowFinishedWhenDependentStarted,
			"a ready dependent should start while a slow sibling still runs, not wait for a wave to end");
		FileTree.remove(root);
	}

	static function testJobServerTokens():Void {
		if (Sys.systemName() == "Windows")
			return;
		var root = temporaryDirectory("jobserver"),
			server = Needed.present(JobServer.start(root, 2), "a job server on a host with FIFOs");
		expect(server.makeFlags.indexOf("--jobserver-auth=fifo:" + server.path) >= 0,
			"clients find the pool through MAKEFLAGS");
		expect(server.acquire() && server.acquire(), "a pool of two tokens hands out two tokens");
		var third = false, finished = new Lock();
		Thread.create(function() {
			third = server.acquire();
			finished.release();
		});
		expect(!finished.wait(0.4), "a third acquire must block while both tokens are held");
		server.release();
		expect(finished.wait(5) && third, "releasing a token should wake the blocked acquire");
		server.release();
		server.release();
		expect(server.acquire() && server.acquire(), "returned tokens are usable again");
		var waiting = new Lock();
		Thread.create(function() {
			server.acquire();
			waiting.release();
		});
		expect(!waiting.wait(0.2), "an acquire with every token held must block");
		if (server != null)
			server.stop();
		expect(waiting.wait(5), "stopping the server should let a blocked acquire leave");
		expect(!server.acquire(), "a stopped server hands out no tokens");
		server.release();
		expect(!FileSystem.exists(Needed.present(server, "server").path), "stopping the server removes its FIFO");
		FileTree.remove(root);
	}

	static function testExecutorSharesJobServerTokens():Void {
		if (Sys.systemName() == "Windows")
			return;
		var root = temporaryDirectory("jobserver-executor"),
			environment = new BuildEnvironment(root, Path.join([
				root,
				"build"
			])),
			server = JobServer.start(root, 2),
			mutex = new Mutex(),
			active = 0,
			peakActive = 0,
			invoke = function():Int {
				mutex.acquire();
				active++;
				if (active > peakActive)
					peakActive = active;
				mutex.release();
				Sys.sleep(0.1);
				mutex.acquire();
				active--;
				mutex.release();
				return 0;
			}, executor = new Executor(environment, 4, _ -> {});
		executor.jobServer = server;
		var result = executor.execute(new ExecutionPlan([
			action("token-a", [], "token A", invoke),
			action("token-b", [], "token B", invoke),
			action("token-c", [], "token C", invoke),
			action("token-d", [], "token D", invoke)
		]));
		if (server != null)
			server.stop();
		expect(result.exitCode == 0 && result.actions.length == 4, "actions sharing a job server should all complete");
		expect(peakActive == 2, 'two tokens should cap four workers at two running actions, saw $peakActive');
		FileTree.remove(root);
	}

	static function testCompilerConcurrencyLimit():Void {
		var root = temporaryDirectory("compiler-limit"),
			environment = new BuildEnvironment(root, Path.join([
				root,
				"build"
			])),
			mutex = new Mutex(),
			active = 0,
			peakActive = 0,
			invoke = function():Int {
				mutex.acquire();
				active++;
				if (active > peakActive)
					peakActive = active;
				mutex.release();
				Sys.sleep(0.05);
				mutex.acquire();
				active--;
				mutex.release();
				return 0;
			}, executor = new Executor(environment, 3, _ -> {});
		executor.maxConcurrentCompilers = 1;
		var result = executor.execute(new ExecutionPlan([
			action("limit-a", [], "limit A", invoke),
			action("limit-b", [], "limit B", invoke),
			action("limit-c", [], "limit C", invoke)
		]));
		expect(result.exitCode == 0 && result.actions.length == 3, "limited compiler actions should all still run");
		expect(peakActive == 1, "maxConcurrentCompilers should serialize compiler actions even with idle workers");
		FileTree.remove(root);
	}
	#end

	static function testFingerprintsAndSkipping():Void {
		expect(portable.ContentDigest.makeHex(haxe.io.Bytes.ofString(""))
			== "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
			"empty content digest must retain the canonical lowercase SHA-256 identity");
		expect(portable.ContentDigest.makeHex(haxe.io.Bytes.ofString("abc"))
			== "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
			"content digest must preserve the published SHA-256 test vector");
		var root = temporaryDirectory("fingerprints"),
			buildRoot = Path.join([root, "build"]),
			source = Path.join([root, "source.c"]),
			includeDirectory = Path.join([root, "include"]),
			header = Path.join([includeDirectory, "first.h"]),
			output = Path.join([root, "artifact"]);
		FileSystem.createDirectory(includeDirectory);
		File.saveContent(source, "int value(void) { return 42; }\n");
		File.saveContent(header, "#define VALUE 42\n");
		var generatedDirectory = Path.join([includeDirectory, "cmake-build-generated"]),
			toolsDirectory = Path.join([includeDirectory, ".tools"]);
		FileSystem.createDirectory(generatedDirectory);
		FileSystem.createDirectory(toolsDirectory);
		File.saveContent(Path.join([generatedDirectory, "generated.o"]), "first generated output\n");
		File.saveContent(Path.join([toolsDirectory, "tool.bin"]), "first installed tool\n");
		File.saveContent(output, "artifact\n");
		var digests = new build.execution.ContentDigestCache();
		expect(digests.file(source) == Sha256.make(File.getBytes(source)).toHex(),
			"memoized digests preserve SHA-256 identity");
		File.saveContent(source, "int value(void) { return 420; }\n");
		expect(digests.file(source) == Sha256.make(File.getBytes(source)).toHex(),
			"a changed tool/input must invalidate its memoized digest");

		var environment = new BuildEnvironment(root, buildRoot),
			actionValue = new ExecutionAction(new ActionId("compile-foo"), [], [source, includeDirectory], [output],
				"compile foo.c",
				Process("missing-tool-for-skip-test", [], root, new Map())),
			baseline = ActionFingerprint.compute(actionValue, buildRoot, environment.target.toString(), []);
		ActionFingerprint.save(buildRoot, actionValue, baseline);
		var skipped = new Executor(environment, 1, _ -> {}).execute(new ExecutionPlan([actionValue]));
		expect(skipped.exitCode == 0 && skipped.actions[0].skipped,
			"unchanged action with existing outputs should be skipped");

		var changedArguments = new ExecutionAction(new ActionId("compile-foo"), [], [source, includeDirectory],
			[output], "compile foo.c",
			Process("missing-tool-for-skip-test", ["-O2"], root, new Map()));
		expect(ActionFingerprint.compute(changedArguments, buildRoot, environment.target.toString(), []) != baseline,
			"changed arguments should invalidate the action");
		expect(ActionFingerprint.compute(actionValue, buildRoot, environment.target.toString(), ["dependency-a"])
			!= baseline,
			"changed dependencies should invalidate the action");
		File.saveContent(Path.join([generatedDirectory, "generated.o"]), "changed generated output\n");
		File.saveContent(Path.join([toolsDirectory, "tool.bin"]), "changed installed tool\n");
		expect(ActionFingerprint.compute(actionValue, buildRoot, environment.target.toString(), []) == baseline,
			"generated build and tool directories should not invalidate source inputs");
		var renamedHeader = Path.join([includeDirectory, "renamed.h"]);
		FileSystem.rename(header, renamedHeader);
		expect(ActionFingerprint.compute(actionValue, buildRoot, environment.target.toString(), []) != baseline,
			"renamed headers should invalidate a directory input");
		File.saveContent(source, "int value(void) { return 43; }\n");
		expect(ActionFingerprint.compute(actionValue, buildRoot, environment.target.toString(), []) != baseline,
			"changed source contents should invalidate the action");

		var compilerOutput = Path.join([root, "compiled.hl"]),
			compilerInvocations = 0,
			compilerAction = new ExecutionAction(new ActionId("compile-haxe"), [], [source], [compilerOutput],
				"compile Haxe",
				Compiler("haxeon-compiler", [
					"--target=hl",
					"--entry=Main"
				], root, new Map(), () -> {
					compilerInvocations++;
					File.saveContent(compilerOutput, "compiled\n");
					return 0;
				}));
		var firstCompile = new Executor(environment, 1, _ -> {}).execute(new ExecutionPlan([compilerAction])),
			secondCompile = new Executor(environment, 1, _ -> {}).execute(new ExecutionPlan([compilerAction]));
		expect(firstCompile.exitCode == 0 && !firstCompile.actions[0].skipped && secondCompile.exitCode == 0
			&& secondCompile.actions[0].skipped
			&& compilerInvocations == 1,
			"unchanged compiler actions with existing outputs should be skipped");
		var discovered = Path.join([root, "Discovered.hx"]), report = compilerOutput + ".inputs.json";
		File.saveContent(discovered, "first");
		var reportedAction = new ExecutionAction(new ActionId("compile-discovered"), [], [source], [
			compilerOutput,
			report
		], "compile discovered Haxe",
			Compiler("haxeon-compiler", ["--inputs-output=" + report], root, new Map(), () -> {
				compilerInvocations++;
				File.saveContent(compilerOutput, File.getContent(discovered));
				File.saveContent(report, haxe.Json.stringify([
					["Discovered", discovered, portable.ContentDigest.makeHex(File.getBytes(discovered))],
					["Generated", "ffi/Generated.hx", "generated digest"]
				]));
				return 0;
			}));
		function executeReported() return new Executor(environment, 1,
			_ -> {}).execute(new ExecutionPlan([reportedAction]));
		expect(executeReported().exitCode == 0 && executeReported().actions[0].skipped,
			"discovered dependencies are cached after the first compile");
		File.saveContent(discovered, "second");
		expect(!executeReported().actions[0].skipped && File.getContent(compilerOutput) == "second",
			"editing an unlisted loaded module rebuilds the binary");
		expect(executeReported().actions[0].skipped, "rebuilt discovered inputs become clean");
		var compiledFingerprint = ActionFingerprint.compute(reportedAction, buildRoot, environment.target.toString(),
			[], null, true);
		File.saveContent(discovered, "saved during compilation");
		expect(ActionFingerprint.compute(reportedAction, buildRoot, environment.target.toString(), [])
			!= compiledFingerprint,
			"an edit made after the compiler read a module must not be saved as clean");
		FileSystem.deleteFile(report);
		expect(!executeReported().actions[0].skipped, "missing dependency reports force compilation");
		FileTree.remove(root);
	}

	static function testPersistentDigestCache():Void {
		var root = temporaryDirectory("persistent-digests"),
			source = Path.join([root, "input.txt"]);
		File.saveContent(source, "first contents
");
		// A store of its own: the clock this test moves would otherwise put its digests in the user's.
		var store = new DigestStore(Path.join([root, "content-digests"])),
			cache = new ContentDigestCache(true, store),
			now = Sys.time();
		cache.clock = () -> now;
		var first = cache.file(source);
		expect(first == Sha256.make(File.getBytes(source)).toHex() && cache.hashes == 1,
			"a persistent cache hashes a file once");
		// Just written, so its timestamps are within the margin of the hash: the entry is racily clean and must not be trusted.
		File.saveContent(source, "other contents
");
		var second = cache.file(source);
		expect(second == Sha256.make(File.getBytes(source)).toHex() && second != first,
			"a same-size rewrite within the timestamp resolution must not return the stale digest");
		expect(cache.hashes == 2, "a racily clean entry is hashed again");
		// A clock far enough ahead makes the file old relative to the hash, so the entry is trusted from then on.
		now += 60.0;
		var third = cache.file(source);
		expect(third == second && cache.hashes == 3, "the lookup after the margin hashes once more and settles");
		expect(cache.file(source) == second && cache.file(source) == second && cache.hashes == 3,
			"a settled entry is served without reading the file");
		File.saveContent(source, "a longer replacement
");
		expect(cache.file(source) == Sha256.make(File.getBytes(source)).toHex()
			&& cache.hashes == 4, "a changed size invalidates a settled entry");
		// One cache per execution keeps its old behaviour: it trusts the signature without a margin.
		var local = new ContentDigestCache(false, new DigestStore(Path.join([root, "local-digests"])));
		local.file(source);
		local.file(source);
		expect(local.hashes == 1, "a per-execution cache serves a freshly written file from memory");
		FileTree.remove(root);
	}

	static function testDigestStore():Void {
		var root = temporaryDirectory("digest-store"),
			source = Path.join([root, "input.txt"]),
			unused = Path.join([root, "unused.txt"]),
			other = Path.join([root, "other.txt"]),
			storePath = Path.join([root, "store", "content-digests"]);
		File.saveContent(source, "first contents\n");
		File.saveContent(unused, "unused\n");
		File.saveContent(other, "other\n");
		// Just written: a hash now is within the margin of the file's times, so the store keeps nothing.
		var racy = new ContentDigestCache(false, new DigestStore(storePath));
		racy.file(source);
		racy.save();
		expect(!FileSystem.exists(storePath), "a digest of a file changed within the margin is not stored");
		// A clock far enough ahead makes the files old relative to the hash, as files last changed long ago are.
		var first = new ContentDigestCache(false, new DigestStore(storePath)), now = Sys.time() + 60.0;
		first.clock = () -> now;
		var digest = first.file(source);
		first.file(unused);
		first.save();
		var second = new ContentDigestCache(false, new DigestStore(storePath));
		expect(second.file(source) == digest && second.hashes == 0,
			"another process reads a settled digest from the store without reading the file");
		File.saveContent(source, "a longer replacement\n");
		var third = new ContentDigestCache(false, new DigestStore(storePath));
		expect(third.file(source) == Sha256.make(File.getBytes(source)).toHex() && third.hashes == 1,
			"a changed file is hashed again, not served from the store");
		// A year on, a process that hashes another file drops the entry it neither used nor made.
		var later = now + 365 * 24 * 3600.0,
			aged = new DigestStore(storePath),
			agedCache = new ContentDigestCache(false, aged);
		aged.clock = () -> later;
		agedCache.clock = () -> later;
		agedCache.file(other);
		agedCache.save();
		var after = new ContentDigestCache(false, new DigestStore(storePath));
		after.file(other);
		expect(after.hashes == 0, "a save keeps the digests it made");
		after.file(unused);
		expect(after.hashes == 1, "a save drops the entries that are old and unused");
		File.saveContent(storePath, "not a digest store\n");
		var corrupt = new ContentDigestCache(false, new DigestStore(storePath));
		expect(corrupt.file(source) == Sha256.make(File.getBytes(source)).toHex() && corrupt.hashes == 1,
			"an unreadable store is an empty one");
		// Parallel resolveAll produces identical digests in input order, deduplicates repeats, and persists settled entries.
		var batchDir = Path.join([root, "batch"]),
			batchPaths:Array<String> = [],
			expected:Array<String> = [],
			batchStorePath = Path.join([root, "store", "batch-digests"]);
		FileSystem.createDirectory(batchDir);
		for (i in 0...40) {
			var file = Path.join([batchDir, 'file-$i.txt']),
				content = 'entry-$i-' + StringTools.lpad("", "x", i * 17);
			File.saveContent(file, content);
			batchPaths.push(file);
			expected.push(Sha256.make(haxe.io.Bytes.ofString(content)).toHex());
		}
		batchPaths.push(batchPaths[0]);
		expected.push(expected[0]);
		var batchCache = new ContentDigestCache(false, new DigestStore(batchStorePath));
		batchCache.clock = () -> now;
		var resolved = batchCache.resolveAll(batchPaths, 4);
		expect(resolved.length == expected.length && batchCache.hashes == 40,
			"resolveAll hashes each unique file once");
		var allMatch = true;
		for (i in 0...expected.length)
			if (resolved[i] != expected[i])
				allMatch = false;
		expect(allMatch, "parallel resolveAll preserves exact digests and order");
		batchCache.save();
		var reloaded = new ContentDigestCache(false, new DigestStore(batchStorePath));
		var warmResolved = reloaded.resolveAll(batchPaths, 4);
		var warmMatch = reloaded.hashes == 0 && warmResolved.length == expected.length;
		for (i in 0...expected.length)
			if (warmResolved[i] != expected[i])
				warmMatch = false;
		expect(warmMatch, "reloaded DigestStore serves every batch entry without re-hashing");
		FileTree.remove(root);
	}

	static function testSharedDigestsAcrossExecutions():Void {
		var root = temporaryDirectory("shared-digests"),
			buildRoot = Path.join([root, "build"]),
			source = Path.join([root, "input.txt"]),
			output = Path.join([root, "output.txt"]);
		File.saveContent(source, "version one
");
		var environment = new BuildEnvironment(root, buildRoot),
			runs = 0,
			action = new ExecutionAction(new ActionId("shared-digests"), [], [source], [output], "write output",
				Compiler("compiler", [], root, new Map(), () -> {
					runs++;
					File.saveContent(output, "built
");
					return 0;
				}));
		var session = new BuildSession();
		var executor = () -> new Executor(environment, 1, _ -> {}, session.digests);
		expect(executor().execute(new ExecutionPlan([action])).exitCode == 0 && runs == 1,
			"the first execution runs the action");
		var again = executor().execute(new ExecutionPlan([action]));
		expect(again.actions[0].skipped && runs == 1, "an unchanged input is skipped on a shared cache");
		expect(ActionFingerprint.compute(action, buildRoot, environment.target.toString(), [],
			session.digests) == ActionFingerprint.compute(action, buildRoot, environment.target.toString(), []),
			"a shared cache yields the fingerprint a fresh one does");
		File.saveContent(source, "version two
");
		var edited = executor().execute(new ExecutionPlan([action]));
		expect(edited.exitCode == 0 && !edited.actions[0].skipped && runs == 2,
			"an edited input reruns the action through a shared cache");
		File.saveContent(source, "version 333
");
		File.saveContent(source, "version 444
");
		expect(!executor().execute(new ExecutionPlan([action])).actions[0].skipped && runs == 3,
			"a same-size edit right after a build still reruns the action");
		FileTree.remove(root);
	}

	/**
		A watch's edit build leaves work for when the watch is idle (`BuildSession.whenIdle`): the latest under each key, in the order
		first left, once. It drops the action's recorded fingerprint first (`ActionFingerprint.forget`), so a build in between reruns
		the action rather than taking outputs it did not see for up to date.
	**/
	static function testIdleWork():Void {
		var session = new BuildSession(), ran:Array<String> = [];
		session.whenIdle("a", () -> ran.push("a1"));
		session.whenIdle("b", () -> ran.push("b"));
		session.whenIdle("a", () -> ran.push("a2"));
		session.runIdleWork();
		session.runIdleWork();
		expect(ran.join(",") == "a2,b",
			'idle work runs the latest under each key, in first order, once: ${ran.join(",")}');
		var root = temporaryDirectory("idle-work"),
			buildRoot = Path.join([root, "build"]),
			source = Path.join([root, "input.txt"]),
			output = Path.join([root, "output.txt"]),
			runs = 0;
		File.saveContent(source, "input\n");
		var environment = new BuildEnvironment(root, buildRoot),
			action = new ExecutionAction(new ActionId("idle-work"), [], [source], [output], "write output",
				Compiler("compiler", [], root, new Map(), () -> {
					runs++;
					File.saveContent(output, "built\n");
					return 0;
				}));
		var execute = () -> new Executor(environment, 1, _ -> {}, session.digests).execute(new ExecutionPlan([action]));
		execute();
		expect(execute().actions[0].skipped && runs == 1, "a recorded fingerprint skips the action");
		ActionFingerprint.forget(buildRoot, action);
		expect(!execute().actions[0].skipped && runs == 2, "a forgotten fingerprint reruns the action");
		FileTree.remove(root);
	}

	static function testWorkerVersionMemo():Void {
		var session = new BuildSession(), computed = 0, compute = () -> "version-" + (++computed);
		expect(session.workerVersion("identity-a", compute) == "version-1"
			&& session.workerVersion("identity-a", compute) == "version-1"
			&& computed == 1,
			"a worker version is computed once per identity");
		expect(session.workerVersion("identity-b", compute) == "version-2"
			&& session.workerVersionsComputed == 2, "a different identity gets its own version");
		var root = temporaryDirectory("worker-memo"),
			source = Path.join([root, "compiler"]),
			home = Path.join([root, "home"]);
		FileSystem.createDirectory(Path.join([home, "stdlib"]));
		File.saveContent(Path.join([home, build.Sdk.MANIFEST]), '[roots]\nstdlib = "stdlib"\n');
		FileSystem.createDirectory(source);
		File.saveContent(Path.join([source, "A.hx"]), "class A {}
");
		var one = CompilerClient.workerVersion("haxe", source, home, root, null, session),
			baseline = session.workerVersionsComputed;
		File.saveContent(Path.join([source, "A.hx"]), "class A { var x:Int; }
");
		expect(CompilerClient.workerVersion("haxe", source, home, root, null, session) == one
			&& session.workerVersionsComputed == baseline,
			"a watch session keeps the worker it chose after the compiler sources change");
		expect(CompilerClient.workerVersion("haxe", source, home, root, null) != one,
			"without a session the version follows the sources");
		expect(CompilerClient.workerVersion("haxe", source, home, root, "4242", session) != one,
			"a profile port selects a different worker");

		var executable = build.AotCompiler.executable(home), stamp = build.AotCompiler.stamp(home);
		FileSystem.createDirectory(Path.directory(executable));
		File.saveContent(executable, "first compiler binary");
		function prebuiltVersion():String {
			File.saveContent(stamp, build.AotCompiler.sourcesDigest(home, source) + "\n");
			var program = build.AotCompiler.program(home, source);
			if (program == null)
				throw "expected a current prebuilt compiler";
			return CompilerClient.workerVersion("haxe", source, home, root, null, null, program);
		}
		var prebuilt = prebuiltVersion();
		File.saveContent(Path.join([home, "stdlib", "Library.hx"]), "class Library {}\n");
		var newLibrary = prebuiltVersion();
		expect(newLibrary != prebuilt,
			"a prebuilt worker follows a changed standard library even if its binary is identical");
		File.saveContent(executable, "replacement compiler binary");
		expect(prebuiltVersion() != newLibrary,
			"a replacement binary selects a new worker even with the same source stamp");
		// Large (>128 KiB) prebuilt binaries use sampled head+tail identity and still detect replacement.
		var largeA = haxe.io.Bytes.alloc(160 * 1024), largeB = haxe.io.Bytes.alloc(160 * 1024);
		largeA.set(0, 1);
		largeB.set(0, 1);
		largeB.set(largeB.length - 1, 2);
		File.saveBytes(executable, largeA);
		var largeVersionA = prebuiltVersion();
		File.saveBytes(executable, largeB);
		expect(prebuiltVersion() != largeVersionA,
			"a large replacement binary with changed tail selects a new worker");
		FileTree.remove(root);
	}

	/**
	 * `haxeon run --watch` patches an app live when its entry class declares the live host's entry points as static functions,
	 * read from the entry module's source: in a class named like the module or at module level, under conditional compilation.
	 */
	static function testLiveEntryPoints():Void {
		var root = temporaryDirectory("live-entry-points");
		writePackage(root, '{"version":1,"package":{"name":"entry"},"entry":"app.Main","sourceRoots":["src"]}', []);
		var project = ProjectDiscovery.discover(Path.join([root, "haxeon.toml"])),
			main = Path.join([root, "src", "app", "Main.hx"]);
		function missing(source:Null<String>):String {
			if (source != null) {
				ensureDirectory(Path.directory(main));
				File.saveContent(main, source);
			}
			return LiveHostBuild.missingEntryPoints(project).join(",");
		}
		var all = "start,tick,saveState,restoreState,close";
		expect(missing(null) == all, "an entry module the source roots do not hold has none of the entry points");
		var points = "static function start(arguments:String):Void {}\n\tstatic function tick():Int return 0;\n"
			+ "\tstatic function saveState():String return \"\";\n\tstatic function restoreState(state:String):Void {}\n"
			+ "\tstatic function close():Int return 0;\n";
		expect(missing('package app;\nclass Main {\n\tstatic function main() {}\n\t$points}\n') == "",
			"an entry class with every entry point can be patched live");
		expect(missing('package app;\nclass Main {\n\tstatic function main() {}\n\t${StringTools.replace(points, "tick", "step")}}\n')
			== "tick", "an entry class without tick is relaunched, and tick is named");
		expect(missing('package app;\nclass Main {\n\tfunction new() {}\n\tstatic function main() {}\n\t'
			+ StringTools.replace(points, "static function close", "function close") + '}\n') == "close",
			"an instance close is not the entry point");
		expect(missing('package app;\nclass Other {\n\t$points}\nclass Main {\n\tstatic function main() {}\n}\n')
			== all,
			"another class's entry points are not the entry class's");
		expect(missing('package app;\nfunction main() {}\n' + StringTools.replace(points, "static ", "") + '\n') == "",
			"module-level functions are the entry class's static functions");
		expect(missing('package app;\nclass Main {\n\tstatic function main() {}\n#if never\n\t$points#end\n}\n') == all,
			"entry points left out by conditional compilation are missing");
		expect(missing("package app;\nclass Main {") == all,
			"an entry module that does not parse has none of the entry points");
		FileTree.remove(root);
	}

	/** The watch snapshot stats each Haxe file under the source roots and the manifest, and nothing else. */
	@:access(cli.live.WatchRun)
	static function testWatchSnapshot():Void {
		var root = temporaryDirectory("watch-snapshot");
		writePackage(root, '{"version":1,"package":{"name":"watched"},"entry":"Main","sourceRoots":["src"]}',
			[
				"src/Main.hx",
				"src/deep/er/B.hx",
				"src/notes.txt",
				"src/folder.hx/C.hx"
			]);
		ensureDirectory(Path.join([root, "src", "empty"]));
		var project = ProjectDiscovery.discover(Path.join([root, "haxeon.toml"])),
			files = WatchRun.snapshot(project),
			names = [
				for (path in files.keys())
					path.split("\\").join("/").substr(root.split("\\").join("/").length + 1)
			];
		names.sort(Reflect.compare);
		expect(names.join(",") == "haxeon.toml,src/Main.hx,src/deep/er/B.hx,src/folder.hx/C.hx",
			"the snapshot holds the manifest and the Haxe files, not directories or other files: " + names.join(","));
		for (path => stamp in files) {
			var stat = FileSystem.stat(path);
			expect(StringTools.startsWith(stamp, '${stat.mtime.getTime()}:${stat.size}'),
				"a snapshot entry is the file's modification time and size");
		}
		expect(WatchRun.same(files, WatchRun.snapshot(project)), "files nobody wrote keep their snapshot");
		// The time has a resolution of a second: a same-size save just after the snapshot differs only in its content.
		var main = Path.join([root, "src", "Main.hx"]), text = File.getContent(main);
		File.saveContent(main, text.substr(0, text.length - 1) + (text.charAt(text.length - 1) == "x" ? "y" : "x"));
		expect(!WatchRun.same(files, WatchRun.snapshot(project)), "a same-size save right after a snapshot changes it");
		File.saveContent(main, text);
		File.saveContent(Path.join([root, "src", "Main.hx"]), "class Main { static function main() {} }
");
		expect(!WatchRun.same(files, WatchRun.snapshot(project)), "an edit changes the snapshot");
		FileTree.remove(root);
	}

	#if (target.threaded && !eval)
	/**
	 * A save that lands while a build runs is built next, after a failed build and after a successful one. Three quick saves
	 * once left the app on the first: its build failed and the watch loop took the snapshot after it as built.
	 */
	static function testWatchBuildsSavesMadeDuringABuild():Void {
		var root = temporaryDirectory("watch-during-build");
		writePackage(root, '{"version":1,"package":{"name":"watched"},"entry":"Main","sourceRoots":["src"]}',
			["src/Main.hx"]);
		var project = ProjectDiscovery.discover(Path.join([root, "haxeon.toml"])),
			source = Path.join([
				root,
				"src",
				"Main.hx"
			]);
		var saves = 1;
		function save():Void File.saveContent(source,
			"class Main { static function main() {} }" + StringTools.lpad("", " ", saves++) + "\n");
		Thread.create(function() {
			Sys.sleep(1.0);
			save();
		});
		var builds:Array<String> = [];
		var program = Sys.programPath();
		// The app sleeps long enough for every build; each successful build relaunches it.
		var status = WatchRun.run(project, Sys.executablePath(), program, ["--watch-test-app", "6"], null, "Main", null,
			function(_) {
				builds.push(File.getContent(source));
				switch builds.length {
					case 1:
						// Saved during the first build, which fails.
						save();
						return null;
					case 2:
						// Saved during the second build, which succeeds.
						save();
						return project;
					default:
						return null;
				}
			}, compiler.driver.Verbosity.Minimal);
		expect(status == 0, "the watched app exits normally");
		expect(builds.length == 3, 'every save made during a build is built: ${builds.length} builds for 3 saves');
		expect(builds[2] == File.getContent(source), "the last build saw the last save");
		var kinds:Array<String> = [];
		for (line in File.getContent(WatchEvents.pathFor(program)).split("\n"))
			if (line.length > 0)
				kinds.push(haxe.Json.parse(line).kind);
		expect(kinds.join(",")
			== "rebuild-started,build-failed,rebuild-started,build-ok,reload,rebuild-started,build-failed",
			"the events file records each rebuild and its result: " + kinds.join(","));
		expect(Sys.getEnv(WatchEvents.ENVIRONMENT) == WatchEvents.pathFor(program),
			"the watched app learns the events file from its environment");
		FileSystem.deleteFile(WatchEvents.pathFor(program));
		FileTree.remove(root);
	}
	#end

	/** Build output reaches the events file line by line, however a child process splits it, as one JSON object per line. */
	static function testWatchEventsFile():Void {
		var lines:Array<String> = [];
		OutputCapture.begin(line -> lines.push(line));
		OutputCapture.record("src/A.hx:4:2: E1005: Missing return\r\nsecond ");
		OutputCapture.record("half\n");
		build.BuildOutput.line("compiler: 12 ms");
		OutputCapture.record("unterminated");
		OutputCapture.end();
		OutputCapture.record("not captured\n");
		expect(lines.join("|") == "src/A.hx:4:2: E1005: Missing return|second half|compiler: 12 ms|unterminated",
			"each printed line is delivered once, whole: " + lines.join("|"));
		var root = temporaryDirectory("watch-events"), path = WatchEvents.pathFor(Path.join([root, "live.hl"]));
		File.saveContent(path, "stale\n");
		WatchEvents.reset(path);
		WatchEvents.emit(path, "rebuild-started", 1, null, null, ["src/A.hx"]);
		WatchEvents.emit(path, "output-line", 1, null, "src/A.hx:4:2: E1005: \"quoted\"");
		WatchEvents.emit(path, "patch-rejected", null, 3, null, null, null, "refused");
		WatchEvents.emit(null, "ignored");
		var events:Array<Dynamic> =
			[for (line in File.getContent(path).split("\n")) if (line.length > 0) haxe.Json.parse(line)];
		expect(events.length == 3, "a new watch starts the file empty, one line per event: " + events.length);
		expect(events[0].kind == "rebuild-started" && events[0].build == 1 && events[0].changedFiles[0] == "src/A.hx"
			&& events[0].time > 0,
			"an event carries its kind, time and fields");
		expect(events[1].line == "src/A.hx:4:2: E1005: \"quoted\"", "an output line survives JSON quoting");
		expect(events[2].revision == 3 && events[2].message == "refused" && events[2].build == null,
			"fields that do not apply are null");
		// A rebuild's output lines are queued and appended in batches; all of them are in the file, in order, before the
		// event written after the batch is closed.
		WatchEvents.reset(path);
		var batch = new WatchEventLines(path, 2);
		OutputCapture.begin(batch.add);
		for (index in 0...500)
			OutputCapture.record('line $index\n');
		var waited = 0.0;
		while (File.getContent(path).split("\n").length - 1 < 500 && waited < 10.0) {
			Sys.sleep(0.05);
			waited += 0.05;
		}
		expect(File.getContent(path).split("\n").length - 1 == 500,
			"queued lines reach the file while the build still runs");
		OutputCapture.record("last\n");
		OutputCapture.end();
		batch.close();
		WatchEvents.emit(path, "build-failed", 2);
		var batched:Array<Dynamic> =
			[for (line in File.getContent(path).split("\n")) if (line.length > 0) haxe.Json.parse(line)];
		expect(batched.length == 502, "every output line is written once, then the result: " + batched.length);
		var ordered = batched.length == 502 && batched[500].line == "last" && batched[501].kind == "build-failed";
		if (ordered)
			for (index in 0...500)
				if (batched[index].kind != "output-line" || batched[index].build != 2
					|| batched[index].line != 'line $index')
					ordered = false;
		expect(ordered, "batched output lines keep their order and come before the build's result");
		// A file that cannot be written (its path is a directory) is not the build's problem.
		var blocked = new WatchEventLines(root, 3);
		blocked.add("dropped");
		blocked.close();
		FileTree.remove(root);
	}

	static function testWatchChangeClassification():Void {
		var before = ["src/A.hx" => "1:10", "src/B.hx" => "1:20", "haxeon.toml" => "1:30"];
		var edited = ["src/A.hx" => "2:11", "src/B.hx" => "1:20", "haxeon.toml" => "1:30"];
		var change = WatchRun.classify(before, edited);
		expect(change.compilerOnly && !change.structural, "editing a Haxe file's contents keeps the resolved project");
		var added = [
			"src/A.hx" => "1:10",
			"src/B.hx" => "1:20",
			"src/C.hx" => "2:5",
			"haxeon.toml" => "1:30"
		];
		change = WatchRun.classify(before, added);
		expect(change.compilerOnly && change.structural, "a new Haxe file changes the project's sources");
		var removed = ["src/A.hx" => "1:10", "haxeon.toml" => "1:30"];
		change = WatchRun.classify(before, removed);
		expect(change.compilerOnly && change.structural, "a deleted Haxe file changes the project's sources");
		var manifest = ["src/A.hx" => "1:10", "src/B.hx" => "1:20", "haxeon.toml" => "2:31"];
		change = WatchRun.classify(before, manifest);
		expect(!change.compilerOnly && change.structural, "a manifest edit forces a new resolution");
		var native = [
			"src/A.hx" => "1:10",
			"src/B.hx" => "1:20",
			"haxeon.toml" => "1:30",
			"native/x.c" => "1:1"
		];
		change = WatchRun.classify(before, native);
		expect(!change.compilerOnly && change.structural, "a new native file forces a new resolution");
	}

	static function testDelegatedNativeInvalidation():Void {
		var root = temporaryDirectory("delegated-native"),
			buildRoot = Path.join([root, "build"]),
			nativeSource = Path.join([root, "native.c"]),
			binding = Path.join([root, "api.hxi"]),
			stamp = Path.join([root, "native.stamp"]),
			output = Path.join([root, "app.hl"]),
			nativeRuns = 0,
			compilerRuns = 0,
			failNative = false;
		File.saveContent(nativeSource, "first native implementation");
		File.saveContent(binding, "first binding");
		var nativeAction = new ExecutionAction(new ActionId("native-cmake-build:fixture"), [], [nativeSource], [stamp],
			"native",
			Compiler("fixture-native", [], root, new Map(),
			() -> {
				nativeRuns++;
				File.saveContent(stamp, Std.string(nativeRuns));
				return failNative ? 1 : 0;
			}),
				true, true),
				compileAction = new ExecutionAction(new ActionId("fixture-compile"), [nativeAction.id], [binding],
				[output], "compile",
				Compiler("fixture-compiler", [], root, new Map(), () -> {
			compilerRuns++;
			File.saveContent(output, "bytecode");
			return 0;
		}), false),
			plan = new ExecutionPlan([nativeAction, compileAction]),
			environment = new BuildEnvironment(root, buildRoot);
		expect(new Executor(environment, 1, _ -> {}).execute(plan).exitCode == 0, "initial delegated build succeeds");
		File.saveContent(nativeSource, "changed native implementation");
		expect(new Executor(environment, 1, _ -> {}).execute(plan).exitCode == 0 && nativeRuns == 2
			&& compilerRuns == 1,
			"native changes run the delegate without recompiling independent bytecode");
		File.saveContent(binding, "changed FFI binding");
		expect(new Executor(environment, 1, _ -> {}).execute(plan).exitCode == 0 && compilerRuns == 2,
			"binding changes still recompile bytecode");
		failNative = true;
		var failed = new Executor(environment, 1, _ -> {}).execute(plan);
		expect(failed.exitCode != 0 && failed.actions[1].blocked && compilerRuns == 2,
			"a failed ordering dependency blocks even cached bytecode");
		// The provider says a package's stamp is not shareable: it cannot restore the runtime libraries the tree built.
		var stampAction = new ExecutionAction(new ActionId("native-cmake-build:stamp"), [], [], [stamp], "stamp",
			Process("cmake", [], root, new Map()), true, false, false, null, false),
			fileAction = new ExecutionAction(new ActionId("native-cmake-build:file"), [], [], [stamp], "file",
				Process("cmake", [], root, new Map()));
		expect(!build.execution.ArtifactCache.isShareable(stampAction),
			"an action that declares itself unshareable is never cached");
		expect(build.execution.ArtifactCache.isShareable(fileAction),
			"shareability comes from the action, not from its name");
		FileTree.remove(root);
	}

	/**
		An action that always runs (a delegated CMake build) is not fingerprinted by its inputs before it runs: the actions after
		it see what it produced, so they rerun when its outputs change and stay up to date when it had nothing to do.
	**/
	static function testAlwaysRunFingerprintsWhatItProduced():Void {
		var root = temporaryDirectory("always-run-produced"),
			buildRoot = Path.join([root, "build"]),
			source = Path.join([root, "source"]),
			library = Path.join([root, "out", "library.dll"]),
			beside = Path.join([root, "out", "beside.dll"]),
			linked = Path.join([root, "linked.txt"]),
			rewrite = true,
			version = "A",
			links = 0;
		FileSystem.createDirectory(source);
		FileSystem.createDirectory(Path.join([root, "out"]));
		for (name in ["a", "b", "c", "d", "e"])
			File.saveContent(Path.join([source, name + ".c"]), name);
		// Persistent, as a watch session's is: the cache an execution shares with the next one.
		var digests = new ContentDigestCache(true, new DigestStore(Path.join([root, "digests"]))),
			delegated = new ExecutionAction(new ActionId("native-cmake-build:produced"), [], [source], [library],
				"delegated", Compiler("fixture-native", [], root, new Map(), () -> {
					if (rewrite)
						File.saveContent(library, "library " + version);
					return 0;
				}), true, true),
					link = new ExecutionAction(new ActionId("link:produced"), [delegated.id], [], [linked], "link",
					Compiler("fixture-link", [], root, new Map(), () -> {
			links++;
			File.saveContent(linked, Std.string(links));
			return 0;
		})),
			plan = new ExecutionPlan([delegated, link]),
			environment = new BuildEnvironment(root, buildRoot),
			execute = () -> new Executor(environment, 1, _ -> {}, digests).execute(plan);
		expect(execute().exitCode == 0 && links == 1, "the first build links");
		var hashed = digests.hashes;
		rewrite = false;
		File.saveContent(Path.join([source, "a.c"]), "edited, but the delegate decides");
		expect(execute().exitCode == 0 && links == 1,
			"outputs the delegate left alone keep the next actions up to date");
		expect(digests.hashes - hashed <= 1,
			'only the declared output is hashed, not the delegate\'s source tree (${digests.hashes - hashed} files hashed)');
		// The same size, and as a rule within the same second as the first write: only the content tells them apart.
		rewrite = true;
		version = "B";
		expect(execute().exitCode == 0 && links == 2, "outputs the delegate rewrote rerun the next actions");
		rewrite = false;
		File.saveContent(beside, "a library a CMake target left beside the declared one");
		expect(execute().exitCode == 0 && links == 3, "a library beside the declared outputs counts as produced");
		File.saveContent(Path.join([root, "out", "notes.txt"]), "other extension");
		expect(execute().exitCode == 0 && links == 3, "files of other kinds beside the outputs do not");
		FileTree.remove(root);
	}

	#if (target.threaded && !eval)
	/**
		A step under a shared tree's lock holds a worker slot while it runs, so `--jobs` bounds the native builds, but not while
		it waits for another build's lock: then a ready action takes the slot.
	**/
	static function testSharedLockSlots():Void {
		if (!cmakeAvailable())
			return;
		var root = Path.normalize(temporaryDirectory("shared-lock-slots")),
			script = checkoutScript("haxeon-locked.cmake"),
			environment = new BuildEnvironment(root, Path.join([root, "build"])),
			log = Path.join([root, "log.txt"]),
			append = Path.join([root, "append.cmake"]);
		File.saveContent(log, "");
		File.saveContent(append,
			'file(APPEND "${log}" "$${NAME}+")\nif(SLEEP)\n  execute_process(COMMAND "$${CMAKE_COMMAND}" -E sleep $${SLEEP})\nendif()\n'
			+ 'file(APPEND "${log}" "$${NAME}-")\n');
		function step(name:String, lock:Null<String>, sleep:String):ActionKind {
			var command = ["-DNAME=" + name, "-DSLEEP=" + sleep, "-P", append];
			return lock == null ? Process("cmake", command, root,
				new Map()) : Process("cmake", [
					"-DLOCK=" + lock,
					"-DHOLDER=test",
					"-P",
					script,
					"--",
					"cmake"
				].concat(command), root,
				new Map());
		}
		var first = ExecutionAction.create(new ActionId("a-first"), [], [], [], "first",
			step("a", Path.join([root, "one.lock"]), "0.4"), new ActionFlags().underSharedLock()),
			second = ExecutionAction.create(new ActionId("b-second"), [], [], [], "second",
				step("b", Path.join([root, "two.lock"]), "0.4"), new ActionFlags().underSharedLock());
		var result = new Executor(environment, 1, _ -> {}).execute(new ExecutionPlan([first, second]));
		expect(result.exitCode == 0 && File.getContent(log) == "a+a-b+b-",
			'with one worker, steps under the locks of different trees run one at a time: ${File.getContent(log)}');

		File.saveContent(log, "");
		var held = Path.join([root, "held.lock"]), holderDone = new Lock();
		Thread.create(() -> {
			ProcessRunner.run("cmake", [
				"-DLOCK=" + held,
				"-DHOLDER=another build",
				"-P",
				script,
				"--",
				"cmake",
				"-E",
				"sleep",
				"1.5"
			], root, new Map());
			holderDone.release();
		});
		var deadline = Sys.time() + 30;
		while (!FileSystem.exists(held + ".holder") && Sys.time() < deadline)
			Sys.sleep(0.02);
		var waiting = ExecutionAction.create(new ActionId("a-waiting"), [], [], [], "waiting", step("w", held, "0"),
			new ActionFlags().underSharedLock()),
			quick = ExecutionAction.create(new ActionId("b-quick"), [], [], [], "quick", step("q", null, "0"),
				new ActionFlags());
		result = new Executor(environment, 1, _ -> {}).execute(new ExecutionPlan([waiting, quick]));
		holderDone.wait();
		expect(result.exitCode == 0 && File.getContent(log) == "q+q-w+w-",
			'with one worker, a step waiting for another build\'s lock gives its slot to a ready action: ${File.getContent(log)}');
		FileTree.remove(root);
	}

	/** A compile, the long action at the end of a short chain, starts before the steps of longer chains. */
	static function testCompilesStartFirst():Void {
		var root = temporaryDirectory("compiles-first"),
			environment = new BuildEnvironment(root, Path.join([root, "build"])),
			// The order depends on the kind of action, so the configure is a process: HashLink itself, as in
			// testLaunchEnvironmentCopies, is sure to start on Windows, and `sh` elsewhere.
			windows = Sys.systemName() == "Windows",
			configure = ExecutionAction.create(new ActionId("a-configure"), [], [], [], "configure",
				Process(windows ? Sys.executablePath() : "sh", windows ? ["--version"] : ["-c", "true"], root,
				new Map()),
				new ActionFlags().delegated()),
			build = ExecutionAction.create(new ActionId("a-build"), [configure.id], [], [], "build",
				Compiler("fixture-build", [], root, new Map(), () -> 0), new ActionFlags().delegated()),
			compile = ExecutionAction.create(new ActionId("z-compile"), [], [], [], "compile",
				Compiler("fixture-compile", [], root, new Map(), () -> 0), new ActionFlags().delegated());
		// The compile is a Compiler action; the configure, a process on a deeper chain, would otherwise go first.
		var result = new Executor(environment, 1, _ -> {}).execute(new ExecutionPlan([configure, build, compile]));
		expect(result.exitCode == 0,
			"the compile and the chain succeed: "
			+ [for (r in result.actions) r.id.key() + "=" + r.exitCode].join(", "));
		expect(result.actions[0].id.key() == "z-compile",
			"a ready compile starts before the steps of a longer chain: "
			+ [for (r in result.actions) r.id.key()].join(", "));
		FileTree.remove(root);
	}
	#end

	/**
		haxeon-locked.cmake skips a step that another build ran successfully after this build began, and only then: a run from
		before this build, a failed run, a different command, a later run of another command of the same step or of an earlier
		step, or a missing output all mean the step runs.
	**/
	static function testLockedStepsCoalesce():Void {
		if (!cmakeAvailable())
			return;
		var root = Path.normalize(temporaryDirectory("locked-coalesce")),
			script = checkoutScript("haxeon-locked.cmake"),
			lock = Path.join([root, "tree.lock"]),
			counter = Path.join([root, "runs.txt"]),
			output = Path.join([root, "output.txt"]),
			epoch = Path.join([root, "epoch.txt"]),
			bump = Path.join([root, "bump.cmake"]);
		File.saveContent(counter, "");
		File.saveContent(bump, 'file(APPEND "${counter}" "x")\nfile(WRITE "${output}" "made")\n'
			+ 'file(WRITE "${epoch}" "$$ENV{SOURCE_DATE_EPOCH}")\n'
			+ 'if("$$ENV{FAIL}")\n  message(FATAL_ERROR "failing")\nendif()\n');
		function variables(started:Null<String>, fail:Bool, ?extra:Map<String, String>):Map<String, String> {
			var environment = new Map<String, String>();
			if (started != null)
				environment.set("HAXEON_BUILD_STARTED_MS", started);
			environment.set("FAIL", fail ? "1" : "");
			if (extra != null)
				for (key in extra.keys()) {
					var val = extra.get(key);
					if (val != null)
						environment.set(key, val);
				}
			return environment;
		}
		function run(started:Null<String>, fail:Bool = false, variant:Null<String> = "a", step:Null<String> = "build",
				?extra:Null<Map<String, String>>):Int {
			return ProcessRunner.run("cmake", [
				"-DLOCK=" + lock,
				"-DHOLDER=test",
				"-DSTEP=" + (step ?? "build"),
				"-DEXPECT=" + output,
				"-P",
				script,
				"--",
				"cmake",
				"-DVARIANT=" + (variant ?? "a"),
				"-P",
				bump
			], root, variables(started, fail, extra));
		}
		function runs():Int
			return File.getContent(counter).length;
		var before = millisecondsFromNow(-60);
		expect(run(millisecondsFromNow(-60)) == 0 && runs() == 1, "a first run of a step runs it");
		expect(run(before) == 0 && runs() == 1, "a build that began before the last run skips the step");
		expect(run(millisecondsFromNow(0)) == 0 && runs() == 2, "a build that began after the last run runs it");
		expect(run(null) == 0 && runs() == 3, "without a start time nothing is skipped");
		expect(run(before, false, "b") == 0 && runs() == 4, "another command is another step");
		expect(run(before) == 0 && runs() == 5,
			"a later run of another command of the step replaces the stamp, so the first command runs again");
		expect(run(before) == 0 && runs() == 5, "and is then up to date again");
		FileSystem.deleteFile(output);
		expect(run(before) == 0 && runs() == 6, "a step whose output is gone runs again");
		expect(run(millisecondsFromNow(0), true) != 0 && runs() == 7, "a failing run fails");
		expect(run(before) == 0 && runs() == 8, "a failed run leaves nothing to skip to");
		expect(run(before, false, "a", "configure") == 0 && runs() == 9, "the configure of the tree runs");
		expect(run(before) == 0 && runs() == 10, "a configure that ran after the build makes the build run again");
		expect(run(before, false, "a", "configure") == 0 && run(before) == 0 && runs() == 10,
			"both are up to date then");
		expect(run(before, false, "b", "configure") == 0 && run(before) == 0 && runs() == 12,
			"a configure with another command makes the build run again");

		// SOURCE_DATE_EPOCH fixes string(TIMESTAMP): the stamps must still carry the clock, and the command still sees it.
		var fixed = ["SOURCE_DATE_EPOCH" => "1"];
		expect(run(millisecondsFromNow(0), false, "c", "build", fixed) == 0 && runs() == 13
			&& File.getContent(epoch) == "1", "the command sees SOURCE_DATE_EPOCH");
		expect(run(before, false, "c", "build", fixed) == 0 && runs() == 13,
			"with SOURCE_DATE_EPOCH set, a run after this build began is still recognised");

		// A CMake cache of another source is dropped before the step is checked, so the step runs and configures the tree anew.
		var tree = Path.join([root, "tree"]),
			cache = Path.join([tree, "CMakeCache.txt"]),
			writeCache = Path.join([root, "write-cache.cmake"]);
		FileSystem.createDirectory(tree);
		File.saveContent(writeCache,
			'file(APPEND "${counter}" "x")\nfile(WRITE "${cache}" "CMAKE_HOME_DIRECTORY:INTERNAL=${root}\\n")\n');
		function configure(started:String):Int
			return ProcessRunner.run("cmake", [
				"-DLOCK=" + lock,
				"-DHOLDER=test",
				"-DSTEP=configure",
				"-DCACHE_FILE=" + cache,
				"-DSOURCE=" + root,
				"-DEXPECT=" + cache,
				"-P",
				script,
				"--",
				"cmake",
				"-P",
				writeCache
			], root, variables(started, false));
		expect(configure(millisecondsFromNow(0)) == 0 && runs() == 14 && configure(before) == 0 && runs() == 14,
			"a configure is skipped like any step");
		File.saveContent(cache, "CMAKE_HOME_DIRECTORY:INTERNAL=" + Path.join([root, "elsewhere"]) + "\n");
		expect(configure(before) == 0 && runs() == 15 && File.getContent(cache).indexOf("elsewhere") < 0,
			"a cache that another source generated is not taken for this build's configure");

		#if (target.threaded && !eval)
		// Two builds of one step at once: the second waits for the first, then skips the step.
		var slow = Path.join([root, "slow.cmake"]), slowOutput = Path.join([root, "slow.txt"]);
		File.saveContent(slow,
			'file(APPEND "${counter}" "x")\nexecute_process(COMMAND "$${CMAKE_COMMAND}" -E sleep 1.5)\n'
			+ 'file(APPEND "${slowOutput}" "made")\n');
		function runSlow(lockFile:String, started:String, ?extra:Map<String, String>):Int
			return ProcessRunner.run("cmake", [
				"-DLOCK=" + lockFile,
				"-DHOLDER=test",
				"-DEXPECT=" + slowOutput,
				"-P",
				script,
				"--",
				"cmake",
				"-P",
				slow
			], root, variables(started, false, extra));
		function holding(lockFile:String, started:String):Lock {
			var done = new Lock();
			Thread.create(() -> {
				runSlow(lockFile, started);
				done.release();
			});
			var deadline = Sys.time() + 30;
			while (!FileSystem.exists(lockFile + ".holder") && Sys.time() < deadline)
				Sys.sleep(0.02);
			return done;
		}
		var started = millisecondsFromNow(0),
			together = Path.join([root, "together.lock"]),
			first = holding(together, started);
		expect(runSlow(together, started) == 0, "the second build of a step waits for the first");
		first.wait();
		expect(runs() == 16, "two builds that start one step together run it once");

		// Told where to report a held lock, a run reports it instead of waiting; a wait-only run then waits and runs nothing.
		var busy = Path.join([root, "busy"]), reported = Path.join([root, "reported.lock"]);
		started = millisecondsFromNow(0);
		FileTree.remove(slowOutput);
		var holder = holding(reported, started);
		expect(runSlow(reported, started, ["HAXEON_LOCK_BUSY" => busy]) == 0 && FileSystem.exists(busy),
			"a held lock is reported to the executor rather than waited for");
		expect(runSlow(reported, started, ["HAXEON_LOCK_WAIT_ONLY" => "1"]) == 0 && FileSystem.exists(slowOutput),
			"a wait-only run returns once the other build is done");
		holder.wait();
		expect(runs() == 17, "neither the report nor the wait runs the step");
		#end
		FileTree.remove(root);
	}

	/**
		A failed toolchain probe is not taken for done: the script records the failure without a stamp, and lowering deletes a
		mark that records a failure or another CMake version, so the next build probes again.
	**/
	static function testToolchainProbeRetries():Void {
		if (!cmakeAvailable())
			return;
		var root = Path.normalize(temporaryDirectory("probe-retry")),
			script = checkoutScript("haxeon-locked.cmake"),
			version = cmakeVersion(),
			counter = Path.join([root, "runs.txt"]),
			probe = Path.join([root, "probe"]),
			mark = Path.join([probe, "probed"]),
			initialCache = Path.join([probe, "initial-cache.cmake"]),
			command = Path.join([root, "command.cmake"]);
		File.saveContent(counter, "");
		File.saveContent(command,
			'file(APPEND "${counter}" "x")\nif("$$ENV{FAIL}")\n  message(FATAL_ERROR "failing")\nendif()\n');
		function run(fail:Bool):Int
			return ProcessRunner.run("cmake", [
				"-DLOCK=" + probe + ".lock",
				"-DHOLDER=test",
				"-DSTEP=probe",
				"-DPROBE_SOURCE=" + Path.join([probe, "source"]),
				"-DPROBE_BUILD=" + Path.join([probe, "build"]),
				"-DPROBE_CACHE=" + initialCache,
				"-DPROBE_ENTRIES=FIRST=one;SECOND=two",
				"-DPROBE_MARK=" + mark,
				"-DEXPECT=" + mark,
				"-P",
				script,
				"--",
				"cmake",
				"-P",
				command
			], root, [
				"HAXEON_BUILD_STARTED_MS" => millisecondsFromNow(-60),
				"FAIL" => (fail ? "1" : "")
			]);
		function runs():Int
			return File.getContent(counter).length;
		function recorded():String
			return StringTools.trim(File.getContent(mark));
		expect(run(true) == 0 && runs() == 1 && StringTools.startsWith(recorded(), "1 "),
			'a failed probe does not fail the build, and its mark records the failure: ${recorded()}');
		expect(run(true) == 0 && runs() == 2, "a failed probe leaves nothing to skip to");
		expect(run(false) == 0 && runs() == 3 && recorded() == "0 " + version,
			'a successful probe records the CMake version that ran it: ${recorded()}');
		expect(run(false) == 0 && runs() == 3, "a successful probe is not repeated");
		expect(File.getContent(initialCache).indexOf('set(SECOND [==[two]==] CACHE STRING "")') >= 0,
			"the probe writes the initial cache from its entries");

		var saved = Sys.getEnv("HAXEON_NATIVE_CACHE");
		Sys.putEnv("HAXEON_NATIVE_CACHE", Path.join([root, "cache"]));
		var environment = new BuildEnvironment(root, Path.join([root, "build"])),
			cacheRoot = NativeCache.root(sdk(), environment);
		Sys.putEnv("HAXEON_NATIVE_CACHE", saved == null ? "" : saved);
		var layout = new TargetLayout(environment),
			resolvedCacheRoot = Needed.present(cacheRoot, "NativeCache.root"),
			lowered = () -> NativeCache.toolchainProbe(resolvedCacheRoot, layout, environment, ["FIRST=one"], "ninja"),
			marker = lowered().marker;
		ensureDirectory(Path.directory(marker));
		for (content in ["1 " + version, "0 0.0.1", "0"]) {
			File.saveContent(marker, content + "\n");
			lowered();
			expect(!FileSystem.exists(marker), 'lowering forgets a probe recorded as "$content", so it runs again');
		}
		expect([for (name in FileSystem.readDirectory(Path.directory(marker))) if (name.indexOf(".unusable-") >= 0)
			name].length == 0,
			"a forgotten probe's mark leaves no copy behind");
		File.saveContent(marker, "0 " + version + "\n");
		lowered();
		expect(FileSystem.exists(marker), "lowering keeps a successful probe of this CMake version");
		FileTree.remove(root);
	}

	/**
		Windows: a tree configured for the first time with the probe's seed takes the probe's compiler and runs no compiler
		detection of its own; a seed from another CMake version is not used.
	**/
	static function testSeededTreeSkipsDetection():Void {
		if (Sys.systemName() != "Windows" || !cmakeAvailable()
			|| !build.native.MsvcEnvironment.ensure(build.Target.TargetArch.X64))
			return;
		var ninja = NativeCMakeProvider.ninjaExecutable(sdk());
		if (ProcessRunner.capture(ninja, ["--version"]).status != 0)
			return;
		var root = Path.normalize(temporaryDirectory("seeded-tree")),
			script = checkoutScript("haxeon-locked.cmake"),
			version = cmakeVersion(),
			probe = Path.join([root, "probe"]),
			mark = Path.join([probe, "probed"]),
			initialCache = Path.join([probe, "initial-cache.cmake"]),
			seed = Path.join([probe, "build", "CMakeFiles"]),
			source = Path.join([root, "source"]),
			generator = ["-G", "Ninja",
				"-DCMAKE_BUILD_TYPE=Release"].concat(Path.isAbsolute(ninja) ? ["-DCMAKE_MAKE_PROGRAM=" + ninja] : []);
		var status = ProcessRunner.run("cmake", [
			"-DLOCK=" + probe + ".lock",
			"-DHOLDER=test",
			"-DSTEP=probe",
			"-DPROBE_SOURCE=" + Path.join([probe, "source"]),
			"-DPROBE_BUILD=" + Path.join([probe, "build"]),
			"-DPROBE_CACHE=" + initialCache,
			"-DPROBE_ENTRIES=CMAKE_C_COMPILER=cl;CMAKE_CXX_COMPILER=cl;CMAKE_TRY_COMPILE_CONFIGURATION=Release",
			"-DPROBE_MARK=" + mark,
			"-DEXPECT=" + mark,
			"-P",
			script,
			"--",
			"cmake",
			"-C",
			initialCache,
			"-S",
			Path.join([probe, "source"]),
			"-B",
			Path.join([probe, "build"])
		].concat(generator), root, new Map());
		expect(status == 0 && StringTools.trim(File.getContent(mark)) == "0 " + version,
			"the probe detects the toolchain");
		expect(FileSystem.exists(Path.join([seed, version, "CompilerIdC"])),
			"the probe identified the C compiler itself");
		ensureDirectory(source);
		// The project reports the compiler it configured with: a seeded tree's cache keeps the initial cache's `cl`, and the
		// compiler CMake uses comes from the probe's CMakeCCompiler.cmake.
		File.saveContent(Path.join([source, "CMakeLists.txt"]),
			"cmake_minimum_required(VERSION 3.19)\nproject(seeded LANGUAGES C)\n"
			+ 'file(WRITE "$${CMAKE_BINARY_DIR}/compiler.txt" "$${CMAKE_C_COMPILER}")\n');
		function configure(tree:String):Int
			return ProcessRunner.run("cmake", [
				"-DLOCK=" + tree + ".lock",
				"-DHOLDER=test",
				"-DSTEP=configure",
				"-DCACHE_FILE=" + Path.join([tree, "CMakeCache.txt"]),
				"-DSOURCE=" + source,
				"-DSEED=" + seed,
				"-DSEED_MARK=" + mark,
				"-DEXPECT=" + Path.join([tree, "CMakeCache.txt"]),
				"-P",
				script,
				"--",
				"cmake",
				"-C",
				initialCache,
				"-S",
				source,
				"-B",
				tree
			].concat(generator), root, new Map());
		function cacheEntry(tree:String, name:String):Null<String> {
			for (line in File.getContent(Path.join([tree, "CMakeCache.txt"])).split("\n"))
				if (StringTools.startsWith(line, name + ":"))
					return StringTools.trim(line.substr(line.indexOf("=") + 1));
			return null;
		}
		function detected(tree:String):Bool {
			var log = Path.join([tree, "CMakeFiles", "CMakeConfigureLog.yaml"]);
			return FileSystem.exists(Path.join([tree, "CMakeFiles", version, "CompilerIdC"]))
				|| (FileSystem.exists(log) && File.getContent(log).indexOf("Detecting C compiler ABI info") >= 0);
		}
		var seeded = Path.join([root, "seeded"]);
		expect(configure(seeded) == 0, "a seeded tree configures");
		var probeCompiler = cacheEntry(Path.join([probe, "build"]), "CMAKE_C_COMPILER"),
			seededCompiler = StringTools.trim(File.getContent(Path.join([seeded, "compiler.txt"])));
		expect(probeCompiler != null && Path.isAbsolute(probeCompiler) && seededCompiler == probeCompiler
			&& cacheEntry(seeded, "CMAKE_PLATFORM_INFO_INITIALIZED") == "1",
			'a seeded tree configures with the compiler the probe found: $seededCompiler, probe $probeCompiler');
		expect(!detected(seeded), "a seeded tree runs no compiler detection");
		File.saveContent(mark, "0 0.0.1\n");
		var unseeded = Path.join([root, "unseeded"]);
		expect(configure(unseeded) == 0 && detected(unseeded),
			"a seed that another CMake version recorded is not used");
		FileTree.remove(root);
	}

	/**
		A package that leaves a project (or loses its native code) leaves its published directory behind, which programs put on
		their library path: the next build removes it, and only directories that haxeon-publish.cmake made. A package the
		project still builds natively but that lost its CMake project keeps its directory, without the libraries it published.
	**/
	static function testNativePackagePrune():Void {
		if (!cmakeAvailable())
			return;
		var root = Path.normalize(temporaryDirectory("native-prune")),
			app = Path.join([root, "app"]),
			lost = Path.join([root, "lost"]),
			publish = checkoutScript("haxeon-publish.cmake"),
			built = Path.join([root, "built"]);
		writePackage(app,
			'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"dependencies":{"lost":{"path":"../lost"}}}',
			["src/Main.hx"]);
		// Had a CMake project; now builds its native code from sources, so this plan writes its directory but publishes nothing.
		writePackage(lost,
			'{"version":1,"package":{"name":"lost"},"sourceRoots":["src"],"native":{"sources":["native/lost.c"]}}',
			["src/Lost.hx", "native/lost.c"]);
		var project = ProjectDiscovery.discover(Path.join([app, "haxeon.toml"])),
			environment = new BuildEnvironment(project.root, Path.join([project.root, "build"])),
			layout = new TargetLayout(environment),
			context = new LoweringContext(environment, {
				project: project,
				output: layout.hashLinkModulePath("main"),
				compilerHome: sdk(),
				nativeCache: Path.join([root, "cache"])
			}),
			plan = BuildPlanner.project(project, BuildIntent.Build, environment.target, NativeArtifactDemand.Shared);
		function prune():Array<ExecutionAction>
			return [
				for (action in PlanLowerer.lower(plan, context).actions)
					if (StringTools.startsWith(action.id.key(), "native-prune:")) action
			];
		expect(prune().length == 0, "a project that never published native libraries prunes nothing");
		// What earlier builds published, when the project still had these native packages.
		ensureDirectory(built);
		File.saveContent(Path.join([built, "library.dll"]), "library");
		for (name in ["app", "kept", "lost"])
			expect(ProcessRunner.run("cmake", ["-DFROM=" + built, "-DTO=" + layout.packageRoot(name), "-P", publish],
				root,
				new Map()) == 0, 'the package $name publishes');
		// A file of the package's own, not published (an FFI library): it stays.
		File.saveContent(Path.join([layout.packageRoot("lost"), "liblost-ffi.dll"]), "ffi");
		var foreign = layout.packageRoot("foreign");
		ensureDirectory(foreign);
		File.saveContent(Path.join([foreign, "notes.txt"]), "not made by haxeon-publish.cmake");
		var target = environment.target.toString(),
			publishing = ExecutionAction.create(new ActionId('native-cmake-publish:kept:$target'), [], [], [],
				"publish kept",
				Process("cmake", [], root, new Map()), new ActionFlags());
		var direct = NativeCMakeProvider.pruneAction(context, ["kept" => true, "lost" => true], [publishing]);
		expect(direct != null && direct.description.indexOf(layout.packageRoot("app")) >= 0
			&& direct.description.indexOf(layout.packageRoot("kept")) < 0
			&& direct.description.indexOf(foreign) < 0,
			"only directories of packages the plan does not write are pruned");
		expect(direct != null
			&& direct.description.indexOf("no longer published to " + layout.packageRoot("lost")) >= 0,
			"a package the plan writes but no longer publishes loses its published libraries");
		// An action that writes into such a directory runs after the prune: what it builds may have a published name.
		var writer = ExecutionAction.create(new ActionId("write-lost"), [], [], [Path.join([
			layout.packageRoot("lost"),
			"lost.hdll"
		])],
			"build lost", Process("cmake", [], root, new Map()), new ActionFlags()),
			listed = [publishing, writer];
		NativeCMakeProvider.pruneAction(context, ["kept" => true, "lost" => true], listed);
		expect([for (dependency in listed[1].dependencies) dependency.key()].indexOf('native-prune:$target') >= 0
			&& listed[0].dependencies.length == 0,
			"actions that write into an unpublished directory wait for the prune");
		var writers = [
			for (action in PlanLowerer.lower(plan, context).actions)
				if ([for (output in action.outputs) if (output.indexOf(layout.packageRoot("lost")) == 0) output].length
				> 0) action
		];
		expect(writers.length > 0 && [
			for (action in writers)
				if ([for (dependency in action.dependencies) dependency.key()].indexOf('native-prune:$target') < 0)
				action
		].length == 0, "the plan builds the package's native code after the prune");
		var actions = prune();
		expect(actions.length == 1, "the build plan removes the directories of packages that left");
		// The checkout's script, the one under test, rather than the SDK's copy the action names.
		var action = switch actions[0].action {
			case Process(command, arguments, cwd, variables):
				ExecutionAction.create(actions[0].id, [], [], [], actions[0].description, Process(command, [
					for (argument in arguments)
						StringTools.endsWith(argument, "haxeon-publish.cmake") ? publish : argument
				], cwd, variables), new ActionFlags().delegated());
			case Compiler(_, _, _, _, _): throw "the prune step is a process";
		}
		expect(new Executor(environment, 1, _ -> {}).execute(new ExecutionPlan([action])).exitCode == 0,
			"the prune step succeeds");
		expect(!FileSystem.exists(layout.packageRoot("app")) && !FileSystem.exists(layout.packageRoot("kept"))
			&& FileSystem.exists(Path.join([foreign, "notes.txt"])),
			"published directories of packages the project no longer builds are gone, other directories stay");
		var lostRoot = layout.packageRoot("lost");
		expect(!FileSystem.exists(Path.join([lostRoot, "library.dll"]))
			&& !FileSystem.exists(Path.join([lostRoot, ".haxeon-published"]))
			&& FileSystem.exists(Path.join([lostRoot, "liblost-ffi.dll"])),
			"a package that lost its CMake project loses the libraries it published and their record, nothing else");
		expect(prune().length == 0, "the next build has nothing to prune");
		FileTree.remove(root);
	}

	/**
		A tree configures once the trees it builds on are configured, while they still build; its build waits for theirs. The
		plan merges the actions several packages lower (the toolchain probe) into one, and refuses ones that differ.
	**/
	static function testNativeConfigureOrderingAndDedupe():Void {
		var root = Path.normalize(temporaryDirectory("native-ordering")),
			app = Path.join([root, "app"]),
			lib = Path.join([root, "lib"]);
		writePackage(lib,
			'{"version":1,"package":{"name":"lib"},"sourceRoots":["src"],"native":{"cmake":{"source":"native","target":"lib_native"}}}',
			["native/CMakeLists.txt"]);
		writePackage(app,
			'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"dependencies":{"lib":{"path":"../lib"}},'
			+ '"native":{"cmake":{"source":"native","target":"app_native"}}}',
			["src/Main.hx", "native/CMakeLists.txt"]);
		var project = ProjectDiscovery.discover(Path.join([app, "haxeon.toml"])),
			environment = new BuildEnvironment(project.root, Path.join([project.root, "build"])),
			context = new LoweringContext(environment, {
				project: project,
				output: new TargetLayout(environment).hashLinkModulePath("main"),
				compilerHome: sdk(),
				nativeCache: Path.join([root, "cache"])
			}),
			plan = BuildPlanner.project(project, BuildIntent.Build, environment.target, NativeArtifactDemand.Shared),
			execution = PlanLowerer.lower(plan, context);
		function find(prefix:String):ExecutionAction {
			for (action in execution.actions)
				if (StringTools.startsWith(action.id.key(), prefix))
					return action;
			throw 'no action $prefix in ${[for (action in execution.actions) action.id.key()].join(", ")}';
		}
		function dependsOn(action:ExecutionAction, dependency:ExecutionAction):Bool
			return [for (id in action.dependencies) id.key()].indexOf(dependency.id.key()) >= 0;
		var appConfigure = find("native-cmake-configure:app:"),
			libConfigure = find("native-cmake-configure:lib:"),
			appBuild = find("native-cmake-build:app:"),
			libBuild = find("native-cmake-build:lib:");
		expect(dependsOn(appConfigure, libConfigure) && !dependsOn(appConfigure, libBuild),
			"a tree configures once the trees it builds on are configured, not built");
		expect(dependsOn(appBuild, appConfigure) && dependsOn(appBuild, libBuild),
			"a tree builds after its configure and the builds of the trees it builds on");
		var keys = [for (action in execution.actions) action.id.key()], unique = new Map<String, Bool>();
		for (key in keys)
			unique.set(key, true);
		expect([for (key in unique.keys()) key].length == keys.length, "the plan holds every action once");
		var probes = [for (action in execution.actions) if (StringTools.startsWith(action.id.key(),
			"native-cmake-toolchain:")) action];
		// Shared MSVC trees with Ninja have a probe; elsewhere there is none.
		var probed = Sys.systemName() == "Windows" && build.native.MsvcEnvironment.ensure(build.Target.TargetArch.X64)
			&& ProcessRunner.capture(NativeCMakeProvider.ninjaExecutable(sdk()), ["--version"]).status == 0;
		expect(probes.length == (probed ? 1 : 0),
			'every package lowers the toolchain probe; the plan keeps one: ${probes.length}');
		if (probes.length == 1)
			expect(dependsOn(appConfigure, probes[0]) && dependsOn(libConfigure, probes[0]),
				"each tree's configure waits for the one probe");

		var first = ExecutionAction.create(new ActionId("merged"), [new ActionId("one")], ["first-input"], ["out"],
			"merged",
			Process("cmake", ["-P", "step.cmake"], root, new Map()), new ActionFlags().delegated()),
			second = ExecutionAction.create(new ActionId("merged"), [new ActionId("two")], ["second-input"], ["out"],
				"merged",
				Process("cmake", ["-P", "step.cmake"], root, new Map()), new ActionFlags().delegated()),
			merged = ActionMerge.dedupe([first, second]);
		expect(merged.length == 1 && merged[0].dependencies.length == 2 && merged[0].inputs.length == 2
			&& merged[0].alwaysRun,
			"actions with one identity merge their dependencies and inputs and keep their flags");
		expectThrows(() -> ActionMerge.dedupe([
			first,
			ExecutionAction.create(new ActionId("merged"), [], [], ["out"], "merged",
				Process("cmake", ["-P", "step.cmake"], root, new Map()),
				new ActionFlags().delegated().underSharedLock())
		]), "actions with one identity and different scheduling flags are a conflict");
		expectThrows(() -> ActionMerge.dedupe([
			first,
			ExecutionAction.create(new ActionId("merged"), [], [], ["out"], "merged",
				Process("cmake", ["-P", "other.cmake"], root, new Map()), new ActionFlags().delegated())
		]), "actions with one identity and different commands are a conflict");
		FileTree.remove(root);
	}

	/** The checkout's copy of a script in `cmake/`, the one under test, rather than an SDK's copy of it. */
	static function checkoutScript(name:String):String {
		var checkout = Path.join([Sys.getCwd(), "cmake", name]);
		return FileSystem.exists(checkout) ? checkout : Path.join([build.Sdk.cmakeDirectory(sdk()), name]);
	}

	static function cmakeAvailable():Bool
		return ProcessRunner.capture("cmake", ["--version"]).status == 0;

	/** CMake's `CMAKE_VERSION`, as `cmake --version` reports it. */
	static function cmakeVersion():String {
		var pattern = new EReg("version ([0-9][^ \t\r\n]*)", "");
		return pattern.match(ProcessRunner.capture("cmake", ["--version"]).output) ? pattern.matched(1) : "";
	}

	/** Milliseconds since the epoch, `offsetSeconds` from now, as the executor hands them to haxeon-locked.cmake. */
	static function millisecondsFromNow(offsetSeconds:Float):String {
		var now = Sys.time() + offsetSeconds, seconds = Math.ffloor(now);
		return Std.string(Std.int(seconds)) + StringTools.lpad(Std.string(Std.int((now - seconds) * 1000.0)), "0", 3);
	}

	static function testArtifactCache():Void {
		var cache = temporaryDirectory("artifact-cache-store"),
			firstRoot = temporaryDirectory("artifact-cache-first"),
			secondRoot = temporaryDirectory("artifact-cache-second"),
			firstSource = Path.join([firstRoot, "source.txt"]),
			firstOutput = Path.join([firstRoot, "output.txt"]),
			secondSource = Path.join([secondRoot, "source.txt"]),
			secondOutput = Path.join([secondRoot, "output.txt"]);
		File.saveContent(firstSource, "same input\n");
		File.saveContent(secondSource, "same input\n");
		if (Sys.systemName() != "Windows" && Sys.command("chmod", ["751", firstSource]) != 0)
			throw "Could not prepare executable artifact-cache fixture";
		Sys.putEnv("HAXEON_ARTIFACT_CACHE", cache);
		var firstAction = new ExecutionAction(new ActionId("portable-copy"), [], [firstSource], [firstOutput],
			"portable copy",
			Process("sh", [
				"-c",
				'cp "$firstSource" "$firstOutput"'
			], firstRoot, new Map())),
			secondAction = new ExecutionAction(new ActionId("portable-copy"), [], [secondSource], [secondOutput],
				"portable copy",
				Process("sh", [
					"-c",
					'cp "$secondSource" "$secondOutput"'
				], secondRoot, new Map())),
			firstEnvironment = new BuildEnvironment(firstRoot, Path.join([firstRoot, "build"])),
			secondEnvironment = new BuildEnvironment(secondRoot, Path.join([secondRoot, "build"]));
		var firstResult = new Executor(firstEnvironment, 1, _ -> {}).execute(new ExecutionPlan([firstAction]));
		var secondResult = new Executor(secondEnvironment, 1, _ -> {}).execute(new ExecutionPlan([secondAction]));
		expect(firstResult.exitCode == 0
			&& secondResult.exitCode == 0
			&& secondResult.actions[0].skipped
			&& File.getContent(secondOutput) == "same input\n"
			&& (Sys.systemName() == "Windows" || (FileSystem.stat(secondOutput).mode & 0x40) != 0),
			"portable process artifacts should restore from the global cache with executable permissions");
		FileTree.remove(cache);
		FileTree.remove(firstRoot);
		FileTree.remove(secondRoot);
	}

	static function testProjectDiscovery():Void {
		var root = temporaryDirectory("discovery"),
			app = Path.join([root, "app"]),
			foo = Path.join([root, "foo"]),
			bar = Path.join([root, "bar"]);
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
		var project = ProjectDiscovery.discover(Path.join([app, "haxeon.toml"]));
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
		expect(project.rootPackage.sources.length == 1 && project.rootPackage.sources[0].indexOf("Main.hx") >= 0,
			"source roots should expand into a deterministic Haxe source manifest");
		var environment = new BuildEnvironment(project.root, Path.join([project.root, "build"])),
			plan = BuildPlanner.project(project, BuildIntent.Build, environment.target, NativeArtifactDemand.Shared),
			execution = PlanLowerer.lower(plan,
				new LoweringContext(environment, {
					project: project,
					output: new TargetLayout(environment).hashLinkModulePath("main"),
					compilerHome: sdk()
				})),
			executionText = execution.toDebugString();
		expect(plan.toExplainString().indexOf("reason: requested output") >= 0
			&& plan.toExplainString().indexOf("detail library: foo") >= 0,
			"plan explanations should identify requested outputs and provider details");
		expect(executionText.indexOf("kind: process") >= 0
			&& executionText.indexOf("kind: compiler") >= 0
			&& executionText.indexOf("outputs:") >= 0,
			"execution plans should expose action kinds and outputs");
		expect(plan.toDebugString().indexOf("foo:NativeSharedLibrary") >= 0,
			"the package build plan should require its shared native library");
		expect(plan.toDebugString().indexOf("foo:NativeStaticLibrary") < 0,
			"the package build plan should not create an unrequested native archive");
		expect(executionText.indexOf("Compile C") >= 0
			&& executionText.indexOf("Archive foo") < 0
			&& executionText.indexOf("Link shared library foo") >= 0
			&& executionText.indexOf("Compile Haxe package") >= 0,
			"native sources, the requested shared library, and Haxe compilation should lower to concrete actions");
		// The compiler reads only FFI interfaces and compilation units, so it does not wait for native package actions.
		var compileAction = compilerAction(execution);
		expect(compileAction != null && [
			for (dep in Needed.present(compileAction, "compileAction").dependencies)
				if (StringTools.startsWith(dep.key(), "native-")) dep
		].length == 0,
			"the Haxe compiler request must not wait for native package actions");
		var hasDescriptorBinary = false, hasDescriptorJson = false;
		for (output in Needed.present(compileAction, "compileAction").outputs) {
			hasDescriptorBinary = hasDescriptorBinary || StringTools.endsWith(output, ".descriptors");
			hasDescriptorJson = hasDescriptorJson || StringTools.endsWith(output, ".descriptors.json");
		}
		expect(hasDescriptorBinary && hasDescriptorJson,
			"project module builds must track both descriptor sidecar outputs");
		expect(execution.actions.length > 1, "the native package actions are still part of the plan");
		// ... but whatever runs the module waits for everything built for it, the native libraries it loads included.
		if (Sys.systemName() != "Windows") {
			var member = new LoweredWorkspaceProject("app", project,
				new TargetLayout(environment).hashLinkModulePath("main"),
				[for (action in execution.actions) action.id]),
				tests = WorkspaceBuild.withTests(new LoweredWorkspace(environment, execution, [member],
					execution.actions.length, new Map()), sdk()),
				testAction = [
					for (action in tests.actions)
						if (StringTools.startsWith(action.id.key(), "test:")) action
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
			wasmDiagnostic = Std.string(error);
		}
		expect(wasmDiagnostic != null
			&& wasmDiagnostic.indexOf("foo cannot be built for wasm32") >= 0
			&& wasmDiagnostic.indexOf("no wasm32 provider is available") >= 0,
			"unsupported native Wasm combinations should fail with a planning diagnostic");

		var staticPlan = BuildPlanner.project(project, BuildIntent.Build, environment.target,
			NativeArtifactDemand.Static),
			staticPlanText = staticPlan.toDebugString();
		expect(staticPlanText.indexOf("foo:NativeStaticLibrary") >= 0
			&& staticPlanText.indexOf("foo:NativeSharedLibrary") < 0,
			"an explicit static native demand should create only the archive");

		var missing = Path.join([root, "missing-app"]);
		writePackage(missing,
			'{"version":1,"package":{"name":"missing-app"},"entry":"Main","dependencies":{"foo":{"path":"../absent"}}}',
			["src/Main.hx"]);
		expectThrows(() -> ProjectDiscovery.discover(Path.join([missing, "haxeon.toml"])),
			"missing dependency paths should be reported");

		var duplicate = Path.join([root, "duplicate"]),
			first = Path.join([root, "first-shared"]),
			second = Path.join([root, "second-shared"]),
			nested = Path.join([duplicate, "foo"]);
		writePackage(duplicate,
			'{"version":1,"package":{"name":"duplicate"},"dependencies":{"foo":{"path":"foo"},"shared":{"path":"../first-shared"}}}',
			[]);
		writePackage(nested,
			'{"version":1,"package":{"name":"foo"},"dependencies":{"shared":{"path":"../../second-shared"}}}', []);
		writePackage(first, '{"version":1,"package":{"name":"shared"}}', []);
		writePackage(second, '{"version":1,"package":{"name":"shared"}}', []);
		expectThrows(() -> ProjectDiscovery.discover(Path.join([duplicate, "haxeon.toml"])),
			"duplicate package names should be reported");

		var cycle = Path.join([root, "cycle"]),
			child = Path.join([cycle, "child"]);
		writePackage(cycle, '{"version":1,"package":{"name":"cycle"},"dependencies":{"child":{"path":"child"}}}', []);
		writePackage(child, '{"version":1,"package":{"name":"child"},"dependencies":{"cycle":{"path":".."}}}', []);
		expectThrows(() -> ProjectDiscovery.discover(Path.join([cycle, "haxeon.toml"])),
			"path dependency cycles should be reported");
		FileTree.remove(root);
	}

	/** A package with shaders, and one that reads it, take no unit: their generated modules are the project's. */
	static function testShaderPackagesCompileWithTheProject():Void {
		var root = temporaryDirectory("cu-shaders"),
			plain = Path.join([root, "plain"]),
			drawn = Path.join([root, "drawn"]),
			scene = Path.join([root, "scene"]),
			app = Path.join([root, "app"]);
		writePackage(plain, '{"version":1,"package":{"name":"plain"},"sourceRoots":["src"]}', ["src/Plain.hx"]);
		writePackage(drawn, '{"version":1,"package":{"name":"drawn"},"sourceRoots":["src"]}',
			["src/Drawn.hx", "src/shaders/Quad.glsl"]);
		writePackage(scene,
			'{"version":1,"package":{"name":"scene"},"sourceRoots":["src"],"dependencies":{"drawn":{"path":"../drawn"}}}',
			["src/Scene.hx"]);
		writePackage(app,
			'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"dependencies":{"plain":{"path":"../plain"},"scene":{"path":"../scene"}}}',
			["src/Main.hx"]);
		var project = ProjectDiscovery.discover(Path.join([app, "haxeon.toml"])),
			environment = new BuildEnvironment(project.root, Path.join([project.root, "build"])),
			plan = BuildPlanner.project(project, BuildIntent.Build, environment.target, NativeArtifactDemand.Shared),
			units = [for (a in plan.artifacts) if (a.id.kind == ArtifactKind.CompilationUnit) a.id.packageId];
		expect(units.join(",") == "plain", 'only plain should compile as a unit, got ${units.join(",")}');
		FileTree.remove(root);
	}

	/** A unit is lowered after the units it reads, whatever their names: the plan keeps its artifacts in key order. */
	static function testCompilationUnitsAfterTheirDependencies():Void {
		var root = temporaryDirectory("cu-order"),
			zeta = Path.join([root, "zeta"]),
			alpha = Path.join([root, "alpha"]),
			app = Path.join([root, "app"]);
		writePackage(zeta, '{"version":1,"package":{"name":"zeta"},"sourceRoots":["src"]}', ["src/Zeta.hx"]);
		writePackage(alpha,
			'{"version":1,"package":{"name":"alpha"},"sourceRoots":["src"],"dependencies":{"zeta":{"path":"../zeta"}}}',
			["src/Alpha.hx"]);
		writePackage(app,
			'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"dependencies":{"alpha":{"path":"../alpha"}}}',
			["src/Main.hx"]);
		var project = ProjectDiscovery.discover(Path.join([app, "haxeon.toml"])),
			environment = new BuildEnvironment(project.root, Path.join([project.root, "build"])),
			plan = BuildPlanner.project(project, BuildIntent.Build, environment.target, NativeArtifactDemand.Shared),
			execution = PlanLowerer.lower(plan, new LoweringContext(environment, {
				project: project,
				output: new TargetLayout(environment).hashLinkModulePath("app"),
				compilerHome: sdk(),
				unitCache: Path.join([root, "unit-cache"])
			}));
		function findUnit(name:String):Null<ExecutionAction> {
			for (a in execution.actions)
				if (StringTools.startsWith(a.id.key(), 'compile-unit:$name:'))
					return a;
			return null;
		}
		var zetaAct = Needed.present(findUnit("zeta"), "zeta unit action"),
			alphaAct = Needed.present(findUnit("alpha"), "alpha unit action");
		expect([for (id in alphaAct.dependencies) id.key()].indexOf(zetaAct.id.key()) >= 0,
			"alpha's unit must depend on zeta's, which sorts after it");
		FileTree.remove(root);
	}

	static function testCompilationUnitDagActions():Void {
		var root = temporaryDirectory("cu-dag"),
			core = Path.join([root, "core"]),
			left = Path.join([root, "left"]),
			right = Path.join([root, "right"]),
			app = Path.join([root, "app"]),
			appTwo = Path.join([root, "app2"]);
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

		var project = ProjectDiscovery.discover(Path.join([app, "haxeon.toml"])),
			environment = new BuildEnvironment(project.root, Path.join([project.root, "build"])),
			plan = BuildPlanner.project(project, BuildIntent.Build, environment.target, NativeArtifactDemand.Shared);

		var unitArtifacts = [for (a in plan.artifacts) if (a.id.kind == ArtifactKind.CompilationUnit) a];
		expect([for (a in unitArtifacts) a.id.packageId].join(",") == "core,left,right",
			'expected CompilationUnit artifacts in topological order core,left,right, got ${[for (a in unitArtifacts) a.id.packageId].join(",")}');

		var unitCacheDir = Path.join([root, "unit-cache"]),
			execution = PlanLowerer.lower(plan, new LoweringContext(environment, {
				project: project,
				output: new TargetLayout(environment).hashLinkModulePath("app"),
				compilerHome: sdk(),
				unitCache: unitCacheDir
			}));
		function findUnit(name:String):Null<ExecutionAction> {
			for (a in execution.actions)
				if (StringTools.startsWith(a.id.key(), 'compile-unit:$name:'))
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
			&& [for (a in leftArgs) if (StringTools.startsWith(a, "--unit-stamp=")) a].length == 1,
			'unit action must invoke --compile-unit=left, --unit-cache=$unitCacheDir, and --unit-stamp=...');

		var projectArgs = switch projectAct.action {
			case Compiler(_, args, _, _, _): args;
			case _: [];
		};
		var projectUnitInputs = [for (a in projectArgs) if (StringTools.startsWith(a, "--unit-input=")) a];
		expect(projectUnitInputs.length == 3,
			'root project compile action must receive 3 --unit-input= stamps (core,left,right), got ${projectUnitInputs.join(", ")}');

		// Verify --unit-cache=off skips lowering CompilationUnit actions.
		var offExecution = PlanLowerer.lower(plan, new LoweringContext(environment, {
			project: project,
			output: new TargetLayout(environment).hashLinkModulePath("app"),
			compilerHome: sdk(),
			unitCache: "off"
		}));
		var offUnits = [for (a in offExecution.actions) if (StringTools.startsWith(a.id.key(), "compile-unit:")) a];
		expect(offUnits.length == 0, "--unit-cache=off must not lower CompilationUnit actions");

		// Verify WorkspaceBuild.lower deduplicates shared library unit compilations (core) across projects.
		var wsPath = Path.join([root, "workspace.json"]);
		File.saveContent(wsPath, Json.stringify({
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
				if (StringTools.startsWith(a.id.key(), "compile-unit:core:")) a
		];
		expect(coreWsUnits.length == 1,
			'WorkspaceBuild.lower must deduplicate shared core CompilationUnit action (got ${coreWsUnits.length})');
		FileTree.remove(root);
	}

	/**
	 * Two workspace projects that traverse a shared library's dependencies in opposite DFS orders must still emit identical
	 * canonical `compile-unit` commands so `WorkspaceBuild.lower` merges them without conflict.
	 */
	static function testWorkspaceUnitCanonicalOrdering():Void {
		var root = temporaryDirectory("workspace-unit-order");
		writePackage(Path.join([root, "gpu"]), '{"version":1,"package":{"name":"gpu"}}', ["src/Gpu.hx"]);
		writePackage(Path.join([root, "spatial"]), '{"version":1,"package":{"name":"spatial"}}', ["src/Spatial.hx"]);
		writePackage(Path.join([root, "alpha"]),
			'{"version":1,"package":{"name":"alpha"},"dependencies":{"spatial":{"path":"../spatial"}}}',
			["src/Alpha.hx"]);
		writePackage(Path.join([root, "scene"]),
			'{"version":1,"package":{"name":"scene"},"dependencies":{"gpu":{"path":"../gpu"},"spatial":{"path":"../spatial"}}}',
			["src/Scene.hx"]);
		// app1 visits gpu before spatial; app2 visits alpha -> spatial before scene -> gpu.
		writePackage(Path.join([root, "app1"]),
			'{"version":1,"package":{"name":"app1"},"entry":"Main","dependencies":{"gpu":{"path":"../gpu"},"scene":{"path":"../scene"}}}',
			["src/Main.hx"]);
		writePackage(Path.join([root, "app2"]),
			'{"version":1,"package":{"name":"app2"},"entry":"Main","dependencies":{"alpha":{"path":"../alpha"},"scene":{"path":"../scene"}}}',
			["src/Main.hx"]);
		var wsPath = Path.join([root, "order.workspace.toml"]);
		File.saveContent(wsPath,
			'version = 1\nbuildDir = "ws-build"\n[[projects]]\nname = "app1"\npath = "app1/haxeon.toml"\n[[projects]]\nname = "app2"\npath = "app2/haxeon.toml"\n');
		var wsManifest = build.WorkspaceManifest.load(wsPath);
		var lowered = WorkspaceBuild.lower(wsManifest, wsManifest.projects, ProjectDiscovery.discover, sdk(), []);
		var sceneUnits = [
			for (a in lowered.plan.actions)
				if (StringTools.startsWith(a.id.key(), "compile-unit:scene:")) a
		];
		expect(sceneUnits.length == 1,
			'WorkspaceBuild.lower must deduplicate shared scene CompilationUnit despite opposite root DFS orders (got ${sceneUnits.length})');
		var sceneArgs = switch sceneUnits[0].action {
			case Compiler(_, args, _, _, _): args;
			case _: [];
		};
		var gpuIdx = -1, spatialIdx = -1, sceneIdx = -1;
		for (i in 0...sceneArgs.length) {
			if (StringTools.startsWith(sceneArgs[i], "--source-package=gpu="))
				gpuIdx = i;
			else if (StringTools.startsWith(sceneArgs[i], "--source-package=spatial="))
				spatialIdx = i;
			else if (StringTools.startsWith(sceneArgs[i], "--source-package=scene="))
				sceneIdx = i;
		}
		expect(gpuIdx >= 0 && spatialIdx > gpuIdx && sceneIdx > spatialIdx,
			'compile-unit:scene must emit transitive packages in canonical dependency-first order (gpu=$gpuIdx, spatial=$spatialIdx, scene=$sceneIdx)');
		FileTree.remove(root);
	}

	/**
	 * Workspace projects that share a CMake library package or point directly at the same `(source, target)` CMake tree
	 * while carrying different unrelated sibling CMake packages (or depending on another package that points at the same
	 * CMake tree) must emit canonical, self-free `CMAKE_PREFIX_PATH` entries so `WorkspaceBuild.lower` merges their
	 * `native-cmake-configure` and `native-cmake-build` actions cleanly.
	 */
	static function testWorkspaceSharedCMakePrefixPathScope():Void {
		var root = temporaryDirectory("workspace-cmake-prefix-scope");
		writePackage(Path.join([root, "base"]),
			'{"version":1,"package":{"name":"base"},"sourceRoots":["src"],"native":{"cmake":{"source":"native","target":"base_lib","library":"base_lib"}}}',
			["src/Base.hx", "native/CMakeLists.txt"]);
		writePackage(Path.join([root, "common"]),
			'{"version":1,"package":{"name":"common"},"sourceRoots":["src"],"dependencies":{"base":{"path":"../base"}},"native":{"cmake":{"source":"native","target":"common_lib","library":"common_lib"}}}',
			["src/Common.hx", "native/CMakeLists.txt"]);
		writePackage(Path.join([root, "extra1"]),
			'{"version":1,"package":{"name":"extra1"},"sourceRoots":["src"],"native":{"cmake":{"source":"native","target":"extra1_lib","library":"extra1_lib"}}}',
			["src/Extra1.hx", "native/CMakeLists.txt"]);
		writePackage(Path.join([root, "extra2"]),
			'{"version":1,"package":{"name":"extra2"},"sourceRoots":["src"],"native":{"cmake":{"source":"native","target":"extra2_lib","library":"extra2_lib"}}}',
			["src/Extra2.hx", "native/CMakeLists.txt"]);
		ensureDirectory(Path.join([root, "shared-native"]));
		File.saveContent(Path.join([root, "shared-native", "CMakeLists.txt"]),
			"cmake_minimum_required(VERSION 3.21)\n");
		// app1 and app2 both point at ../shared-native (shared_target) and depend on common -> base,
		// while each also pulls in a different unrelated CMake package (extra1 vs extra2).
		writePackage(Path.join([root, "app1"]),
			'{"version":1,"package":{"name":"app1"},"entry":"Main","sourceRoots":["src"],"dependencies":{"common":{"path":"../common"},"extra1":{"path":"../extra1"}},"native":{"cmake":{"source":"../shared-native","target":"shared_target","libraries":["shared_target"]}}}',
			["src/Main.hx"]);
		writePackage(Path.join([root, "app2"]),
			'{"version":1,"package":{"name":"app2"},"entry":"Main","sourceRoots":["src"],"dependencies":{"common":{"path":"../common"},"extra2":{"path":"../extra2"}},"native":{"cmake":{"source":"../shared-native","target":"shared_target","libraries":["shared_target"]}}}',
			["src/Main.hx"]);
		// daemon and integration both point at daemon/native (daemon_target), and integration depends on daemon + extra1.
		writePackage(Path.join([root, "daemon"]),
			'{"version":1,"package":{"name":"daemon"},"sourceRoots":["src"],"dependencies":{"base":{"path":"../base"}},"native":{"cmake":{"source":"native","target":"daemon_target","libraries":["daemon_target"]}}}',
			["src/Daemon.hx", "native/CMakeLists.txt"]);
		writePackage(Path.join([root, "integration"]),
			'{"version":1,"package":{"name":"integration"},"entry":"Main","sourceRoots":["src"],"dependencies":{"daemon":{"path":"../daemon"},"extra1":{"path":"../extra1"}},"native":{"cmake":{"source":"../daemon/native","target":"daemon_target","libraries":["daemon_target"]}}}',
			["src/Main.hx"]);

		var wsPath = Path.join([root, "cmake.workspace.toml"]);
		File.saveContent(wsPath,
			'version = 1\nbuildDir = "ws-build"\n'
			+ '[[projects]]\nname = "app1"\npath = "app1/haxeon.toml"\n'
			+ '[[projects]]\nname = "app2"\npath = "app2/haxeon.toml"\n'
			+ '[[projects]]\nname = "integration"\npath = "integration/haxeon.toml"\n');
		var wsManifest = build.WorkspaceManifest.load(wsPath),
			lowered = WorkspaceBuild.lower(wsManifest, wsManifest.projects, ProjectDiscovery.discover, sdk(), []);

		function findConfigure(identity:String):ExecutionAction {
			var matches = [
				for (a in lowered.plan.actions)
					if (StringTools.startsWith(a.id.key(), 'native-cmake-configure:$identity:')) a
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
				if (StringTools.startsWith(arg, "-DCMAKE_PREFIX_PATH="))
					return arg.substr("-DCMAKE_PREFIX_PATH=".length);
			return "";
		}

		// common_lib depends on base only, unaffected by app1's extra1 or app2's extra2.
		var commonCfg = findConfigure("common-native--common_lib"),
			commonPrefix = prefixPath(commonCfg);
		expect(commonPrefix.indexOf("base-native--base_lib") >= 0
			&& commonPrefix.indexOf("extra1") < 0 && commonPrefix.indexOf("extra2") < 0,
			'common_lib CMAKE_PREFIX_PATH must contain base_lib only, got "$commonPrefix"');

		// shared-native--shared_target is shared by app1 and app2: keeps their common transitive deps (base, common)
		// in canonical sorted order and excludes unrelated sibling deps (extra1, extra2).
		var sharedCfg = findConfigure("shared-native--shared_target"),
			sharedPrefix = prefixPath(sharedCfg),
			basePos = sharedPrefix.indexOf("base-native--base_lib"),
			commonPos = sharedPrefix.indexOf("common-native--common_lib");
		expect(basePos >= 0 && commonPos > basePos
			&& sharedPrefix.indexOf("extra1") < 0 && sharedPrefix.indexOf("extra2") < 0,
			'shared_target CMAKE_PREFIX_PATH must have sorted common deps only, got "$sharedPrefix"');

		// daemon-native--daemon_target is shared by daemon and integration (which depends on daemon):
		// must have base_lib only, no extra1, and no self-dependency.
		var daemonCfg = findConfigure("daemon-native--daemon_target"),
			daemonPrefix = prefixPath(daemonCfg),
			daemonDeps = [for (dep in daemonCfg.dependencies) dep.key()];
		expect(daemonPrefix.indexOf("base-native--base_lib") >= 0
			&& daemonPrefix.indexOf("extra1") < 0
			&& daemonPrefix.indexOf("daemon-native--daemon_target") < 0,
			'daemon_target CMAKE_PREFIX_PATH must contain base_lib only without self, got "$daemonPrefix"');
		expect(daemonDeps.indexOf(daemonCfg.id.key()) < 0,
			'daemon_target configure must not depend on itself: ${daemonDeps.join(", ")}');

		// Single-project lowering of integration alone (sharedNative: true without WorkspaceBuild) must also succeed
		// cleanly without self-dependency or ActionMerge conflict.
		var integrationProject = ProjectDiscovery.discover(Path.join([root, "integration", "haxeon.toml"])),
			singleEnv = new BuildEnvironment(root, Path.join([root, "ws-build-single"])),
			singlePlan = BuildPlanner.project(integrationProject, BuildIntent.Build, singleEnv.target,
				NativeArtifactDemand.Shared),
			singleLowered = PlanLowerer.lower(singlePlan, new LoweringContext(singleEnv, {
				project: integrationProject,
				output: Path.join([integrationProject.buildDirectory, "host", "main.hl"]),
				compilerHome: sdk(),
				sharedNative: true
			})),
			singleDaemon = [
				for (a in singleLowered.actions)
					if (StringTools.startsWith(a.id.key(), "native-cmake-configure:daemon-native--daemon_target:")) a
			];
		expect(singleDaemon.length == 1
			&& [for (dep in singleDaemon[0].dependencies) dep.key()].indexOf(singleDaemon[0].id.key()) < 0,
			"single-project sharedNative lowering must deduplicate intra-project shared CMake tree without self-dependency");

		FileTree.remove(root);
	}

	static function testWorkspaceManifestToml():Void {
		var root = temporaryDirectory("workspace-toml");
		writePackage(Path.join([root, "kit/tests"]), '{"version":1,"package":{"name":"kit-tests"},"entry":"Main"}',
			["src/Main.hx"]);
		writePackage(Path.join([root, "sim/tests"]), '{"version":1,"package":{"name":"sim-tests"},"entry":"Main"}',
			["src/Main.hx"]);

		var tomlPath = Path.join([root, "demo.workspace.toml"]),
			jsonPath = Path.join([root, "demo.workspace.json"]);
		var jsonContent = Json.stringify({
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
		File.saveContent(jsonPath, jsonContent);
		var migratedToml = build.WorkspaceManifest.migrateToToml(jsonPath, jsonContent);
		expect(migratedToml.indexOf("version = 1\nbuildDir = \"out/ws\"\n") >= 0
			&& migratedToml.indexOf("[format]\nindent = \"spaces\"\nindentWidth = 2\nlineWidth = 100\n") >= 0
			&& migratedToml.indexOf("[layering]\nlayers = [\n  [\"kit-tests\"],\n  [\"sim-tests\"],\n]\napplicationOnly = [\"sim-tests\"]\n")
			>= 0
			&& migratedToml.indexOf("[[projects]]\npath = \"kit/tests/haxeon.toml\"\nname = \"kit\"\ntags = [\"fast\", \"core\"]\ncache = false\ninputs = [\"../fixtures\"]\nshards = 3\n")
			>= 0
			&& migratedToml.indexOf("[[projects]]\npath = \"sim/tests/haxeon.toml\"\n") >= 0,
			'migrated workspace TOML must preserve schema in idiomatic TOML:\n$migratedToml');
		File.saveContent(tomlPath, migratedToml);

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
			&& fromToml.projects[0].testInputs[0] == Path.normalize(Path.join([root, "kit/fixtures"]))
			&& fromToml.projects[1].name == "sim/tests" && fromToml.projects[1].cacheTests
			&& fromToml.projects[1].shards == 1,
			"TOML workspace project fields and defaults must parse accurately");

		// Error cases on .workspace.toml.
		function expectWorkspaceError(name:String, content:String, expected:String):Void {
			var badPath = Path.join([root, '$name.workspace.toml']);
			File.saveContent(badPath, content);
			var message:Null<String> = null;
			try {
				build.WorkspaceManifest.load(badPath);
			} catch (error:compiler.core.InternalError) {
				message = error.message;
			}
			expect(message != null && message.indexOf(expected) >= 0,
				'workspace error "$name": expected "$expected", got $message');
			FileSystem.deleteFile(badPath);
		}
		expectWorkspaceError("syntax", "version = [1\n", "Invalid workspace file");
		expectWorkspaceError("version-missing", '[[projects]]\npath = "kit/tests/haxeon.toml"\n',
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
		expect(build.WorkspaceManifest.find(root) == Path.normalize(tomlPath),
			"WorkspaceManifest.find must prefer *.workspace.toml over *.workspace.json");
		FileSystem.deleteFile(tomlPath);
		expect(build.WorkspaceManifest.find(root) == Path.normalize(jsonPath),
			"WorkspaceManifest.find must fall back to *.workspace.json");
		File.saveContent(tomlPath, migratedToml);
		var secondToml = Path.join([root, "other.workspace.toml"]);
		File.saveContent(secondToml, migratedToml);
		var ambiguousError:Null<String> = null;
		try {
			build.WorkspaceManifest.find(root);
		} catch (error:compiler.core.UsageError) {
			ambiguousError = error.message;
		}
		expect(ambiguousError != null && ambiguousError.indexOf("Multiple workspace files") >= 0,
			'multiple *.workspace.toml files must be a usage error, got $ambiguousError');
		FileSystem.deleteFile(secondToml);

		// ProjectFormat prefers *.workspace.toml over *.workspace.json in the same directory.
		File.saveContent(jsonPath,
			'{"version":1,"projects":[{"path":"kit/tests/haxeon.toml"}],"format":{"indent":"tabs","indentWidth":4,"lineWidth":120}}\n');
		var formatterConfig = new compiler.formatter.ProjectFormat().forFile(Path.join([root, "Loose.hx"]));
		expect(!formatterConfig.useTabs && formatterConfig.indentWidth == 2 && formatterConfig.lineWidth == 100,
			"ProjectFormat must prefer *.workspace.toml over *.workspace.json in the same directory");

		// migrateToToml works without requiring member project files to exist on disk.
		var offlineJson = '{"version":1,"projects":[{"path":"missing/haxeon.toml","name":"missing"}]}';
		var offlineToml = build.WorkspaceManifest.migrateToToml("virtual.workspace.json", offlineJson);
		expect(offlineToml.indexOf("[[projects]]\npath = \"missing/haxeon.toml\"\nname = \"missing\"\n") >= 0,
			"WorkspaceManifest.migrateToToml must validate schema without requiring disk paths");

		FileTree.remove(root);
	}

	static function testNativeDependencyScanning():Void {
		var root = temporaryDirectory("native-dependencies"),
			includeDirectory = Path.join([root, "include"]),
			source = Path.join([root, "source.c"]),
			first = Path.join([includeDirectory, "first.h"]),
			second = Path.join([includeDirectory, "second.h"]);
		ensureDirectory(includeDirectory);
		File.saveContent(source, '#include "first.h"\nint value(void) { return SECOND; }\n');
		File.saveContent(first, '#include "second.h"\n');
		File.saveContent(second, '#define SECOND 42\n');
		var dependencies = NativeDependencyScanner.dependencies(source, [includeDirectory]);
		expect(dependencies.length == 2 && dependencies[0].indexOf("first.h") >= 0
			&& dependencies[1].indexOf("second.h") >= 0,
			"native dependency scanning should follow recursive local includes");
		FileTree.remove(root);
	}

	static function testFfiProjectIntegration():Void {
		var root = temporaryDirectory("ffi-project"),
			app = Path.join([root, "app"]),
			manifestPath = Path.join([app, "ffi", "fixture.ffi.json"]),
			headerPath = Path.join([app, "headers", "fixture.hpp"]);
		writePackage(app,
			'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"ffi":{"imports":["ffi/fixture.ffi.json"]}}',
			["src/Main.hx"]);
		ensureDirectory(Path.directory(manifestPath));
		ensureDirectory(Path.directory(headerPath));
		File.saveContent(headerPath, "namespace fixture { class Widget { public: void reset() noexcept; }; }\n");
		File.saveContent(manifestPath,
			'{"version":1,"name":"fixture","language":"c++","profile":"direct","header":"../headers/fixture.hpp","std":"c++20","library":"fixture","interface":"Fixture","select":["fixture::Widget::reset"],"projection":true}\n');
		var project = ProjectDiscovery.discover(Path.join([app, "haxeon.toml"]));
		expect(project.rootPackage.ffiImports.length == 1
			&& project.rootPackage.ffiImports[0].config.name == "fixture"
			&& project.rootPackage.ffiImports[0].config.profile == "direct"
			&& project.rootPackage.ffiImports[0].header == FileSystem.fullPath(headerPath),
			"project resolution should load FFI recipes relative to the package");
		expectThrows(() -> FfiImportManifest.parse("/tmp/direct.ffi.json",
			'{"version":1,"name":"direct","language":"c++","profile":"direct","header":"fixture.hpp","library":"fixture","cxxThunks":true}'),
			"direct C++ FFI profiles should reject generated thunks");
		// The compiler home is the checkout's SDK: the FFI import runs its own `haxeon`, in the SDK's bin.
		var environment = new BuildEnvironment(project.root, Path.join([project.root, "build"])),
			plan = BuildPlanner.project(project, BuildIntent.Build, environment.target, NativeArtifactDemand.Shared),
			execution = PlanLowerer.lower(plan,
				new LoweringContext(environment, {
					project: project,
					output: new TargetLayout(environment).hashLinkModulePath("main"),
					compilerHome: sdk()
				})),
			planText = plan.toDebugString(),
			executionText = execution.toDebugString();
		expect(planText.indexOf("app:FfiInterface") >= 0
			&& executionText.indexOf("Import c++ FFI fixture") >= 0
			&& executionText.indexOf("projection.sources") >= 0
			&& executionText.indexOf("Compile Haxe package") >= 0,
			"project FFI recipes should become build artifacts before Haxe compilation");
		FileTree.remove(root);
	}

	/** The one translation of a project into compiler inputs, which the build renders and the language server reads. */
	static function testCompilerInputs():Void {
		var root = temporaryDirectory("compiler-inputs"),
			app = Path.join([root, "app"]),
			lib = Path.join([root, "lib"]);
		writePackage(app,
			'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"defines":["app-flag"],"inline":false,"dependencies":{"lib":{"path":"../lib"}},"ffi":{"imports":["ffi/fixture.ffi.json"]}}',
			["src/Main.hx", "src/Zed.hx", "headers/fixture.hpp"]);
		ensureDirectory(Path.join([app, "ffi"]));
		File.saveContent(Path.join([app, "ffi", "fixture.ffi.json"]),
			'{"version":1,"name":"fixture","language":"c++","profile":"direct","header":"../headers/fixture.hpp","std":"c++20","library":"fixture","interface":"Fixture","select":["fixture::Widget::reset"],"projection":true}\n');
		writePackage(lib,
			'{"version":1,"package":{"name":"lib"},"sourceRoots":["src","examples"],"unscopedSourceRoots":["examples"]}',
			["src/Value.hx", "examples/Example.hx"]);
		var project = ProjectDiscovery.discover(Path.join([app, "haxeon.toml"])),
			hostLayout = new TargetLayout(new BuildEnvironment(project.root, Path.join([project.root, "build"]))),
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
		sorted.sort(Reflect.compare);
		expect(host.sources.length == 4 && host.sources.join(",") == sorted.join(","),
			"the sources are every package's, sorted");
		expect(host.generatedFfi.length == 1
			&& host.generatedFfi[0].interfacePath == hostLayout.ffiInterfacePath("app", "fixture")
			&& host.generatedFfi[0].projectionRoot == hostLayout.ffiProjectionPath("app", "fixture"),
			"an FFI import is read from where the layout generates it");
		expect(host.defines.join(",") == "app-flag" && !host.inlineEnabled,
			"the manifest's defines and inlining carry over");
		var wasm = CompilerInputs.of(project,
			new TargetLayout(new BuildEnvironment(project.root, Path.join([project.root, "build"]), BuildProfile.Debug,
			Target.parse("wasm32")))),
			android = CompilerInputs.of(project,
				new TargetLayout(new BuildEnvironment(project.root, Path.join([project.root, "build"]),
				BuildProfile.Debug,
				Target.parse("android-arm64"))));
		expect(wasm.target == "wasm32" && wasm.generatedFfi[0].interfacePath.indexOf("wasm32") >= 0,
			"a Wasm layout compiles Wasm and reads FFI imports from its own directory");
		expect(android.target == "hl" && android.defines.join(",") == "android,app-flag",
			"an Android build compiles HashLink code with the android define");
		// The CLI builds wasm32 through the structured build, whatever target the manifest names.
		expect(BuildPlanner.project(ProjectDiscovery.discover(Path.join([lib, "haxeon.toml"])), BuildIntent.Build,
			Target.parse("wasm32"), NativeArtifactDemand.Shared)
			.toDebugString()
			.indexOf("lib:WasmModule") >= 0, "a wasm32 build plans a Wasm module");
		// The build passes exactly these to the compiler.
		var environment = new BuildEnvironment(project.root, Path.join([project.root, "build"])),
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
			androidEnvironment = new BuildEnvironment(project.root, Path.join([project.root, "build"]),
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
		expect(!Lambda.exists(androidArguments, argument -> StringTools.startsWith(argument, "--baseline=")),
			"a build compiles against no baseline");
		var baseline = module + ".hcs", edit = androidCompile(baseline);
		expect(compilerArguments(edit).indexOf("--baseline=" + baseline) >= 0 && edit.inputs.indexOf(baseline) >= 0,
			"an edit compiles against the baseline, which is one of its inputs");
		expect(module == ProjectBuild.androidModulePath(project, androidTarget),
			"the CLI and Gradle find the module where the build writes it");
		FileTree.remove(root);
	}

	/**
	 * Offline resolution (the editor's) takes a Git dependency only from the source cache, at the commit the lockfile names: it
	 * neither resolves a ref nor clones.
	 */
	static function testOfflineGitResolution():Void {
		var root = temporaryDirectory("offline-git"),
			repository = Path.join([root, "repository"]),
			app = Path.join([root, "app"]),
			previousCache = Sys.getEnv("HAXEON_SOURCE_CACHE");
		writePackage(repository, '{"version":1,"package":{"name":"dep"},"sourceRoots":["src"]}', ["src/Dep.hx"]);
		var git = (arguments:Array<String>) -> ProcessRunner.capture("git", ["-C", repository].concat(arguments));
		for (command in [
			["init", "-q"],
			["add", "-A"],
			["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "dep"]
		])
			expect(git(command).status == 0, "could not prepare the Git fixture");
		var commit = StringTools.trim(git(["rev-parse", "HEAD"]).output);
		Sys.putEnv("HAXEON_SOURCE_CACHE", Path.join([root, "cache"]));
		try {
			writePackage(app,
				'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"dependencies":{"dep":{"git":"$repository","rev":"$commit"}}}',
				["src/Main.hx"]);
			var manifest = Path.join([app, "haxeon.toml"]);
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
			File.saveContent(ProjectDiscovery.lockfilePath(manifest),
				ProjectDiscovery.resolve(manifest).lockfile.toJson());
			expect(ProjectDiscovery.resolve(manifest, null, true).packages.get("dep") != null,
				"offline resolution follows the lockfile's commit for a ref");
		} catch (error:Dynamic) {
			Sys.putEnv("HAXEON_SOURCE_CACHE", previousCache == null ? "" : previousCache);
			FileTree.remove(root);
			throw error;
		}
		Sys.putEnv("HAXEON_SOURCE_CACHE", previousCache == null ? "" : previousCache);
		FileTree.remove(root);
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
			tools = Path.join([root, "tools"]),
			app = Path.join([root, "app"]);
		// One directory, two packages: its default manifest and a named one beside it.
		writePackage(tools, '{"version":1,"package":{"name":"tools"},"sourceRoots":["src"]}', ["src/Tools.hx"]);
		File.saveContent(Path.join([tools, "haxeon.preview.toml"]),
			'version = 1\nsourceRoots = ["preview"]\n\n[package]\nname = "tools-preview"\n');
		ensureDirectory(Path.join([tools, "preview"]));
		writePackage(app,
			'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"dependencies":{"tools":{"path":"../tools"},"tools-preview":{"path":"../tools/haxeon.preview.toml"}}}',
			["src/Main.hx"]);
		var project = ProjectDiscovery.resolve(Path.join([app, "haxeon.toml"]));
		var preview = project.packages.get("tools-preview"), plain = project.packages.get("tools");
		expect(preview != null
			&& Path.normalize(preview.manifestPath) == Path.normalize(FileSystem.fullPath(Path.join([
				tools,
				"haxeon.preview.toml"
			])))
			&& preview.sourceRoots.length == 1
			&& StringTools.endsWith(Path.normalize(preview.sourceRoots[0]), "/preview"),
			"a path dependency naming a manifest file resolves that manifest");
		expect(plain != null && preview != null
			&& Path.normalize(plain.manifestPath)
			== Path.normalize(FileSystem.fullPath(Path.join([tools, "haxeon.toml"])))
			&& Path.normalize(plain.root) == Path.normalize(preview.root),
			"the directory's default manifest stays a package of its own");
		File.saveContent(Path.join([app, "haxeon.toml"]),
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n\n[dependencies]\ntools-preview = { path = "../tools/missing.toml" }\n');
		expectThrows(() -> ProjectDiscovery.resolve(Path.join([app, "haxeon.toml"])),
			"a path dependency naming a missing manifest file is an error");
		FileTree.remove(root);
	}

	static function testLaunchIdentity():Void {
		var root = temporaryDirectory("launch-identity"),
			command = Path.join([root, "hl"]),
			module = Path.join([root, "main.hl"]),
			libraries = Path.join([root, "native"]);
		ensureDirectory(libraries);
		File.saveContent(command, "vm");
		File.saveContent(module, "module");
		File.saveContent(module + ".build-id", "first-build\n");
		File.saveContent(Path.join([libraries, "libkit.so.1"]), "kit");
		File.saveContent(Path.join([libraries, "notes.txt"]), "notes");
		function identity():String
			return cli.LaunchIdentity.of(command, module, [libraries, Path.join([root, "missing"])]);
		var first = identity();
		expect(identity() == first, "an unchanged launch keeps its identity");
		File.saveContent(Path.join([libraries, "notes.txt"]), "other notes");
		expect(identity() == first, "a file that is not a library does not change the identity");
		File.saveContent(Path.join([libraries, "libkit.so.1"]), "kit rebuilt");
		var library = identity();
		expect(library != first, "a library's content changes the identity");
		File.saveContent(Path.join([libraries, "libextra.dylib"]), "extra");
		var added = identity();
		expect(added != library, "an added library changes the identity");
		File.saveContent(module + ".build-id", "second-build\n");
		var rebuilt = identity();
		expect(rebuilt != added, "a module with another build id changes the identity");
		File.saveContent(command, "another vm");
		expect(identity() != rebuilt, "another executable changes the identity");
		FileTree.remove(root);
	}

	static function testPackageCompatibility():Void {
		var manifest = PackageManifest.parse("/tmp/compatible/haxeon.toml",
			'[package]\nname = "compatible"\n\n[compatibility]\nhaxeon = ">=0.3"\ntargets = ["host"]\nruntimeAbi = "2"\n');
		manifest.compatibility.validate("compatible", Target.detectHost());
		var rejected:Null<String> = null;
		try {
			manifest.compatibility.validate("compatible", Target.parse("wasm32"));
		} catch (error:Dynamic) {
			rejected = Std.string(error);
		}
		expect(rejected != null && rejected.indexOf("does not support target wasm32") >= 0,
			"package compatibility should reject unsupported targets before compilation");
		var badVersion = PackageManifest.parse("/tmp/incompatible/haxeon.toml",
			'[package]\nname = "incompatible"\n\n[compatibility]\nhaxeon = ">=0.4"\n');
		rejected = null;
		try {
			badVersion.compatibility.validate("incompatible", Target.detectHost());
		} catch (error:Dynamic) {
			rejected = Std.string(error);
		}
		expect(rejected != null
			&& rejected.indexOf("requires Haxeon") >= 0,
			"package compatibility should reject incompatible Haxeon versions");
	}

	static function testHaxelibAdapter():Void {
		var root = temporaryDirectory("haxelib"),
			app = Path.join([root, "app"]),
			cache = Path.join([root, "cache"]),
			foo = Path.join([cache, "foo", "1.0.0"]);
		writePackage(app, '{"package":{"name":"app"},"dependencies":{"foo":{"haxelib":"foo","version":"1.0.0"}}}', []);
		ensureDirectory(Path.join([foo, "src"]));
		File.saveContent(Path.join([foo, "haxelib.json"]),
			'{"name":"foo","version":"1.0.0","classPath":"src","dependencies":{}}\n');
		File.saveContent(Path.join([foo, "src", "Foo.hx"]), "class Foo {}\n");
		var project = new PackageResolver(new HaxelibSourceAcquirer(cache)).resolve(Path.join([app, "haxeon.toml"]));
		expect(Needed.present(project.packages.get("foo"), "project.packages.get(\"foo\")").source != null
			&& FileSystem.exists(Path.join([
				foo,
				"haxeon.toml"
			])),
			"Haxelib metadata should be adapted into a cached Haxeon manifest");
		var bad = Path.join([cache, "bad", "1.0.0"]);
		ensureDirectory(bad);
		File.saveContent(Path.join([bad, "haxelib.json"]),
			'{"name":"bad","version":"1.0.0","extraParams":["--macro","bad()"]}\n');
		var badApp = Path.join([root, "bad-app"]);
		writePackage(badApp,
			'{"package":{"name":"bad-app"},"dependencies":{"bad":{"haxelib":"bad","version":"1.0.0"}}}', []);
		expectThrows(() -> new PackageResolver(new HaxelibSourceAcquirer(cache)).resolve(Path.join([
			badApp,
			"haxeon.toml"
		])),
			"unsupported Haxelib compiler parameters should be diagnosed");
		FileTree.remove(root);
	}

	static function testRegistryAdapter():Void {
		var root = temporaryDirectory("registry"),
			app = Path.join([root, "app"]),
			cache = Path.join([root, "cache"]),
			registryDirectory = Path.join([cache, Sha256.encode("local")]),
			foo = Path.join([registryDirectory, "foo", "1.1.0"]),
			checksum = "release-checksum";
		writePackage(app, '{"package":{"name":"app"},"dependencies":{"foo":{"registry":"local","version":"^1.0"}}}',
			[]);
		ensureDirectory(foo);
		File.saveContent(Path.join([foo, "haxeon.toml"]), 'sourceRoots = ["src"]\n\n[package]\nname = "foo"\n');
		ensureDirectory(Path.join([foo, "src"]));
		File.saveContent(Path.join([foo, "src", "Foo.hx"]), "class Foo {}\n");
		File.saveContent(Path.join([foo, ".haxeon-checksum"]), checksum + "\n");
		ensureDirectory(registryDirectory);
		File.saveContent(Path.join([registryDirectory, "index.json"]),
			'{"version":1,"packages":{"foo":{"versions":[{"version":"1.2.0","checksum":"yanked","yanked":true},{"version":"1.1.0","checksum":"$checksum","targets":["host"]},{"version":"0.9.0","checksum":"old"}]}}}\n');
		var resolver = new PackageResolver(new RegistrySourceAcquirer(cache)),
			project = resolver.resolve(Path.join([app, "haxeon.toml"])),
			entry = project.lockfile.get("foo");
		expect(entry != null && entry.resolvedRevision == "1.1.0" && entry.checksum == checksum,
			"registry resolution should select the highest non-yanked SemVer release and lock its checksum");
		var locked = resolver.resolve(Path.join([app, "haxeon.toml"]), project.lockfile, true);
		expect(Needed.present(locked.packages.get("foo"), "locked.packages.get(\"foo\")").source != null,
			"locked registry releases should resolve through the same adapter");
		File.saveContent(Path.join([foo, ".haxeon-checksum"]), "tampered\n");
		expectThrows(() -> resolver.resolve(Path.join([app, "haxeon.toml"])),
			"registry source checksums should be verified on every use");
		FileTree.remove(root);
	}

	/** A dependency written as a bare version range comes from the registry named `haxeon`, in a JSON and in a TOML manifest. */
	static function testDefaultRegistryShorthand():Void {
		var root = temporaryDirectory("registry-shorthand"),
			cache = Path.join([root, "cache"]),
			registryDirectory = Path.join([cache, Sha256.encode("haxeon")]),
			foo = Path.join([registryDirectory, "foo", "1.1.0"]),
			checksum = "release-checksum";
		ensureDirectory(Path.join([foo, "src"]));
		File.saveContent(Path.join([foo, "haxeon.toml"]), 'sourceRoots = ["src"]\n\n[package]\nname = "foo"\n');
		File.saveContent(Path.join([foo, "src", "Foo.hx"]), "class Foo {}\n");
		File.saveContent(Path.join([foo, ".haxeon-checksum"]), checksum + "\n");
		File.saveContent(Path.join([registryDirectory, "index.json"]),
			'{"version":1,"packages":{"foo":{"versions":[{"version":"1.1.0","checksum":"$checksum"}]}}}\n');
		var json = Path.join([root, "json"]), toml = Path.join([root, "toml"]);
		ensureDirectory(Path.join([json, "src"]));
		File.saveContent(Path.join([json, "haxeon.json"]),
			'{"package":{"name":"app"},"dependencies":{"foo":"^1.0"}}\n');
		ensureDirectory(Path.join([toml, "src"]));
		File.saveContent(Path.join([toml, "haxeon.toml"]), '[package]\nname = "app"\n\n[dependencies]\nfoo = "^1.0"\n');
		var resolver = new PackageResolver(new RegistrySourceAcquirer(cache));
		var registrySource = project.sources.PackageSource.Registry("haxeon", "foo", "^1.0");
		for (manifest in [Path.join([json, "haxeon.json"]), Path.join([toml, "haxeon.toml"])]) {
			var entry = resolver.resolve(manifest).lockfile.get("foo");
			expect(entry != null && entry.resolvedRevision == "1.1.0" && entry.checksum == checksum,
				'a bare version range in $manifest should resolve from the haxeon registry');
			expect(entry != null && PackageSourceCodec.equal(entry.source, registrySource),
				'a bare version range in $manifest should lock as a haxeon registry source');
		}
		FileTree.remove(root);
	}

	static function testRegistryPublisher():Void {
		var root = temporaryDirectory("registry-publish"),
			packageRoot = Path.join([root, "package"]),
			registryRoot = Path.join([root, "registry"]);
		writePackage(packageRoot,
			'{"package":{"name":"published"},"sourceRoots":["src"],"compatibility":{"targets":["host"]}}',
			["src/Published.hx"]);
		var checksum = RegistryPublisher.publish(Path.join([packageRoot, "haxeon.toml"]), registryRoot, "published",
			"1.0.0",
			[]),
			destination = Path.join([registryRoot, "published", "1.0.0"]);
		expect(checksum.length == 64 && FileSystem.exists(Path.join([destination, ".haxeon-checksum"])),
			"registry publication should create a checksum-marked immutable release");
		expectThrows(() -> RegistryPublisher.publish(Path.join([packageRoot, "haxeon.toml"]), registryRoot, "published",
			"1.0.0", []),
			"registry publication should reject replacing an existing version");
		FileTree.remove(root);
	}

	/**
	 * A checkout's haxeon registry: live entries resolve from the package's directory under their registry name, with path
	 * dependencies between them as registry dependencies, as publishing writes them; a lockfile entry in range is kept as it is.
	 */
	static function testLiveRegistry():Void {
		var root = temporaryDirectory("live-registry"),
			registry = Path.join([root, "sdk", "registry"]),
			foo = Path.join([root, "packages", "foo"]),
			bar = Path.join([root, "packages", "bar"]),
			app = Path.join([root, "app"]);
		writePackage(foo,
			'{"package":{"name":"repo-foo"},"dependencies":{"repo-bar":{"path":"../bar"}},'
			+ '"publish":{"exclude":["tests","vendor/*/tests"]}}',
			["src/Foo.hx", "tests/FooTest.hx", "vendor/lib/src/Lib.hx", "vendor/lib/tests/LibTest.hx"]);
		writePackage(bar, '{"package":{"name":"repo-bar","friends":["repo-foo","foo-tests"]}}', ["src/Bar.hx"]);
		writePackage(app, '{"package":{"name":"app"},"dependencies":{"foo":"^0.3"}}', []);
		ensureDirectory(registry);
		File.saveContent(Path.join([registry, "index.json"]),
			'{"version":1,"packages":{"foo":{"versions":[{"version":"0.3.0","path":"../../packages/foo"}]},'
			+ '"bar":{"versions":[{"version":"0.3.0","path":"../../packages/bar"}]}}}\n');
		var resolver = new PackageResolver(new RegistrySourceAcquirer(Path.join([root, "cache"]), registry)),
			manifest = Path.join([app, "haxeon.toml"]),
			project = resolver.resolve(manifest),
			entry = project.lockfile.get("foo");
		expect(project.packages.get("foo") != null && project.packages.get("bar") != null
			&& Needed.present(project.packages.get("foo"), "project.packages.get(\"foo\")").root
			== Path.normalize(FileSystem.fullPath(foo)),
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
		var published = PackageManifest.decode(Path.join([foo, "haxeon.toml"]),
			RegistryPublisher.publishedManifest(Path.join([foo, "haxeon.toml"]), "foo", "0.3.0",
			loadedIndex.liveDirectories()));
		expect(Reflect.field(published, "package").name == "foo"
			&& Reflect.field(published, "package").version == "0.3.0"
			&& Reflect.field(published.dependencies, "bar") == "^0.3" && Reflect.field(published, "publish") == null,
			"publishing should rename the package and turn its path dependency into a registry range");
		var publishedBar = PackageManifest.decode(Path.join([bar, "haxeon.toml"]),
			RegistryPublisher.publishedManifest(Path.join([bar, "haxeon.toml"]), "bar",
			"0.3.0",
			loadedIndex.liveDirectories()));
		expect((Reflect.field(publishedBar, "package").friends:Array<String>).join(",") == "foo,foo-tests",
			"publishing should name a friend that is a registry package by its registry name, and keep any other friend's name");
		var release = Path.join([root, "release-registry"]),
			directories = Needed.present(RegistryIndex.load(registry), "RegistryIndex.load").liveDirectories();
		RegistryPublisher.publish(Path.join([bar, "haxeon.toml"]), release, "bar", "0.3.0", directories);
		RegistryPublisher.publish(Path.join([foo, "haxeon.toml"]), release, "foo", "0.3.0", directories);
		expect(FileSystem.exists(Path.join([release, "foo", "0.3.0", "src", "Foo.hx"]))
			&& !FileSystem.exists(Path.join([release, "foo", "0.3.0", "tests"]))
			&& FileSystem.exists(Path.join([release, "foo", "0.3.0", "vendor", "lib", "src", "Lib.hx"]))
			&& !FileSystem.exists(Path.join([release, "foo", "0.3.0", "vendor", "lib", "tests"])),
			"publishing should copy the package less its publish.exclude, a * segment matching any one");
		var fromRelease = new PackageResolver(new RegistrySourceAcquirer(Path.join([root, "cache"]),
			release)).resolve(manifest);
		expect(Needed.present(fromRelease.lockfile.get("foo"), "fromRelease.lockfile.get(\"foo\")").checksum != null
			&& Needed.present(fromRelease.lockfile.get("bar"), "fromRelease.lockfile.get(\"bar\")").resolvedRevision
			== "0.3.0",
			"the published packages should resolve from the release's registry, with checksums");
		FileTree.remove(root);
	}

	/** A locked registry version an upgrade removed is picked again within the range, unless the resolution is strict. */
	static function testRegistryRepick():Void {
		var root = temporaryDirectory("registry-repick"),
			registry = Path.join([root, "registry"]),
			app = Path.join([root, "app"]),
			foo = Path.join([registry, "foo", "1.1.0"]);
		writePackage(foo, '{"package":{"name":"foo"}}', []);
		File.saveContent(Path.join([foo, ".haxeon-checksum"]), "new\n");
		File.saveContent(Path.join([registry, "index.json"]),
			'{"version":1,"packages":{"foo":{"versions":[{"version":"1.1.0","checksum":"new"}]}}}\n');
		writePackage(app, '{"package":{"name":"app"},"dependencies":{"foo":"^1.0"}}', []);
		var manifest = Path.join([app, "haxeon.toml"]),
			resolver = new PackageResolver(new RegistrySourceAcquirer(Path.join([root, "cache"]), registry)),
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
		FileTree.remove(root);
	}

	/** `[patch.haxeon]` resolves a registry dependency from a directory, without changing the dependency. */
	static function testRegistryPatch():Void {
		var root = temporaryDirectory("registry-patch"),
			app = Path.join([root, "app"]),
			local = Path.join([root, "local-foo"]);
		writePackage(local, '{"package":{"name":"foo"}}', ["src/Foo.hx"]);
		ensureDirectory(Path.join([app, "src"]));
		File.saveContent(Path.join([app, "haxeon.toml"]),
			'[package]\nname = "app"\n\n[dependencies]\nfoo = "^1.0"\n\n[patch.haxeon]\nfoo = { path = "../local-foo" }\n');
		var project = new PackageResolver(new ProjectSourceAcquirer(Path.join([root, "cache"]), null,
			Path.join([root, "registry"]))).resolve(Path.join([
				app,
				"haxeon.toml"
			]));
		expect(project.packages.get("foo") != null
			&& Needed.present(project.packages.get("foo"), "project.packages.get(\"foo\")").root
			== Path.normalize(FileSystem.fullPath(local)),
			"[patch.haxeon] should resolve the package from its directory");
		FileTree.remove(root);
	}

	static function testResolverDelegatesAcquisition():Void {
		var root = temporaryDirectory("resolver"),
			app = Path.join([root, "app"]),
			foo = Path.join([root, "foo"]);
		writePackage(app, '{"package":{"name":"app"},"dependencies":{"foo":{"path":"../foo"}}}', []);
		writePackage(foo, '{"package":{"name":"foo"}}', []);
		var acquirer = new RecordingSourceAcquirer(),
			project = new PackageResolver(acquirer).resolve(Path.join([app, "haxeon.toml"]));
		expect(acquirer.calls == 1
			&& Needed.present(project.packages.get("foo"), "project.packages.get(\"foo\")").source != null,
			"package resolution should delegate source acquisition and retain the source identity");
		FileTree.remove(root);
	}

	static function testAlternateRootManifest():Void {
		var root = temporaryDirectory("alternate-root-manifest"),
			app = Path.join([root, "app"]),
			alternate = Path.join([app, "test.haxeon.toml"]);
		writePackage(app, '{"package":{"name":"app"},"entry":"app.Main"}', ["src/Main.hx"]);
		File.saveContent(alternate, 'entry = "app.TestMain"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n');
		var project = new PackageResolver(new PathSourceAcquirer()).resolve(alternate);
		expect(project.manifestPath == FileSystem.fullPath(alternate)
			&& project.manifest.entry == "app.TestMain"
			&& project.rootPackage.manifest.entry == "app.TestMain",
			"the requested root manifest must define the root package and build entry");
		FileTree.remove(root);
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

	static function testGenerateManifestValidation():Void {
		var valid = PackageManifest.parse("haxeon.toml",
			'version = 1\n[package]\nname = "cad"\n\n[[generate]]\nkind = "hxd-schema"\ninput = "schemas/part.schema.hxd"\npackage = "cad.parametric"\nname = "PartHxdGenerated"\n\n[[generate]]\nkind = "hxd-schema"\ninput = "schemas/bim.schema.hxd"\npackage = "cad.bim"\nname = "BimHxdGenerated"\nprefix = "Hxd"\n');
		expect(valid.generators.length == 2, "manifest must parse both [[generate]] entries");
		expect(valid.generators[0].kind == "hxd-schema"
			&& valid.generators[0].input == "schemas/part.schema.hxd"
			&& valid.generators[0].packageName == "cad.parametric"
			&& valid.generators[0].name == "PartHxdGenerated"
			&& valid.generators[0].prefix == null,
			"first [[generate]] entry must preserve kind, input, package, name, and null prefix");
		expect(valid.generators[1].prefix == "Hxd", "optional prefix must be preserved");

		expectThrows(() -> PackageManifest.parse("haxeon.toml",
			'version = 1\n[package]\nname = "cad"\n[[generate]]\nkind = "unknown"\ninput = "a.hxd"\npackage = "cad"\nname = "Gen"\n'),
			"unsupported generator kind must fail validation");
		expectThrows(() -> PackageManifest.parse("haxeon.toml",
			'version = 1\n[package]\nname = "cad"\n[[generate]]\nkind = "hxd-schema"\ninput = "a.hxd"\npackage = "BadPkg"\nname = "Gen"\n'),
			"invalid package path in [[generate]] must fail validation");
		expectThrows(() -> PackageManifest.parse("haxeon.toml",
			'version = 1\n[package]\nname = "cad"\n[[generate]]\nkind = "hxd-schema"\ninput = "a.hxd"\npackage = "cad"\nname = "lowercase"\n'),
			"lowercase class name in [[generate]] must fail validation");
		expectThrows(() -> PackageManifest.parse("haxeon.toml",
			'version = 1\n[package]\nname = "cad"\n[[generate]]\nkind = "hxd-schema"\ninput = "a.hxd"\npackage = "cad"\nname = "Gen"\nextra = true\n'),
			"unknown setting in [[generate]] must fail validation");
		expectThrows(() -> PackageManifest.parse("haxeon.toml",
			'version = 1\n[package]\nname = "cad"\n[[generate]]\nkind = "hxd-schema"\ninput = "a.hxd"\npackage = "cad"\nname = "Gen"\n[[generate]]\nkind = "hxd-schema"\ninput = "b.hxd"\npackage = "cad.sub"\nname = "Gen"\n'),
			"duplicate generator name within one package must fail validation");
	}

	static function testHxdSchemaGeneratorCodegen():Void {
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
		var code = build.generator.HxdSchemaGenerator.generate(schema, "rig.schema.hxd", "demo.hxd",
			"RigHxdGenerated");
		expect(code.indexOf("package demo.hxd;") >= 0, "generated code must declare target package");
		expect(code.indexOf("import std.json.JsonValue;") >= 0, "Any field must import std.json.JsonValue");
		expect(code.indexOf("import std.schema.Quantity;") >= 0, "quantity field must import std.schema.Quantity");
		expect(code.indexOf("struct HxdRigJointAxis {") >= 0, "snake_case child kind must map to PascalCase struct");
		expect(code.indexOf("public final value:Null<JsonValue>;") >= 0,
			"optional Any field must map to Null<JsonValue>");
		expect(code.indexOf("public final version:Int;") >= 0, "defaulted field must be non-null");
		expect(code.indexOf("public final note:Null<String>;") >= 0,
			"optional field without default must be Null<T>");
		expect(code.indexOf("public final tags:Null<Array<String>>;") >= 0,
			"optional List<String> must map to Null<Array<String>>");
		expect(code.indexOf("public final offset:Quantity;") >= 0, "defaulted quantity must be non-null Quantity");
		expect(code.indexOf("public final limit:Null<Quantity>;") >= 0,
			"optional quantity must be Null<Quantity>");
		expect(code.indexOf("public final group:Array<HxdRigGroup>;") >= 0,
			"recursive child block must bind cleanly");
		expect(code.indexOf("struct HxdRig {") >= 0, "root block must map to Hxd<Root>");
		expect(code.indexOf("class RigHxdGenerated {") >= 0, "generated entrypoint class must match requested name");
		expect(code.indexOf("public static function bind(") >= 0 && code.indexOf("public static function open(") >= 0,
			"generated class must expose bind() and open() entrypoints");

		// Custom prefix mode
		var prefixed = build.generator.HxdSchemaGenerator.generate(schema, "rig.schema.hxd", "demo.hxd",
			"RigHxdGenerated", "Hxd");
		expect(prefixed.indexOf("struct HxdJointAxis {") >= 0 && prefixed.indexOf("struct HxdRig {") >= 0,
			"custom prefix must apply directly to every block kind");

		// Validation errors
		expectThrows(() -> build.generator.HxdSchemaGenerator
			.generate('schema "a" { block "a" { field "header" { type = "String" } } }',
			"bad.schema.hxd", "demo", "BadGen"), "reserved header field must be rejected");
		expectThrows(() -> build.generator.HxdSchemaGenerator
			.generate('schema "a" { block "a" { children = ["missing"] } }',
			"bad.schema.hxd", "demo", "BadGen"), "unknown child block must be rejected");
		expectThrows(() -> build.generator.HxdSchemaGenerator
			.generate('schema "a" { block "a" { field "x" { type = "Int" required = true default = 1 } } }',
			"bad.schema.hxd", "demo", "BadGen"), "required field with default must be rejected");
	}

	static function testGeneratorBuildGraphIncrementalAndWorkspaceMerge():Void {
		var root = temporaryDirectory("generator-build-graph"),
			repoRoot = FileSystem.fullPath("."),
			exprPkg = Path.join([repoRoot, "packages", "expression"]),
			docPkg = Path.join([repoRoot, "packages", "document"]),
			schemaPkg = Path.join([repoRoot, "packages", "schema"]),
			libDir = Path.join([root, "schemalib"]),
			app1Dir = Path.join([root, "app1"]),
			app2Dir = Path.join([root, "app2"]);

		ensureDirectory(Path.join([libDir, "schemas"]));
		ensureDirectory(Path.join([libDir, "src"]));
		var schemaPath = Path.join([libDir, "schemas", "widget.schema.hxd"]);
		File.saveContent(schemaPath,
			'schema "widget" {\n  block "widget" {\n    labels = 1\n    children = ["part"]\n    field "title" { type = "String" default = "Box" }\n    field "note" { type = "String" required = false }\n  }\n  block "part" {\n    labels = 1\n    field "width" { type = "quantity:length" }\n    field "meta" { type = "Any" required = false }\n  }\n}\n');
		File.saveContent(Path.join([libDir, "haxeon.toml"]),
			'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\nnullSafety = "strict"\npublish = false\n\n[package]\nname = "schemalib"\n\n[dependencies]\nhaxeon-expression = { path = ${Json.stringify(exprPkg)} }\nhaxeon-document = { path = ${Json.stringify(docPkg)} }\nhaxeon-schema = { path = ${Json.stringify(schemaPkg)} }\n\n[[generate]]\nkind = "hxd-schema"\ninput = "schemas/widget.schema.hxd"\npackage = "schemalib.gen"\nname = "WidgetHxdGenerated"\n');

		var mainSource =
			'import schemalib.gen.WidgetHxdGenerated;\nimport std.expression.Units;\nclass Main {\n  public static function main():Void {\n    final src = \'widget "Panel" #a0 { part "Rib" #a1 { width = 25mm } }\';\n    final session = WidgetHxdGenerated.openSession(src, Units.metricMm()).unwrap();\n    if (session.value.title != "Box" || session.value.part[0].width.amount != 25.0) throw "bad bind";\n    session.editField("a1", "width", Units.lengthMm(40)).unwrap();\n    if (session.value.part[0].width.amount != 40.0) throw "bad edit";\n  }\n}\n';
		for (appInfo in [{dir: app1Dir, name: "app1"}, {dir: app2Dir, name: "app2"}]) {
			ensureDirectory(Path.join([appInfo.dir, "src"]));
			File.saveContent(Path.join([appInfo.dir, "src", "Main.hx"]), mainSource);
			File.saveContent(Path.join([appInfo.dir, "haxeon.toml"]),
				'version = 1\nentry = "Main"\nsourceRoots = ["src"]\nscopeSourceRoots = false\nnullSafety = "strict"\npublish = false\n\n[package]\nname = "${appInfo.name}"\n\n[dependencies]\nhaxeon-expression = { path = ${Json.stringify(exprPkg)} }\nhaxeon-document = { path = ${Json.stringify(docPkg)} }\nhaxeon-schema = { path = ${Json.stringify(schemaPkg)} }\nschemalib = { path = "../schemalib" }\n');
		}

		// 1. Workspace lowering deduplicates the shared generator action across app1 and app2.
		var wsPath = Path.join([root, "gen.workspace.toml"]);
		File.saveContent(wsPath,
			'version = 1\nbuildDir = "ws-build"\n[[projects]]\nname = "app1"\npath = "app1/haxeon.toml"\n[[projects]]\nname = "app2"\npath = "app2/haxeon.toml"\n');
		var wsManifest = build.WorkspaceManifest.load(wsPath);
		var lowered = WorkspaceBuild.lower(wsManifest, wsManifest.projects, ProjectDiscovery.discover, sdk(), []);
		var genActions = [
			for (a in lowered.plan.actions)
				if (StringTools.startsWith(a.id.key(), "generate:schemalib:")) a
		];
		expect(genActions.length == 1,
			'WorkspaceBuild.lower must deduplicate shared generator action across members (got ${genActions.length})');
		var requesters = lowered.requestedBy.get(genActions[0].id.key());
		expect(requesters != null && requesters.length == 2,
			"shared generator action must be requested by both app1 and app2");
		var libUnits = [
			for (a in lowered.plan.actions)
				if (StringTools.startsWith(a.id.key(), "compile-unit:schemalib:")) a
		];
		expect(libUnits.length == 1
			&& Lambda.exists(libUnits[0].dependencies, dep -> dep.key() == genActions[0].id.key()),
			"schemalib CompilationUnit must depend on its GeneratedSource action");

		// 2. Execute generator action, verify incremental cache skip on second run, and invalidation on input edit.
		var executor = new Executor(lowered.environment, 1);
		var genOnlyPlan = new ExecutionPlan([genActions[0]]);
		var firstRun = executor.execute(genOnlyPlan);
		expect(firstRun.exitCode == 0 && firstRun.actions[0].succeeded() && !firstRun.actions[0].skipped,
			"first generator run must execute");
		var emittedHx = genActions[0].outputs[0];
		for (out in genActions[0].outputs)
			if (StringTools.endsWith(out, ".hx"))
				emittedHx = out;
		expect(FileSystem.exists(emittedHx) && File.getContent(emittedHx).indexOf("struct HxdWidgetPart {") >= 0,
			"generator must emit typed HxdWidgetPart struct");

		var secondRun = executor.execute(genOnlyPlan);
		expect(secondRun.exitCode == 0 && secondRun.actions[0].skipped,
			"unchanged generator input must skip via fingerprint cache");

		// Modify .schema.hxd -> fingerprint invalidates and regenerates with new field.
		File.saveContent(schemaPath,
			File.getContent(schemaPath).split('field "note"')
			.join('field "revision" { type = "Int" default = 1 }\n    field "note"'));
		var thirdRun = executor.execute(genOnlyPlan);
		expect(thirdRun.exitCode == 0 && thirdRun.actions[0].succeeded() && !thirdRun.actions[0].skipped,
			"edited .schema.hxd must invalidate cache and re-run generator");
		expect(File.getContent(emittedHx).indexOf("public final revision:Int;") >= 0,
			"regenerated .hx must include newly added schema field");

		// 3. Full ProjectBuild.build under strict null safety + run compiled HL module.
		var resolvedApp1 = ProjectDiscovery.discover(Path.join([app1Dir, "haxeon.toml"]));
		var appOutput = Path.join([app1Dir, "build", "host", "main.hl"]);
		var status = ProjectBuild.build(resolvedApp1, sdk(), appOutput, {jobs: 2});
		expect(status == 0 && FileSystem.exists(appOutput),
			'ProjectBuild.build with [[generate]] must compile cleanly under strict null safety (status=$status)');
		var hl = Path.join([build.HashLinkPath.directory(sdk()), "hl"]);
		var runStatus = ProcessRunner.run(hl, [appOutput], app1Dir, CompilerClient.runtimeLibraryEnvironment(sdk()));
		expect(runStatus == 0,
			'Compiled module using generated WidgetHxdGenerated must run cleanly (exit=$runStatus)');
		FileTree.remove(root);
	}

	static function action(id:String, dependencies:Array<ActionId>, description:String,
			@:escaping invoke:Void->Int):ExecutionAction
		return new ExecutionAction(new ActionId(id), dependencies, [], [], description,
			Compiler("test-compiler", [description], Sys.getCwd(), new Map(), invoke));

	static function temporaryDirectory(name:String):String {
		var base = Sys.getEnv("TMPDIR");
		if (base == null || base == "")
			base = Sys.getEnv("TEMP");
		if (base == null || base == "")
			base = ".";
		// The epoch in milliseconds does not fit in an Int, so the timestamp stays a Float; a stale directory
		// left by an interrupted run is removed rather than making createDirectory fail.
		var path = Path.join([base, 'haxeon-build-$name-${Std.string(Date.now().getTime())}']);
		FileTree.remove(path);
		FileSystem.createDirectory(path);
		return FileSystem.fullPath(path);
	}

	static function writePackage(root:String, manifest:String, files:Array<String>):Void {
		ensureDirectory(root);
		ensureDirectory(Path.join([root, "src"]));
		File.saveContent(Path.join([root, "haxeon.toml"]), PackageManifest.toToml(Json.parse(manifest)));
		for (path in files) {
			var absolute = Path.join([root, path]);
			ensureDirectory(Path.directory(absolute));
			File.saveContent(absolute, path + "\n");
		}
	}

	static function ensureDirectory(path:String):Void {
		if (path == null || path == "" || path == "." || FileSystem.exists(path))
			return;
		ensureDirectory(Path.directory(path));
		if (!FileSystem.exists(path))
			FileSystem.createDirectory(path);
	}

	static function expectThrows(invoke:Void->Void, message:String):Void {
		var threw = false;
		try {
			invoke();
		} catch (_:Dynamic) {
			threw = true;
		}
		expect(threw, message);
	}

	static function compilerAction(plan:ExecutionPlan):Null<ExecutionAction> {
		for (action in plan.actions)
			if (StringTools.startsWith(action.id.key(), "compile-project:"))
				return action;
		for (action in plan.actions)
			switch action.action {
				case Compiler(_, _, _, _, _):
					return action;
				default:
			}
		return null;
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}

class RecordingSourceAcquirer implements SourceAcquirer {
	public var calls:Int = 0;

	final delegate:PathSourceAcquirer;

	public function new() {
		delegate = new PathSourceAcquirer();
	}

	public function acquire(source:project.sources.PackageSource, ownerRoot:String,
			packageId:project.PackageId):project.sources.AcquiredSource {
		calls++;
		return delegate.acquire(source, ownerRoot, packageId);
	}
}
