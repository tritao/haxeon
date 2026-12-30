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
import build.native.CMakeInvocation;
import build.native.NativeCMakeProvider;
import build.native.NativeCache;
import build.native.NativeDependencyScanner;
import build.native.NativeToolchain;
import cli.live.LiveHostBuild;
import cli.live.WatchEventLines;
import cli.live.WatchEvents;
import cli.live.WatchRun;
import compiler.core.UsageError;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerServerProtocol;
import compiler.driver.CompilerServerResponses;
import compiler.driver.ResponseFile;
import compiler.driver.Verbosity;
import driver.NamedMains;
import haxe.Json;
import haxe.crypto.Sha256;
import haxe.io.Path;
import lint.LintCommand;
import platform.BuildOutput;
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
import std.fs.FileTree;
import std.fs.Files;
import std.fs.PublishedFile;
import sys.FileSystem;
import sys.io.File;
#if (target.threaded && !eval)
import sys.thread.Lock;
import sys.thread.Mutex;
import sys.thread.Thread;
#end

class BuildSystemMain {
	static function main():Void {
		// testWatchBuildsSavesMadeDuringABuild launches this program as its watched app.
		var args = Sys.args();
		if (args.length == 2 && args[0] == "--watch-test-app") {
			Sys.sleep(Std.parseFloat(args[1]));
			return;
		}
		// The watch these tests run in this process names its events file to what it launches.
		var restore = NamedMains.keeping([cli.live.WatchEvents.ENVIRONMENT]);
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
		testDerivedDigests();
		testPublishedFile();
		testTreeRemoval();
		testServerResponses();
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
		testNativeAndCompileOverlap();
		#end
		testLockedStepsCoalesce();
		testToolchainProbeRetries();
		testSeededTreeSkipsDetection();
		testNativePackagePrune();
		testNativeConfigureOrderingAndDedupe();
		testCMakeLibraryOutputs();
		testMissingDeclaredOutputs();
		testResponseFiles();
		testFailedActionsAreSaid();
		testDirectoryOutputs();
		testTargetsAndToolchains();
		testZigToolchain();
		testCMakeInvocation();
		testRootPackage();
		Sys.println("PASS: build model, executor, fingerprints, watch, target toolchains, and demand-driven native outputs");
		restore();
	}

	static function testZigToolchain():Void {
		var restore = NamedMains.keeping(["HAXEON_ZIG_HOME"]);
		var dir = temporaryDirectory("zig-toolchain");
		Sys.putEnv("HAXEON_ZIG_HOME", dir);
		try {
			expect(!build.native.ZigToolchain.isInstalled(sdk()), "empty HAXEON_ZIG_HOME must not report installed");
			var threw = false;
			try {
				build.native.ZigToolchain.cmakeArguments(sdk());
			} catch (e:compiler.core.UsageError) {
				threw = e.message.contains("haxeon setup zig");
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
				expect(FileSystem.exists(wrappers.nm), "zig-nm wrapper must exist");
				expect(FileSystem.exists(wrappers.objcopy), "zig-objcopy wrapper must exist");
			}
			var args = build.native.ZigToolchain.cmakeArguments(sdk(), true);
			expect(args.length == 6, "cmakeArguments(true) must emit C, CXX, AR, RANLIB, NM, and OBJCOPY");
			var cOnly = build.native.ZigToolchain.cmakeArguments(sdk(), false);
			expect(cOnly.length == 5, "cmakeArguments(false) must emit C, AR, RANLIB, NM, and OBJCOPY");
		} catch (e:Dynamic) {
			restore();
			throw e;
		}
		restore();
	}

	/** Every command that runs CMake says the same generator, compilers and ccache, and a tree does not keep another toolchain's. */
	static function testCMakeInvocation():Void {
		var restore = NamedMains.keeping(["HAXEON_ZIG_HOME", "HAXEON_TOOLCHAIN"]),
			directory = temporaryDirectory("cmake-invocation"),
			tree = Path.join([directory, "tree"]),
			cache = Path.join([tree, "CMakeCache.txt"]),
			linux = Target.parse("linux-x86_64");
		FileSystem.createDirectory(tree);
		try {
			Sys.putEnv("HAXEON_TOOLCHAIN", "");
			Sys.putEnv("HAXEON_ZIG_HOME", directory);
			File.saveContent(build.native.ZigToolchain.executable(sdk()), "#!/bin/sh\necho 0.14.1\n");
			var plain = CMakeInvocation.forTree(linux, sdk(), [directory], true);
			expect(plain.generator.slice(0, 2).join(" ") == "-G Ninja", "a Ninja tree must name its generator");
			for (argument in plain.generator)
				if (StringTools.startsWith(argument, "-DCMAKE_MAKE_PROGRAM="))
					expect(Path.isAbsolute(argument.removePrefix("-DCMAKE_MAKE_PROGRAM=")),
						"CMake must be told of a Ninja only by its path");
			expect(CMakeInvocation.forTree(linux, sdk(), [directory], false).generator.length == 0,
				"a tree without Ninja must keep CMake's generator");
			expect(!Lambda.exists(plain.toolchain, argument -> StringTools.startsWith(argument, "-DCMAKE_C_COMPILER=")),
				"the compiler must be CMake's choice unless one is asked for");
			var windows = CMakeInvocation.forTree(Target.parse("windows-x86_64-msvc"), sdk(), [directory], true);
			expect(windows.toolchain.contains("-DCMAKE_C_COMPILER=cl")
				&& windows.toolchain.contains("-DCMAKE_CXX_COMPILER=cl"),
				"Ninja on Windows must build with MSVC");
			for (invocation in [plain, windows]) {
				var launched = Lambda.exists(invocation.toolchain,
					argument -> StringTools.startsWith(argument, "-DCMAKE_C_COMPILER_LAUNCHER="));
				// Windows has no base directory (`NativeCompilerCache.environment`).
				expect(launched == invocation.environment.exists("CCACHE_NOHASHDIR"),
					"a tree compiled through ccache must have ccache's environment");
			}
			expect(CMakeInvocation.forCompiler("clang-cl", sdk(),
				[directory]).toolchain.contains("-DCMAKE_C_COMPILER=clang-cl"),
				"a named compiler must be the one used");
			Sys.putEnv("HAXEON_TOOLCHAIN", "zig");
			var zig = CMakeInvocation.forTree(linux, sdk(), [directory], true);
			for (invocation in [zig, CMakeInvocation.forCompiler(null, sdk(), [directory])])
				expect(Lambda.exists(invocation.toolchain, argument -> argument.contains("zig-cc")),
					"HAXEON_TOOLCHAIN=zig must reach every tree");
			var setting = "-DCMAKE_C_COMPILER=",
				zigCompiler = [
					for (argument in zig.toolchain)
						if (StringTools.startsWith(argument, setting)) argument.removePrefix(setting)
				][0];
			for (configured in [
				{compiler: "/usr/bin/cc", kept: plain, dropped: zig},
				{compiler: zigCompiler, kept: zig, dropped: plain}
			]) {
				File.saveContent(cache, 'CMAKE_C_COMPILER:FILEPATH=${configured.compiler}\n');
				configured.kept.discardCacheOfOtherToolchain(tree);
				expect(FileSystem.exists(cache),
					'a tree of ${configured.compiler} must be kept for the same toolchain');
				configured.dropped.discardCacheOfOtherToolchain(tree);
				expect(!FileSystem.exists(cache),
					'a tree of ${configured.compiler} must not be kept for another toolchain');
			}
			var environment = new BuildEnvironment(directory, tree, BuildProfile.Debug, linux),
				probe = () -> NativeCache.toolchainProbe(directory, new TargetLayout(environment), environment, [],
					"ninja").key;
			var withZig = probe();
			Sys.putEnv("HAXEON_TOOLCHAIN", "");
			expect(probe() != withZig, "HAXEON_TOOLCHAIN must be in the key of the shared native cache");
		} catch (e:Dynamic) {
			restore();
			throw e;
		}
		restore();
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

		// A project without a CMake package is planned without looking for CMake's trees, which starts CMake.
		PlanLowerer.lower(BuildPlanner.project(project, BuildIntent.Build, env.target, NativeArtifactDemand.Shared),
			new LoweringContext(env, {
				project: project,
				output: layout.hashLinkModulePath("main"),
				compilerHome: sdk(),
				nativeCache: () -> throw new haxe.Exception("asked for the native cache")
			}));

		// 5. LintCommand resolves imports across rootPackage (both own and path dependency).
		var widgetPath = Path.join([lib, "src/Widget.hx"]),
			appMainPath = Path.join([app, "src/Main.hx"]),
			unusedPath = Path.join([app, "src/UnusedCheck.hx"]);
		expect(LintCommand.run([widgetPath]) == 0,
			"lint must accept used rootPackage import acme.ui.layout.Box");
		expect(LintCommand.run([appMainPath]) == 0,
			"lint must accept used dependency rootPackage import acme.ui.Widget");
		File.saveContent(unusedPath,
			"package demo.app;\n\nimport acme.ui.layout.Box;\n\nclass UnusedCheck {\n\tpublic static final x = 1;\n}\n");
		expect(LintCommand.run([unusedPath]) == 1,
			"lint must detect unused import resolved through rootPackage");

		FileTree.removeAll(root).unwrap();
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
					prefix = target.os == TargetOs.Windows ? "" : "lib";
				expect(action.outputs.length == 2, "aggregate must declare both library outputs");
				for (name in ["alpha", "beta"])
					expect([
						for (output in action.outputs)
							if (Path.withoutDirectory(output)
							== prefix + name + environment.toolchain.sharedLibrarySuffix) output
					].length == 1, "aggregate outputs must use the target's real library filenames");
				expect(!action.outputs.join("\n").contains(".hdll"),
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
		FileTree.removeAll(root).unwrap();
	}

	static function testMissingDeclaredOutputs():Void {
		var root = temporaryDirectory("missing-output"),
			environment = new BuildEnvironment(root, root + "/build"),
			output = root + "/absent.so",
			action = new ExecutionAction(new ActionId("native-cmake-build:missing"), [], [], [output], "missing output",
				Compiler("fixture", [], root, new Map(), () -> 0), true, true),
			result = new Executor(environment, 1, _ -> {}).execute(new ExecutionPlan([action]));
		var message = result.actions[0].message;
		expect(result.exitCode != 0 && message != null && message.contains(output),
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
		FileTree.removeAll(root).unwrap();
	}

	static function testResponseFiles():Void {
		var short = ["--define=a", "src/Main.hx"], passed:Array<String> = [];
		ResponseFile.launch(short, arguments -> {
			passed = arguments;
			return 0;
		});
		expect(passed.join("|") == short.join("|"), "a short command line is passed as it is");

		// Beyond the 32767 characters Windows starts a process with.
		var long = ["--define=quoted=say \"hello\" twice", "--root=C:\\Program Files\\trailing\\", "@not-a-file"];
		for (index in 0...900)
			long.push('--root=/work space/π packages/package-$index/src');
		var length = 0;
		for (argument in long)
			length += argument.byteLength() + 1;
		expect(length > 40000, "the synthetic command line is longer than 40 KB");
		var response = "", expanded:Array<String> = [];
		var status = ResponseFile.launch(long, arguments -> {
			expect(arguments.length == 1 && arguments[0].startsWith("@"),
				"a long command line is passed as a response file");
			response = arguments[0].removePrefix("@");
			expanded = ResponseFile.expand(arguments);
			return 7;
		});
		expect(status == 7, "the status of the launched process is returned");
		// `@not-a-file` is a line of the file, which is not expanded again.
		expect(expanded.join("\n") == long.join("\n"), "a response file gives back every argument as it was");
		expect(!FileSystem.exists(response), "the response file is removed after the launch");
		var threw = false;
		try
			ResponseFile.launch(long, arguments -> {
				response = arguments[0].removePrefix("@");
				throw new haxe.Exception("could not start");
			})
			catch (_:haxe.Exception)
				threw = true;
		expect(threw && !FileSystem.exists(response), "the response file is removed when the launch fails");
		expect(expandFails("@" + response), "a missing response file is a usage error");

		var root = temporaryDirectory("response-file"), file = root + "/a file with spaces.rsp";
		File.saveContent(file, "--define=crlf\r\n\r\nsrc/Main.hx");
		var request = CompilerArguments.parse(ResponseFile.expand(["--define", "before", "@" + file]));
		expect(request.defines.join(",") == "before,crlf" && request.paths.join(",") == "src/Main.hx",
			"the compiler reads a written response file among other arguments");
		FileTree.removeAll(root).unwrap();
	}

	static function expandFails(argument:String):Bool {
		try
			ResponseFile.expand([argument])
		catch (_:UsageError)
			return true;
		return false;
	}

	/** At every verbosity a failed action says why, a compile that could not start included: it has no diagnostics. */
	static function testFailedActionsAreSaid():Void {
		var root = temporaryDirectory("failed-action"),
			environment = new BuildEnvironment(root, root + "/build");
		for (verbosity in [Verbosity.Quiet, Verbosity.Minimal, Verbosity.Normal]) {
			var action = new ExecutionAction(new ActionId("compile-project:unstartable"), [], [], [],
				"Compile unstartable",
				Compiler("fixture", [], root, new Map(),
				() -> throw new haxe.Exception("Could not start hl.exe: too long")));
			BuildOutput.capture();
			new Executor(environment, 1, null, null, verbosity).execute(new ExecutionPlan([action]));
			var printed = BuildOutput.release().join("\n"), kept = BuildOutput.takeFailures();
			expect(printed.contains("failed: ") && printed.contains("Could not start hl.exe: too long"),
				'a failed compile says why at $verbosity verbosity');
			expect(kept.length == 1 && kept[0].contains("too long"), "and is kept for the command's summary");
		}
		FileTree.removeAll(root).unwrap();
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
		FileTree.removeAll(directory).unwrap();
		File.saveContent(directory, "wrong kind");
		expect(!ActionFingerprint.outputsExist(action), "a file cannot satisfy a directory output");
		var wrongKind = new ExecutionAction(new ActionId("wrong-output-kind"), [], [], [directory], "directory output",
			Compiler("fixture", [], root, new Map(), () -> 0), true, true, false, [directory]);
		expect(new Executor(environment, 1, _ -> {}).execute(new ExecutionPlan([wrongKind])).exitCode != 0,
			"a successful process with the wrong output kind fails validation");
		expectThrows(() -> new ExecutionAction(action.id, [], [], [], "invalid", action.action, true, false, false,
			[directory]),
			"directory outputs must also appear in declared outputs");
		FileTree.removeAll(root).unwrap();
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
		expect(wasm64Error != null && wasm64Error.contains("not implemented"),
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
		expect(layout.targetDirectory() == "android-arm64" && layout.packageRoot("foo").contains("android-arm64"),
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
		FileTree.removeAll(root).unwrap();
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
		expect(module.toString().contains(target.toString()), "artifact display should expose its target");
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
		FileTree.removeAll(root).unwrap();
	}

	static function testExecutorBackendSelection():Void {
		var root = temporaryDirectory("executor-backend"),
			environment = new BuildEnvironment(root, Path.join([root, "build"])),
			backend = ExecutionBackendFactory.create(environment, 1, _ -> {});
		expect(backend.name() == "native",
			"the native executor should be selected behind a replaceable backend boundary");
		FileTree.removeAll(root).unwrap();
	}

	/**
	 * A launch sets its process's variables in this process and restores the previous values. On HashLink for Windows,
	 * Sys.getEnv returns a String over the C runtime's copy, which Sys.putEnv frees, so a saved value must be a copy.
	 */
	static function testLaunchEnvironmentCopies():Void {
		var name = "HAXEON_TEST_LAUNCH_ENVIRONMENT", restore = NamedMains.keeping([name]);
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
		restore();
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
		FileTree.removeAll(root).unwrap();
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
		FileTree.removeAll(root).unwrap();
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
		FileTree.removeAll(root).unwrap();
	}

	static function testJobServerTokens():Void {
		if (Sys.systemName() == "Windows")
			return;
		var root = temporaryDirectory("jobserver"),
			server = Needed.present(JobServer.start(root, 2), "a job server on a host with FIFOs");
		expect(server.makeFlags.contains("--jobserver-auth=fifo:" + server.path),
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
		FileTree.removeAll(root).unwrap();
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
		FileTree.removeAll(root).unwrap();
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
		FileTree.removeAll(root).unwrap();
	}
	#end

	static function testFingerprintsAndSkipping():Void {
		expect(std.crypto.Sha256.digest(haxe.io.Bytes.ofString("")).toHex()
			== "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
			"empty content digest must retain the canonical lowercase SHA-256 identity");
		expect(std.crypto.Sha256.digest(haxe.io.Bytes.ofString("abc")).toHex()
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
					["Discovered", discovered, std.crypto.Sha256.digest(File.getBytes(discovered)).toHex()],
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
		FileTree.removeAll(root).unwrap();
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
		FileTree.removeAll(root).unwrap();
	}

	/** A value worked out from many files' contents is kept as one digest is, and by the same rule (`ContentDigestCache.derived`). */
	static function testDerivedDigests():Void {
		var root = temporaryDirectory("derived-digests"),
			storePath = Path.join([root, "digests"]),
			paths = [for (index in 0...3) Path.join([root, 'input-$index.txt'])],
			made = 0;
		for (index in 0...paths.length)
			File.saveContent(paths[index], 'contents $index\n');
		function derive(cache:ContentDigestCache, inputs:String, files:Array<String>):String
			return cache.derived("a value", inputs, files, digests -> {
				made++;
				return Sha256.encode([for (digest in digests) digest ?? "missing"].join(" "));
			});
		var now = Sys.time() + 60.0, young = new ContentDigestCache(false, new DigestStore(storePath));
		var value = derive(young, "one", paths);
		expect(derive(young, "one", paths) == value && made == 2, "a value of files still young is made each time");
		// The cache trusts what it hashed while the file was young, but only for its own life: nothing is stored from it.
		young.clock = () -> now;
		derive(young, "one", paths);
		young.save();
		derive(new ContentDigestCache(false, new DigestStore(storePath)), "one", paths);
		expect(made == 4, "a value made from the hash of a file still young is not stored, however late it is made");
		var settled = new ContentDigestCache(false, new DigestStore(storePath));
		settled.clock = () -> now;
		expect(derive(settled, "one", paths) == value && derive(settled, "one", paths) == value && made == 5,
			"a value of settled files is made once");
		settled.save();
		var other = new ContentDigestCache(true, new DigestStore(storePath));
		expect(derive(other, "one", paths) == value && made == 5 && other.hashes == 0,
			"another process takes the stored value without reading a file");
		derive(other, "two", paths);
		derive(other, "one", [paths[1], paths[0], paths[2]]);
		derive(other, "one", paths.slice(0, 2));
		expect(made == 8, "other inputs, another order and fewer files each make the value again");
		File.saveContent(paths[1], "longer contents\n");
		expect(derive(other, "one", paths) != value && made == 9, "a changed file makes the value again");
		var changedLast = new ContentDigestCache(false, new DigestStore(Path.join([root, "unused"])));
		var asked = -1;
		expect(changedLast.derived("a value", "one", paths, _ -> "all", (index, digest) -> {
			asked = index;
			return digest;
		}) == Sha256.make(File.getBytes(paths[asked])).toHex() && changedLast.hashes == 1,
			"one file can decide the value alone");
		for (path in paths)
			expect(FileSystem.stat(path).ctime.getTime() <= FileSystem.stat(paths[asked]).ctime.getTime(),
				"the file asked first is one that changed last");
		expect(changedLast.derived("a value", "one", paths, _ -> "all", (_, _) -> null) == "all",
			"a file that decides nothing leaves the value to all of them");
		FileSystem.deleteFile(paths[2]);
		var without = derive(other, "one", paths);
		expect(derive(other, "one", paths) == without && made == 11, "a value of a missing file is never kept");
		FileTree.removeAll(root).unwrap();
	}

	/** A published file replaces the one before it as a rename does, whatever is at the destination. */
	static function testPublishedFile():Void {
		var root = temporaryDirectory("published-file"),
			from = Path.join([root, "staged"]),
			to = Path.join([root, "module"]);
		for (content in ["first", "second", ""]) {
			File.saveContent(from, content);
			PublishedFile.replace(from, to);
			PublishedFile.startWriting(to);
			expect(File.getContent(to) == content && !FileSystem.exists(from),
				"a published file takes the destination's name and leaves nothing under its own");
		}
		expectThrows(() -> PublishedFile.replace(from, to), "publishing a missing file fails");
		expect(File.getContent(to) == "", "a failed publication leaves the destination as it was");
		PublishedFile.startWriting(from);
		var directory = Path.join([root, "directory"]);
		FileSystem.createDirectory(directory);
		File.saveContent(from, "staged");
		expectThrows(() -> PublishedFile.replace(from, directory), "a file is not published over a directory");
		expect(File.getContent(from) == "staged" && FileSystem.isDirectory(directory),
			"a refused publication leaves both in place");
		FileTree.removeAll(root).unwrap();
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
		// A process that hashed other files, and some of the stored ones again as they changed, adds to what is stored.
		var merging = new ContentDigestCache(false, new DigestStore(batchStorePath));
		merging.clock = () -> now;
		for (i in 0...40) {
			var file = Path.join([batchDir, i % 3 == 0 ? 'file-$i.txt' : 'more-$i.txt']),
				content = 'changed entry $i, longer';
			File.saveContent(file, content + StringTools.lpad("", "y", 700));
			if (i % 3 != 0)
				batchPaths.push(file);
		}
		var mergedDigests = merging.resolveAll(batchPaths, 4);
		expect(merging.hashes == 40, 'only new and changed files are hashed (${merging.hashes})');
		merging.save();
		var afterMerge = new ContentDigestCache(false, new DigestStore(batchStorePath)),
			again = afterMerge.resolveAll(batchPaths, 4);
		expect(afterMerge.hashes == 0 && again.join(",") == mergedDigests.join(","),
			'a save keeps the stored digests beside its own (${afterMerge.hashes} hashed again)');
		// A long list is stat'd in slices side by side: each digest still lands at its own path, and a missing file at its own.
		var longPaths:Array<String> = [],
			longExpected:Array<Null<String>> = [];
		for (i in 0...1100) {
			var file = Path.join([batchDir, 'long-$i.txt']);
			if (i != 700)
				File.saveContent(file, 'long $i');
			longPaths.push(file);
			longExpected.push(i == 700 ? null : Sha256.make(haxe.io.Bytes.ofString('long $i')).toHex());
		}
		var long = new ContentDigestCache(false, new DigestStore(Path.join([root, "store", "long-digests"]))),
			longResolved = long.resolveAll(longPaths),
			longMatch = longResolved.length == longExpected.length && long.hashes == 1099;
		for (i in 0...longExpected.length)
			if (longResolved[i] != longExpected[i])
				longMatch = false;
		expect(longMatch, "a long list keeps its digests in order, with a missing file left null");
		// Past its limit a store keeps the newest digests, those its process used, and its own.
		var fullPath = Path.join([root, "store", "full-digests"]),
			full = new DigestStore(fullPath),
			content = expected[0];
		for (i in 0...60001)
			full.record('/file-$i', "signature", 0, 0, content, now + i / 1000.0, 3.0);
		full.save();
		var trimming = new DigestStore(fullPath);
		expect(trimming.find("/file-0", "signature", 0, 0, 3.0) != null, "a full store serves its oldest digest");
		trimming.record("/own", "signature", 0, 0, content, now, 3.0);
		trimming.save();
		var trimmed = new DigestStore(fullPath),
			has = (key:String) -> trimmed.find(key, "signature", 0, 0, 3.0) != null;
		expect(has("/file-0") && has("/own") && has("/file-60000") && has("/file-20000") && !has("/file-1")
			&& !has("/file-10000"), "a save over the limit drops the oldest unused digests");
		FileTree.removeAll(root).unwrap();
	}

	/** Responses that arrive together, or in pieces, are read one by one. */
	static function testServerResponses():Void {
		var output = new CollectedBytes(), long = StringTools.lpad("", "é", 9000);
		for (response in [Message("first"), Diagnostics(long), Status(3)])
			CompilerServerProtocol.writeResponse(output, response);
		var responses = new CompilerServerResponses(new BytesSource(output.bytes.getBytes()));
		expect(responses.next().match(Message("first")), "the first response");
		expect(switch responses.next() {
			case Diagnostics(text): text == long;
			case _: false;
		}, "a response longer than one read");
		expect(responses.next().match(Status(3)), "the last response");
		expect(try {
			responses.next();
			false;
		} catch (_:Exception) true, "the end of the connection");
	}

	static function testTreeRemoval():Void {
		var root = temporaryDirectory("tree-removal");
		FileSystem.createDirectory(Path.join([root, "directory"]));
		File.saveContent(Path.join([root, "file"]), "file");
		if (Sys.systemName() != "Windows")
			for (link => target in ["file-link" => "file", "broken-link" => "missing", "directory-link" => "directory"])
				expect(Sys.command("ln", ["-s", target, Path.join([root, link])]) == 0, 'cannot link $link');
		// A link in the tree is deleted, not what it points to.
		var outside = temporaryDirectory("tree-removal-outside"), kept = Path.join([outside, "kept"]);
		File.saveContent(kept, "kept");
		if (Sys.systemName() != "Windows")
			expect(Sys.command("ln", ["-s", outside, Path.join([root, "directory", "outside"])]) == 0,
				"cannot link outside");
		FileTree.removeAll(root).unwrap();
		expect(!FileSystem.exists(root) && FileSystem.exists(kept), "removing a tree leaves what its links point to");
		if (Sys.systemName() != "Windows") {
			expect(Sys.command("ln", ["-s", outside, root]) == 0, "cannot link the root");
			FileTree.removeAll(root).unwrap();
			expect(!FileSystem.exists(root) && FileSystem.exists(kept), "removing a link leaves what it points to");
		}
		// Read-only entries, as Git writes its objects: POSIX deletes them, and Windows only once the attribute is cleared.
		var objects = Path.join([root, "objects"]),
			object = Path.join([objects, "object"]),
			empty = Path.join([root, "empty"]),
			linked = Path.join([outside, "linked"]);
		for (directory in [root, objects, empty])
			FileSystem.createDirectory(directory);
		File.saveContent(object, "object");
		File.saveContent(linked, "linked");
		var windows = Sys.systemName() == "Windows",
			native = (path:String) -> StringTools.replace(path, "/", "\\"),
			link = Path.join([objects, "linked"]);
		expect((windows ? Sys.command("cmd", ["/c", "mklink", "/H", native(link), native(linked)]) : Sys.command("ln",
			[linked, link])) == 0, "cannot make a hard link");
		for (path in [object, linked, empty])
			expect((windows ? Sys.command("attrib", ["+R", native(path)]) : Sys.command("chmod",
				[path == empty ? "555" : "444", path])) == 0, 'cannot make $path read-only');
		FileTree.removeAll(root).unwrap();
		expect(!FileSystem.exists(root), "a tree holding read-only files and directories is removed");
		expect((FileSystem.stat(linked).mode & 0x80) == 0,
			"removing a hard link leaves the file's other names read-only");
		if (windows)
			expect(Sys.command("attrib", ["-R", native(linked)]) == 0, "cannot make the file writable");
		FileTree.removeAll(root).unwrap();
		FileTree.removeAll(outside).unwrap();
		expect(!FileSystem.exists(outside), "a tree is removed whole, and a missing one is no error");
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
		FileTree.removeAll(root).unwrap();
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
		FileTree.removeAll(root).unwrap();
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
		File.saveContent(Path.join([home, Sdk.MANIFEST]), '[roots]\nstdlib = "stdlib"\n');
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
		FileTree.removeAll(root).unwrap();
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
		FileTree.removeAll(root).unwrap();

		// Scoped package-name flat layout: `[package] name = "app"`, `sourceRoots = ["src"]`, `entry = "app.Main"` -> `src/Main.hx`.
		var flatRoot = temporaryDirectory("live-entry-points-flat");
		writePackage(flatRoot, '{"version":1,"package":{"name":"app"},"entry":"app.Main","sourceRoots":["src"]}', []);
		var flatProject = ProjectDiscovery.discover(Path.join([flatRoot, "haxeon.toml"])),
			flatMain = Path.join([flatRoot, "src", "Main.hx"]);
		function missingFlat(source:Null<String>):String {
			if (source != null) {
				ensureDirectory(Path.directory(flatMain));
				File.saveContent(flatMain, source);
			}
			return LiveHostBuild.missingEntryPoints(flatProject).join(",");
		}
		expect(missingFlat(null) == all, "a flat scoped project without src/Main.hx has none of the entry points");
		expect(missingFlat('package app;\nclass Main {\n\tstatic function main() {}\n\t$points}\n') == "",
			"a flat scoped project's src/Main.hx with all live entry points can be patched live");
		expect(missingFlat('package app;\nclass Main {\n\tstatic function main() {}\n\t${StringTools.replace(points, "tick", "step")}}\n')
			== "tick", "a flat scoped project's src/Main.hx without tick reports tick as missing");
		expect(missingFlat('class Main {\n\tstatic function main() {}\n\t$points}\n') == all,
			"a flat src/Main.hx declaring no package is module Main, not app.Main");
		expect(missingFlat('package other;\nclass Main {\n\tstatic function main() {}\n\t$points}\n') == all,
			"a flat src/Main.hx declaring another package is not app.Main");
		FileTree.removeAll(flatRoot).unwrap();

		// Explicit `rootPackage` flat and nested-under-prefix layouts (even with `scopeSourceRoots = false`).
		var rooted = temporaryDirectory("live-entry-points-root-package");
		writePackage(rooted,
			'{"version":1,"package":{"name":"studio"},"rootPackage":"acme.studio","scopeSourceRoots":false,"entry":"acme.studio.Main","sourceRoots":["src"]}',
			[]);
		var rootedProject = ProjectDiscovery.discover(Path.join([rooted, "haxeon.toml"])),
			rootedMain = Path.join([rooted, "src", "Main.hx"]);
		ensureDirectory(Path.directory(rootedMain));
		File.saveContent(rootedMain, 'package acme.studio;\nclass Main {\n\tstatic function main() {}\n\t$points}\n');
		expect(LiveHostBuild.missingEntryPoints(rootedProject).join(",") == "",
			"rootPackage flat src/Main.hx resolves acme.studio.Main regardless of scopeSourceRoots");
		File.saveContent(rootedMain,
			'package acme.studio;\nclass Main {\n\tstatic function main() {}\n\t${StringTools.replace(points, "close", "finish")}}\n');
		expect(LiveHostBuild.missingEntryPoints(rootedProject).join(",") == "close",
			"rootPackage flat src/Main.hx reports missing entry points");
		FileTree.removeAll(rooted).unwrap();

		var rootedSub = temporaryDirectory("live-entry-points-root-package-sub");
		writePackage(rootedSub,
			'{"version":1,"package":{"name":"studio"},"rootPackage":"acme.studio","entry":"acme.studio.app.Main","sourceRoots":["src"]}',
			[]);
		var rootedSubProject = ProjectDiscovery.discover(Path.join([rootedSub, "haxeon.toml"])),
			rootedSubMain = Path.join([rootedSub, "src", "app", "Main.hx"]);
		ensureDirectory(Path.directory(rootedSubMain));
		File.saveContent(rootedSubMain,
			'package acme.studio.app;\nclass Main {\n\tstatic function main() {}\n\t$points}\n');
		expect(LiveHostBuild.missingEntryPoints(rootedSubProject).join(",") == "",
			"rootPackage subpackage src/app/Main.hx resolves acme.studio.app.Main");
		FileTree.removeAll(rootedSub).unwrap();

		// Without `rootPackage` and with `scopeSourceRoots = false`, `src/Main.hx` is not `app.Main`.
		var unscoped = temporaryDirectory("live-entry-points-unscoped");
		writePackage(unscoped,
			'{"version":1,"package":{"name":"app"},"scopeSourceRoots":false,"entry":"app.Main","sourceRoots":["src"]}',
			[]);
		var unscopedProject = ProjectDiscovery.discover(Path.join([unscoped, "haxeon.toml"])),
			unscopedMain = Path.join([unscoped, "src", "Main.hx"]);
		ensureDirectory(Path.directory(unscopedMain));
		File.saveContent(unscopedMain, 'package app;\nclass Main {\n\tstatic function main() {}\n\t$points}\n');
		expect(LiveHostBuild.missingEntryPoints(unscopedProject).join(",") == all,
			"an unscoped source root does not resolve app.Main from flat src/Main.hx");
		FileTree.removeAll(unscoped).unwrap();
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
					path.split("\\").join("/").removePrefix(root.split("\\").join("/") + "/")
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
		File.saveContent(main,
			text.slice(text.startIndex(), text.indexBefore(text.endIndex())) + (text.endsWith("x") ? "y" : "x"));
		expect(!WatchRun.same(files, WatchRun.snapshot(project)), "a same-size save right after a snapshot changes it");
		File.saveContent(main, text);
		File.saveContent(Path.join([root, "src", "Main.hx"]), "class Main { static function main() {} }
");
		expect(!WatchRun.same(files, WatchRun.snapshot(project)), "an edit changes the snapshot");
		FileTree.removeAll(root).unwrap();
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
			if (!line.isEmpty())
				kinds.push(haxe.Json.parse(line).kind);
		expect(kinds.join(",")
			== "rebuild-started,build-failed,rebuild-started,build-ok,reload,rebuild-started,build-failed",
			"the events file records each rebuild and its result: " + kinds.join(","));
		expect(Sys.getEnv(WatchEvents.ENVIRONMENT) == WatchEvents.pathFor(program),
			"the watched app learns the events file from its environment");
		FileSystem.deleteFile(WatchEvents.pathFor(program));
		FileTree.removeAll(root).unwrap();
	}
	#end

	/** Build output reaches the events file line by line, however a child process splits it, as one JSON object per line. */
	static function testWatchEventsFile():Void {
		var lines:Array<String> = [];
		OutputCapture.begin(line -> lines.push(line));
		OutputCapture.record("src/A.hx:4:2: E1005: Missing return\r\nsecond ");
		OutputCapture.record("half\n");
		BuildOutput.line("compiler: 12 ms");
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
			[for (line in File.getContent(path).split("\n")) if (!line.isEmpty()) haxe.Json.parse(line)];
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
			[for (line in File.getContent(path).split("\n")) if (!line.isEmpty()) haxe.Json.parse(line)];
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
		FileTree.removeAll(root).unwrap();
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
		FileTree.removeAll(root).unwrap();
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
		FileTree.removeAll(root).unwrap();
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
		FileTree.removeAll(root).unwrap();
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
		FileTree.removeAll(root).unwrap();
	}

	/**
	 * Native CMake/Ninja builds and HL Haxe compilation have no blocking edge between them, and with multiple workers a
	 * queue of compilation units must not starve a ready native process action.
	 */
	static function testNativeAndCompileOverlap():Void {
		var root = temporaryDirectory("native-compile-overlap");
		writePackage(Path.join([root, "lib"]),
			'{"version":1,"package":{"name":"lib"},"sourceRoots":["src"],"native":{"cmake":{"source":"native","target":"lib_native","library":"lib_native"}}}',
			["src/Lib.hx", "native/CMakeLists.txt"]);
		writePackage(Path.join([root, "app"]),
			'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"dependencies":{"lib":{"path":"../lib"}}}',
			["src/Main.hx"]);
		var project = ProjectDiscovery.discover(Path.join([root, "app", "haxeon.toml"])),
			env = new BuildEnvironment(project.root, Path.join([project.root, "build"])),
			plan = BuildPlanner.project(project, BuildIntent.Build, env.target, NativeArtifactDemand.Shared),
			execution = PlanLowerer.lower(plan, new LoweringContext(env, {
				project: project,
				output: Path.join([project.buildDirectory, "host", "main.hl"]),
				compilerHome: sdk()
			})),
			compile = Needed.present(compilerAction(execution), "compile-project action"),
			compileDeps = [for (dep in compile.dependencies) dep.key()];
		for (dep in compileDeps)
			expect(!StringTools.startsWith(dep, "native-cmake-"),
				'HL compile-project must not wait on native CMake action "$dep"');
		var cmakeActions = [
			for (item in execution.actions)
				if (StringTools.startsWith(item.id.key(), "native-cmake-")) item
		];
		expect(cmakeActions.length >= 2, "expected native CMake configure and build actions in lowered plan");
		expect(cli.AppRunner.nativeTargets(project).join(",") == "lib_native",
			"AppRunner.nativeTargets must return the project's native CMake targets");

		// With 2 workers and 2 ready compiler actions plus 1 ready native process action, the process action must overlap
		// with the first compiler instead of starving behind both compilers.
		var marker = Path.join([root, "native-started"]),
			overlapped = false,
			windows = Sys.systemName() == "Windows",
			waitForMarker = () -> {
				var deadline = Sys.time() + 1.5;
				while (Sys.time() < deadline) {
					if (FileSystem.exists(marker))
						return true;
					Sys.sleep(0.01);
				}
				return FileSystem.exists(marker);
			},
				unitA = ExecutionAction.create(new ActionId("compile-unit:a"), [], [], [], "unit A",
				Compiler("fixture-a", [], root, new Map(), () -> {
					if (waitForMarker())
						overlapped = true;
					return 0;
				}), new ActionFlags().delegated()),
					unitB = ExecutionAction.create(new ActionId("compile-unit:b"), [], [], [], "unit B",
					Compiler("fixture-b", [], root, new Map(), () -> {
			if (waitForMarker())
				overlapped = true;
			return 0;
		}), new ActionFlags().delegated()),
			nativeCmd = windows ? Sys.executablePath() : "sh",
			nativeArgs = windows ? ["--version"] : [
				"-c",
				'echo ok > "${marker}"'
			],
			nativeProc = ExecutionAction.create(new ActionId("native-cmake-configure:lib"), [], [], [], "configure",
			Process(nativeCmd, nativeArgs, root, new Map()), new ActionFlags().delegated());
		var execResult = new Executor(env, 2, _ -> {}).execute(new ExecutionPlan([unitA, unitB, nativeProc]));
		expect(execResult.exitCode == 0, "overlap execution must succeed");
		if (!windows)
			expect(overlapped && FileSystem.exists(marker),
				"with 2 workers, a ready native process action must not starve behind 2 ready compiler actions");
		FileTree.removeAll(root).unwrap();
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
			return File.getContent(counter).byteLength();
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
		expect(configure(before) == 0 && runs() == 15 && !File.getContent(cache).contains("elsewhere"),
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
		FileTree.removeAll(slowOutput).unwrap();
		var holder = holding(reported, started);
		expect(runSlow(reported, started, ["HAXEON_LOCK_BUSY" => busy]) == 0 && FileSystem.exists(busy),
			"a held lock is reported to the executor rather than waited for");
		expect(runSlow(reported, started, ["HAXEON_LOCK_WAIT_ONLY" => "1"]) == 0 && FileSystem.exists(slowOutput),
			"a wait-only run returns once the other build is done");
		holder.wait();
		expect(runs() == 17, "neither the report nor the wait runs the step");
		#end
		FileTree.removeAll(root).unwrap();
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
			return File.getContent(counter).byteLength();
		function recorded():String
			return StringTools.trim(File.getContent(mark));
		expect(run(true) == 0 && runs() == 1 && StringTools.startsWith(recorded(), "1 "),
			'a failed probe does not fail the build, and its mark records the failure: ${recorded()}');
		expect(run(true) == 0 && runs() == 2, "a failed probe leaves nothing to skip to");
		expect(run(false) == 0 && runs() == 3 && recorded() == "0 " + version,
			'a successful probe records the CMake version that ran it: ${recorded()}');
		expect(run(false) == 0 && runs() == 3, "a successful probe is not repeated");
		expect(File.getContent(initialCache).contains('set(SECOND [==[two]==] CACHE STRING "")'),
			"the probe writes the initial cache from its entries");

		var restore = NamedMains.keeping(["HAXEON_NATIVE_CACHE"]);
		Sys.putEnv("HAXEON_NATIVE_CACHE", Path.join([root, "cache"]));
		var environment = new BuildEnvironment(root, Path.join([root, "build"])),
			cacheRoot = NativeCache.root(sdk(), environment);
		restore();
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
		expect([for (name in FileSystem.readDirectory(Path.directory(marker))) if (name.contains(".unusable-"))
			name].length == 0,
			"a forgotten probe's mark leaves no copy behind");
		File.saveContent(marker, "0 " + version + "\n");
		lowered();
		expect(FileSystem.exists(marker), "lowering keeps a successful probe of this CMake version");
		FileTree.removeAll(root).unwrap();
	}

	/**
		Windows: a tree configured for the first time with the probe's seed takes the probe's compiler and runs no compiler
		detection of its own; a seed from another CMake version is not used.
	 **/
	static function testSeededTreeSkipsDetection():Void {
		if (Sys.systemName() != "Windows" || !cmakeAvailable()
			|| !build.native.MsvcEnvironment.ensure(TargetArch.X64))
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
					return StringTools.trim(line.splitOnce("=")?.after ?? line);
			return null;
		}
		function detected(tree:String):Bool {
			var log = Path.join([tree, "CMakeFiles", "CMakeConfigureLog.yaml"]);
			return FileSystem.exists(Path.join([tree, "CMakeFiles", version, "CompilerIdC"]))
				|| (FileSystem.exists(log) && File.getContent(log).contains("Detecting C compiler ABI info"));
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
		FileTree.removeAll(root).unwrap();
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
				nativeCache: () -> Path.join([root, "cache"])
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
		expect(direct != null && direct.description.contains(layout.packageRoot("app"))
			&& !direct.description.contains(layout.packageRoot("kept"))
			&& !direct.description.contains(foreign),
			"only directories of packages the plan does not write are pruned");
		expect(direct != null
			&& direct.description.contains("no longer published to " + layout.packageRoot("lost")),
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
				if ([for (output in action.outputs) if (output.startsWith(layout.packageRoot("lost"))) output].length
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
			case Compiler(_, _, _, _, _) | InProcess(_, _): throw "the prune step is a process";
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
		FileTree.removeAll(root).unwrap();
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
				nativeCache: () -> Path.join([root, "cache"])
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
		var probed = Sys.systemName() == "Windows" && build.native.MsvcEnvironment.ensure(TargetArch.X64)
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
		FileTree.removeAll(root).unwrap();
	}

	/** The checkout's copy of a script in `cmake/`, the one under test, rather than an SDK's copy of it. */
	static function checkoutScript(name:String):String {
		var checkout = Path.join([Sys.getCwd(), "cmake", name]);
		return FileSystem.exists(checkout) ? checkout : Path.join([Sdk.cmakeDirectory(sdk()), name]);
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
		var restore = NamedMains.keeping(["HAXEON_ARTIFACT_CACHE"]);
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
		FileTree.removeAll(cache).unwrap();
		FileTree.removeAll(firstRoot).unwrap();
		FileTree.removeAll(secondRoot).unwrap();
		restore();
	}

}

/** What is written to it, kept. */
private class CollectedBytes implements std.io.Writer {
	public final bytes = new std.bytes.BytesBuffer();

	public function new() {}

	function writeRange(buffer:std.bytes.Bytes, offset:Int, length:Int):Result<Void, std.io.IoError> {
		bytes.addBytes(buffer, offset, length);
		return Ok();
	}
}

/** A stream of the bytes given. */
private class BytesSource implements std.io.Reader {
	final source:std.bytes.Bytes;
	var at = 0;

	public function new(source:std.bytes.Bytes)
		this.source = source;

	function readRange(buffer:std.bytes.Bytes, offset:Int, length:Int):Result<Int, std.io.IoError> {
		var count = source.length - at < length ? source.length - at : length;
		buffer.blit(offset, source, at, count);
		at += count;
		return Ok(count);
	}
}
