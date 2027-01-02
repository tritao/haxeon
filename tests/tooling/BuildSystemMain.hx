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
import compiler.core.DynamicJson;
import compiler.core.InputsLine;
import compiler.core.Paths;
import compiler.core.ReportStyle;
import compiler.core.ResponseFile;
import compiler.core.UsageError;
import compiler.core.Verbosity;
import compiler.driver.CompilerArguments;
import compiler.protocol.CompilerServerProtocol;
import compiler.protocol.CompilerServerResponses;
import driver.NamedMains;
import lint.LintCommand;
import platform.BuildOutput;
import platform.HostFiles;
import platform.HostSystem;
import platform.OutputCapture;
import platform.ProcessRunner;
import platform.ProcessStatus;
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
import runtime.NumberText;
import runtime.ValueText;
import std.Exception;
import std.bytes.Bytes;
import std.fs.FileTree;
import std.fs.Files;
import std.fs.PublishedFile;
import std.process.Command;
import std.process.Environment;
import std.regex.Regex;
import std.thread.Mutex;
import std.thread.Semaphore;
import std.thread.Thread;
import std.time.Clock;
#if (target.threaded && !eval)
#end

class BuildSystemMain {
	static function main():Void {
		// testWatchBuildsSavesMadeDuringABuild launches this program as its watched app.
		var args = Environment.arguments();
		if (args.length == 2 && args[0] == "--watch-test-app") {
			Clock.sleep(NumberText.parseFloat(args[1]));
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
		testCompilerInputRows();
		testPersistentDigestCache();
		testDigestStore();
		testDerivedDigests();
		testSourceTreeSnapshot();
		testNoopReceipt();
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
		testPinnedToolInstall();
		testReplaceFile();
		testCMakeInvocation();
		testRootPackage();
		println("PASS: build model, executor, fingerprints, watch, target toolchains, and demand-driven native outputs");
		restore();
	}

	static function testZigToolchain():Void {
		var restore = NamedMains.keeping(["HAXEON_ZIG_HOME"]);
		var dir = temporaryDirectory("zig-toolchain");
		Environment.setVariable("HAXEON_ZIG_HOME", dir);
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
			HostFiles.writeText(zigExe, "#!/bin/sh\necho 0.14.1\n");
			expect(build.native.ZigToolchain.isInstalled(sdk()), "present zig binary must report installed");
			var wrappers = build.native.ZigToolchain.ensureWrappers(sdk());
			expect(wrappers != null, "ensureWrappers must return wrappers when zig exists");
			if (wrappers != null) {
				expect(HostFiles.exists(wrappers.cc), "zig-cc wrapper must exist");
				expect(HostFiles.exists(wrappers.cxx), "zig-cxx wrapper must exist");
				expect(HostFiles.exists(wrappers.ar), "zig-ar wrapper must exist");
				expect(HostFiles.exists(wrappers.ranlib), "zig-ranlib wrapper must exist");
				expect(HostFiles.exists(wrappers.nm), "zig-nm wrapper must exist");
				expect(HostFiles.exists(wrappers.objcopy), "zig-objcopy wrapper must exist");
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

	/** A download is checked, unpacked and swapped into place; a wrong checksum installs nothing. */
	static function testPinnedToolInstall():Void {
		if (platform.HostSystem.isWindows())
			return;
		var directory = temporaryDirectory("pinned-tool"),
			packed = Paths.join([directory, "tool-1.0"]),
			archive = Paths.join([directory, "tool.tar.gz"]),
			root = Paths.join([directory, "installed", "tool"]);
		HostFiles.createDirectory(packed);
		HostFiles.writeText(Paths.join([packed, "bin"]), "new");
		expect(new std.process.Command("tar").args(["-czf", archive, "-C", directory, "tool-1.0"]).status()
			.unwrap().succeeded(), "tar must pack the test archive");
		HostFiles.createDirectory(root);
		HostFiles.writeText(Paths.join([root, "old"]), "old");
		function install(sha256:String):Void
			build.native.PinnedTool.install({
				label: null,
				urlVariable: "HAXEON_TEST_TOOL_URL",
				url: 'file://$archive',
				sha256: sha256,
				archive: Paths.join([directory, "download.tar.gz"]),
				root: root,
				topDir: "tool-1.0"
			});
		expectThrows(() -> install("0000"), "a wrong checksum must fail the installation");
		expect(HostFiles.exists(Paths.join([root, "old"])), "a wrong checksum must keep the installed tool");
		install(std.crypto.Sha256.digest(HostFiles.readBytes(archive)).toHex());
		expect(HostFiles.readText(Paths.join([root, "bin"])) == "new", "the archive's directory must become the root");
		expect(!HostFiles.exists(Paths.join([root, "old"])), "the earlier installation must be replaced");
		expect(HostFiles.readDirectory(directory).length == 3, "the download and its stage must be removed");
	}

	/** A replacement keeps the source's execute bit, and one that fails leaves no staged copy behind. */
	static function testReplaceFile():Void {
		var directory = temporaryDirectory("replace-file"),
			source = Paths.join([directory, "source"]),
			target = Paths.join([directory, "sub", "target"]);
		HostFiles.writeText(source, "one");
		std.fs.Files.setExecutable(source).unwrap();
		HostFiles.replaceFile(source, target);
		HostFiles.writeText(source, "two");
		HostFiles.replaceFile(source, target);
		expect(HostFiles.readText(target) == "two", "replaceFile must replace the destination");
		if (!platform.HostSystem.isWindows()) {
			expect(std.fs.Files.metadata(target).unwrap().isExecutable(), "replaceFile must keep the execute bit");
			var blocked = Paths.join([directory, "blocked"]);
			HostFiles.createDirectory(blocked);
			HostFiles.writeText(Paths.join([blocked, "inside"]), "");
			expectThrows(() -> HostFiles.replaceFile(source, blocked), "a directory cannot be replaced by a file");
			expect(!HostFiles.readDirectory(directory).exists(name -> name.startsWith("blocked.new-")),
				"a failed replacement must remove its staged copy");
		}
	}

	/** Every command that runs CMake says the same generator, compilers and ccache, and a tree does not keep another toolchain's. */
	static function testCMakeInvocation():Void {
		var restore = NamedMains.keeping(["HAXEON_ZIG_HOME", "HAXEON_TOOLCHAIN"]),
			directory = temporaryDirectory("cmake-invocation"),
			tree = Paths.join([directory, "tree"]),
			cache = Paths.join([tree, "CMakeCache.txt"]),
			linux = Target.parse("linux-x86_64");
		HostFiles.createDirectory(tree);
		try {
			Environment.setVariable("HAXEON_TOOLCHAIN", "");
			Environment.setVariable("HAXEON_ZIG_HOME", directory);
			HostFiles.writeText(build.native.ZigToolchain.executable(sdk()), "#!/bin/sh\necho 0.14.1\n");
			var plain = CMakeInvocation.forTree(linux, sdk(), [directory], true);
			expect(plain.generator.slice(0, 2).join(" ") == "-G Ninja", "a Ninja tree must name its generator");
			for (argument in plain.generator)
				if (argument.startsWith("-DCMAKE_MAKE_PROGRAM="))
					expect(Paths.isAbsolute(argument.removePrefix("-DCMAKE_MAKE_PROGRAM=")),
						"CMake must be told of a Ninja only by its path");
			expect(CMakeInvocation.forTree(linux, sdk(), [directory], false).generator.length == 0,
				"a tree without Ninja must keep CMake's generator");
			expect(!plain.toolchain.exists(argument -> argument.startsWith("-DCMAKE_C_COMPILER=")),
				"the compiler must be CMake's choice unless one is asked for");
			var windows = CMakeInvocation.forTree(Target.parse("windows-x86_64-msvc"), sdk(), [directory], true);
			expect(windows.toolchain.contains("-DCMAKE_C_COMPILER=cl")
				&& windows.toolchain.contains("-DCMAKE_CXX_COMPILER=cl"),
				"Ninja on Windows must build with MSVC");
			for (invocation in [plain, windows]) {
				var launched =
					invocation.toolchain.exists(argument -> argument.startsWith("-DCMAKE_C_COMPILER_LAUNCHER="));
				// Windows has no base directory (`NativeCompilerCache.environment`).
				expect(launched == invocation.environment.exists("CCACHE_NOHASHDIR"),
					"a tree compiled through ccache must have ccache's environment");
			}
			expect(CMakeInvocation.forCompiler("clang-cl", sdk(),
				[directory]).toolchain.contains("-DCMAKE_C_COMPILER=clang-cl"),
				"a named compiler must be the one used");
			Environment.setVariable("HAXEON_TOOLCHAIN", "zig");
			var zig = CMakeInvocation.forTree(linux, sdk(), [directory], true);
			for (invocation in [zig, CMakeInvocation.forCompiler(null, sdk(), [directory])])
				expect(invocation.toolchain.exists(argument -> argument.contains("zig-cc")),
					"HAXEON_TOOLCHAIN=zig must reach every tree");
			var setting = "-DCMAKE_C_COMPILER=",
				zigCompiler = [
					for (argument in zig.toolchain)
						if (argument.startsWith(setting)) argument.removePrefix(setting)
				][0];
			for (configured in [
				{compiler: "/usr/bin/cc", kept: plain, dropped: zig},
				{compiler: zigCompiler, kept: zig, dropped: plain}
			]) {
				HostFiles.writeText(cache, 'CMAKE_C_COMPILER:FILEPATH=${configured.compiler}\n');
				configured.kept.discardCacheOfOtherToolchain(tree);
				expect(HostFiles.exists(cache),
					'a tree of ${configured.compiler} must be kept for the same toolchain');
				configured.dropped.discardCacheOfOtherToolchain(tree);
				expect(!HostFiles.exists(cache),
					'a tree of ${configured.compiler} must not be kept for another toolchain');
			}
			var environment = new BuildEnvironment(directory, tree, BuildProfile.Debug, linux),
				probe = () -> NativeCache.toolchainProbe(directory, new TargetLayout(environment), environment, [],
					"ninja").key;
			var withZig = probe();
			Environment.setVariable("HAXEON_TOOLCHAIN", "");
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
			lib = Paths.join([root, "acme-ui"]),
			app = Paths.join([root, "app"]);
		writePackage(lib,
			'{"version":1,"package":{"name":"acme-ui"},"sourceRoots":["src","extras"],"unscopedSourceRoots":["extras"],"scopeSourceRoots":false,"rootPackage":"acme.ui"}',
			["src/Widget.hx", "src/layout/Box.hx", "src/acme/ui/Legacy.hx", "extras/Helper.hx"]);
		HostFiles.writeText(Paths.join([lib, "src/Widget.hx"]),
			"package acme.ui;\n\nimport acme.ui.layout.Box;\n\nclass Widget {\n\tpublic static function label():String {\n\t\treturn \"widget:\" + Box.size();\n\t}\n}\n");
		HostFiles.writeText(Paths.join([lib, "src/layout/Box.hx"]),
			"package acme.ui.layout;\n\nclass Box {\n\tpublic static function size():Int {\n\t\treturn 42;\n\t}\n}\n");
		HostFiles.writeText(Paths.join([lib, "src/acme/ui/Legacy.hx"]),
			"package acme.ui;\n\nclass Legacy {\n\tpublic static final tag = \"legacy\";\n}\n");
		HostFiles.writeText(Paths.join([lib, "extras/Helper.hx"]),
			"class Helper {\n\tpublic static final ok = true;\n}\n");

		writePackage(app,
			'{"version":1,"package":{"name":"demo-app"},"entry":"Main","sourceRoots":["src"],"scopeSourceRoots":false,"rootPackage":"demo.app","dependencies":{"acme-ui":{"path":"../acme-ui"}}}',
			["src/Main.hx"]);
		HostFiles.writeText(Paths.join([app, "src/Main.hx"]),
			"package demo.app;\n\nimport acme.ui.Widget;\n\nclass Main {\n\tpublic static function main():Void {\n\t\tSys.println(Widget.label());\n\t}\n}\n");

		var project = ProjectDiscovery.discover(Paths.join([app, "haxeon.toml"])),
			layout = new TargetLayout(new BuildEnvironment(project.root, Paths.join([project.root, "build"]))),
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
		var env = new BuildEnvironment(project.root, Paths.join([project.root, "build"])),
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
				nativeCache: () -> throw new Exception("asked for the native cache")
			}));

		// 5. LintCommand resolves imports across rootPackage (both own and path dependency).
		var widgetPath = Paths.join([lib, "src/Widget.hx"]),
			appMainPath = Paths.join([app, "src/Main.hx"]),
			unusedPath = Paths.join([app, "src/UnusedCheck.hx"]);
		expect(LintCommand.run([widgetPath]) == 0,
			"lint must accept used rootPackage import acme.ui.layout.Box");
		expect(LintCommand.run([appMainPath]) == 0,
			"lint must accept used dependency rootPackage import acme.ui.Widget");
		HostFiles.writeText(unusedPath,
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
		var project = ProjectDiscovery.discover(Paths.join([root, "haxeon.toml"]));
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
							if (Paths.withoutDirectory(output)
							== prefix + name + environment.toolchain.sharedLibrarySuffix) output
					].length == 1, "aggregate outputs must use the target's real library filenames");
				expect(!action.outputs.join("\n").contains(".hdll"),
					"aggregate outputs must not include a synthetic HDLL");
				for (output in action.outputs) {
					ensureDirectory(Paths.directory(output));
					HostFiles.writeText(output, "library");
				}
				expect(ActionFingerprint.outputsExist(action), "all declared outputs complete the action");
				HostFiles.deleteFile(action.outputs[1]);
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
		if (HostSystem.systemName() != "Windows") {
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
		expect(!HostFiles.exists(response), "the response file is removed after the launch");
		var threw = false;
		try
			ResponseFile.launch(long, arguments -> {
				response = arguments[0].removePrefix("@");
				throw new Exception("could not start");
			})
			catch (_:Exception)
				threw = true;
		expect(threw && !HostFiles.exists(response), "the response file is removed when the launch fails");
		expect(expandFails("@" + response), "a missing response file is a usage error");

		var root = temporaryDirectory("response-file"), file = root + "/a file with spaces.rsp";
		HostFiles.writeText(file, "--define=crlf\r\n\r\nsrc/Main.hx");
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
				() -> throw new Exception("Could not start hl.exe: too long")));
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
		HostFiles.writeText(directory, "wrong kind");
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
			wasm64Error = ValueText.of(error);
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
			environment = new BuildEnvironment(root, Paths.join([root, "build"]), BuildProfile.Debug, android),
			layout = new TargetLayout(environment);
		expect(layout.targetDirectory() == "android-arm64" && layout.packageRoot("foo").contains("android-arm64"),
			"non-host artifacts should be isolated by target");
		var msvcToolchain = new NativeToolchain(new BuildEnvironment(root, Paths.join([root, "build-msvc"]),
			BuildProfile.Debug, windows)),
			gnuWindows = Target.parse("windows-x86_64-gnu"),
			gnuToolchain = new NativeToolchain(new BuildEnvironment(root, Paths.join([root, "build-gnu"]),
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
			return new NativeToolchain(new BuildEnvironment(root, Paths.join([root, "build-linux"]), BuildProfile.Debug,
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
		var hooks = Paths.join([build.HashLinkPath.libraryDirectory(home), "libhlprof_hooks.a"]),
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
			environment = new BuildEnvironment(root, Paths.join([root, "build"])),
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
			environment = new BuildEnvironment(root, Paths.join([root, "build"])),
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
		Environment.setVariable(name, "original value");
		var saved = Environment.variable(name);
		Environment.setVariable(name, "a replacement long enough to need new storage for the variable");
		expect(saved == "original value",
			'a value read through ProcessRunner should outlive the variable being set again, got "$saved"');
		Environment.setVariable(name, "original value");
		// HashLink itself is a program that is sure to start on Windows, where cmd's quoting rules get in the way.
		var windows = HostSystem.systemName() == "Windows",
			status = ProcessRunner.run(windows ? Environment.executablePath().toString() : "sh",
				windows ? ["--version"] : ["-c", "exit 0"], null, [name => "launch override"],
				false);
		expect(status == 0, 'the launch should succeed, got $status');
		expect(Environment.variable(name) == "original value",
			"a launch should restore the variable it overrode");
		restore();
	}

	static function testIndependentProcessActionsRunConcurrently():Void {
		if (HostSystem.systemName() != "Linux" && HostSystem.systemName() != "Mac")
			return;
		var root = temporaryDirectory("parallel-processes"),
			environment = new BuildEnvironment(root, Paths.join([root, "build"])),
			leftStarted = Paths.join([root, "left.started"]),
			rightStarted = Paths.join([root, "right.started"]),
			leftDone = Paths.join([root, "left.done"]),
			rightDone = Paths.join([root, "right.done"]),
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
		expect(result.exitCode == 0 && HostFiles.exists(leftDone) && HostFiles.exists(rightDone),
			'independent external process actions should overlap on host targets (exit ${result.exitCode}, action statuses ${[for (action in result.actions) action.exitCode].join(",")}, '
			+ 'markers: left=${HostFiles.exists(leftDone)}, right=${HostFiles.exists(rightDone)})');
		FileTree.removeAll(root).unwrap();
	}

	#if (target.threaded && !eval)
	static function testIndependentActionsRunConcurrently():Void {
		var root = temporaryDirectory("parallel"),
			environment = new BuildEnvironment(root, Paths.join([root, "build"])),
			mutex = new Mutex(),
			active = 0,
			peakActive = 0;
		var invoke = function():Int {
			mutex.acquire();
			active++;
			if (active > peakActive)
				peakActive = active;
			mutex.release();
			Clock.sleep(0.15);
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
			environment = new BuildEnvironment(root, Paths.join([root, "build"])),
			slowFinished = false,
			slowFinishedWhenDependentStarted = true,
			slow = action("slow", [], "slow", () -> {
				Clock.sleep(0.4);
				slowFinished = true;
				0;
			}),
				quick = action("quick", [], "quick", () -> {
			Clock.sleep(0.02);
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
		if (HostSystem.systemName() == "Windows")
			return;
		var root = temporaryDirectory("jobserver"),
			server = Needed.present(JobServer.start(root, 2), "a job server on a host with FIFOs");
		expect(server.makeFlags.contains("--jobserver-auth=fifo:" + server.path),
			"clients find the pool through MAKEFLAGS");
		expect(server.acquire() && server.acquire(), "a pool of two tokens hands out two tokens");
		var third = false, finished = new Semaphore();
		Thread.spawn("test", function() {
			third = server.acquire();
			finished.release();
		});
		expect(!finished.tryAcquire(0.4), "a third acquire must block while both tokens are held");
		server.release();
		expect(finished.tryAcquire(5) && third, "releasing a token should wake the blocked acquire");
		server.release();
		server.release();
		expect(server.acquire() && server.acquire(), "returned tokens are usable again");
		var waiting = new Semaphore();
		Thread.spawn("test", function() {
			server.acquire();
			waiting.release();
		});
		expect(!waiting.tryAcquire(0.2), "an acquire with every token held must block");
		if (server != null)
			server.stop();
		expect(waiting.tryAcquire(5), "stopping the server should let a blocked acquire leave");
		expect(!server.acquire(), "a stopped server hands out no tokens");
		server.release();
		expect(!HostFiles.exists(Needed.present(server, "server").path), "stopping the server removes its FIFO");
		FileTree.removeAll(root).unwrap();
	}

	static function testExecutorSharesJobServerTokens():Void {
		if (HostSystem.systemName() == "Windows")
			return;
		var root = temporaryDirectory("jobserver-executor"),
			environment = new BuildEnvironment(root, Paths.join([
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
				Clock.sleep(0.1);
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
			environment = new BuildEnvironment(root, Paths.join([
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
				Clock.sleep(0.05);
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
		expect(std.crypto.Sha256.digest(Bytes.ofString("")).toHex()
			== "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
			"empty content digest must retain the canonical lowercase SHA-256 identity");
		expect(std.crypto.Sha256.digest(Bytes.ofString("abc")).toHex()
			== "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
			"content digest must preserve the published SHA-256 test vector");
		var root = temporaryDirectory("fingerprints"),
			buildRoot = Paths.join([root, "build"]),
			source = Paths.join([root, "source.c"]),
			includeDirectory = Paths.join([root, "include"]),
			header = Paths.join([includeDirectory, "first.h"]),
			output = Paths.join([root, "artifact"]);
		HostFiles.createDirectory(includeDirectory);
		HostFiles.writeText(source, "int value(void) { return 42; }\n");
		HostFiles.writeText(header, "#define VALUE 42\n");
		var generatedDirectory = Paths.join([includeDirectory, "cmake-build-generated"]),
			toolsDirectory = Paths.join([includeDirectory, ".tools"]);
		HostFiles.createDirectory(generatedDirectory);
		HostFiles.createDirectory(toolsDirectory);
		HostFiles.writeText(Paths.join([generatedDirectory, "generated.o"]), "first generated output\n");
		HostFiles.writeText(Paths.join([toolsDirectory, "tool.bin"]), "first installed tool\n");
		HostFiles.writeText(output, "artifact\n");
		var digests = new build.execution.ContentDigestCache();
		expect(digests.file(source) == std.crypto.Sha256.digest(HostFiles.readBytes(source)).toHex(),
			"memoized digests preserve SHA-256 identity");
		HostFiles.writeText(source, "int value(void) { return 420; }\n");
		expect(digests.file(source) == std.crypto.Sha256.digest(HostFiles.readBytes(source)).toHex(),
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
		HostFiles.writeText(Paths.join([generatedDirectory, "generated.o"]), "changed generated output\n");
		HostFiles.writeText(Paths.join([toolsDirectory, "tool.bin"]), "changed installed tool\n");
		expect(ActionFingerprint.compute(actionValue, buildRoot, environment.target.toString(), []) == baseline,
			"generated build and tool directories should not invalidate source inputs");
		var renamedHeader = Paths.join([includeDirectory, "renamed.h"]);
		HostFiles.rename(header, renamedHeader);
		expect(ActionFingerprint.compute(actionValue, buildRoot, environment.target.toString(), []) != baseline,
			"renamed headers should invalidate a directory input");
		HostFiles.writeText(source, "int value(void) { return 43; }\n");
		expect(ActionFingerprint.compute(actionValue, buildRoot, environment.target.toString(), []) != baseline,
			"changed source contents should invalidate the action");

		var compilerOutput = Paths.join([root, "compiled.hl"]),
			compilerInvocations = 0,
			compilerAction = new ExecutionAction(new ActionId("compile-haxe"), [], [source], [compilerOutput],
				"compile Haxe",
				Compiler("haxeon-compiler", [
					"--target=hl",
					"--entry=Main"
				], root, new Map(), () -> {
					compilerInvocations++;
					HostFiles.writeText(compilerOutput, "compiled\n");
					return 0;
				}));
		var firstCompile = new Executor(environment, 1, _ -> {}).execute(new ExecutionPlan([compilerAction])),
			secondCompile = new Executor(environment, 1, _ -> {}).execute(new ExecutionPlan([compilerAction]));
		expect(firstCompile.exitCode == 0 && !firstCompile.actions[0].skipped && secondCompile.exitCode == 0
			&& secondCompile.actions[0].skipped
			&& compilerInvocations == 1,
			"unchanged compiler actions with existing outputs should be skipped");
		var discovered = Paths.join([root, "Discovered.hx"]), report = compilerOutput + ".inputs.tsv";
		HostFiles.writeText(discovered, "first");
		var reportedAction = new ExecutionAction(new ActionId("compile-discovered"), [], [source], [
			compilerOutput,
			report
		], "compile discovered Haxe",
			Compiler("haxeon-compiler", ["--inputs-output=" + report], root, new Map(), () -> {
				compilerInvocations++;
				HostFiles.writeText(compilerOutput, HostFiles.readText(discovered));
				HostFiles.writeText(report,
					InputsLine.write("Discovered", discovered,
					std.crypto.Sha256.digest(HostFiles.readBytes(discovered)).toHex())
					+ InputsLine.write("Generated", "ffi/Generated.hx", "generated digest"));
				return 0;
			}));
		function executeReported() return new Executor(environment, 1,
			_ -> {}).execute(new ExecutionPlan([reportedAction]));
		expect(executeReported().exitCode == 0 && executeReported().actions[0].skipped,
			"discovered dependencies are cached after the first compile");
		HostFiles.writeText(discovered, "second");
		expect(!executeReported().actions[0].skipped && HostFiles.readText(compilerOutput) == "second",
			"editing an unlisted loaded module rebuilds the binary");
		expect(executeReported().actions[0].skipped, "rebuilt discovered inputs become clean");
		var compiledFingerprint = ActionFingerprint.compute(reportedAction, buildRoot, environment.target.toString(),
			[], null, true);
		HostFiles.writeText(discovered, "saved during compilation");
		expect(ActionFingerprint.compute(reportedAction, buildRoot, environment.target.toString(), [])
			!= compiledFingerprint,
			"an edit made after the compiler read a module must not be saved as clean");
		HostFiles.deleteFile(report);
		expect(!executeReported().actions[0].skipped, "missing dependency reports force compilation");
		FileTree.removeAll(root).unwrap();
	}

	static function testCompilerInputRows():Void {
		function written(rows:Array<Array<String>>, what:String) {
			var text = [for (row in rows) InputsLine.write(row[0], row[1], row[2])].join("");
			expect(DynamicJson.stringify(ActionFingerprint.compilerInputRows(text)) == DynamicJson.stringify(rows),
				'compiler input rows differ from the rows written: $what');
		}
		written([["Main", "/p/src/Main.hx", "ab"]], "one row");
		written([["Main", "/p/src/Main.hx", "ab"], ["Main:embed", "/p/q.sql", "cd"], ["g0.U1", "/p/src/g0/U1.hx", ""]],
			"several rows and an empty field");
		written([["A", "C:\\p\\t\\n\\A.hx", "ab"], ["B", "\\\\host\\share\\B.hx", "cd"]], "Windows paths");
		written([["A", "/p/a \"b\",[c] é/d.hx", "ab"]], "quotes, punctuation and Unicode in a path");
		written([["A", "/p/a\tb\nc\rd.hx", "ab"]], "separators in a path");
		written([["A", "/p/100%/%09%25%.hx", "ab"]], "percent signs in a path");
		written([], "no rows");
		expect(InputsLine.write("A", "C:\\p\\A.hx", "ab") == "A\tC:\\p\\A.hx\tab\n",
			"a Windows path is written as it is");
		for (broken in ["A\tb\tc", "A\tb\tc\nD\te"]) {
			var rejected = false;
			try
				ActionFingerprint.compilerInputRows(broken)
			catch (_:Exception)
				rejected = true;
			expect(rejected, 'a truncated inputs report must not be read as rows: $broken');
		}
		var short = ActionFingerprint.compilerInputRows("A\tb\n");
		expect(short.length == 1 && short[0].length == 2, "a row of another length is left for the caller to reject");
		for (level in [Verbosity.Quiet, Verbosity.Minimal, Verbosity.Normal, Verbosity.Detailed, Verbosity.Diagnostic])
			{
			var shown = ReportStyle.DEFAULT.withVerbosity(level),
				timed = ProjectBuild.timedReportStyle(shown).verbosity;
			expect(timed == (level == Verbosity.Diagnostic ? Verbosity.Diagnostic : Verbosity.Detailed),
				'--timings at ${level.name()} asks for phase reports, and pass reports only when asked for');
		}
	}

	static function testPersistentDigestCache():Void {
		var root = temporaryDirectory("persistent-digests"),
			source = Paths.join([root, "input.txt"]);
		HostFiles.writeText(source, "first contents
");
		// A store of its own: the clock this test moves would otherwise put its digests in the user's.
		var store = new DigestStore(Paths.join([root, "content-digests"])),
			cache = new ContentDigestCache(true, store),
			now = Clock.unixTime();
		cache.clock = () -> now;
		var first = cache.file(source);
		expect(first == std.crypto.Sha256.digest(HostFiles.readBytes(source)).toHex() && cache.hashes == 1,
			"a persistent cache hashes a file once");
		// Just written, so its timestamps are within the margin of the hash: the entry is racily clean and must not be trusted.
		HostFiles.writeText(source, "other contents
");
		var second = cache.file(source);
		expect(second == std.crypto.Sha256.digest(HostFiles.readBytes(source)).toHex() && second != first,
			"a same-size rewrite within the timestamp resolution must not return the stale digest");
		expect(cache.hashes == 2, "a racily clean entry is hashed again");
		// A clock far enough ahead makes the file old relative to the hash, so the entry is trusted from then on.
		now += 60.0;
		var third = cache.file(source);
		expect(third == second && cache.hashes == 3, "the lookup after the margin hashes once more and settles");
		expect(cache.file(source) == second && cache.file(source) == second && cache.hashes == 3,
			"a settled entry is served without reading the file");
		HostFiles.writeText(source, "a longer replacement
");
		expect(cache.file(source) == std.crypto.Sha256.digest(HostFiles.readBytes(source)).toHex()
			&& cache.hashes == 4, "a changed size invalidates a settled entry");
		// One cache per execution keeps its old behaviour: it trusts the signature without a margin.
		var local = new ContentDigestCache(false, new DigestStore(Paths.join([root, "local-digests"])));
		local.file(source);
		local.file(source);
		expect(local.hashes == 1, "a per-execution cache serves a freshly written file from memory");
		FileTree.removeAll(root).unwrap();
	}

	/** A value worked out from many files' contents is kept as one digest is, and by the same rule (`ContentDigestCache.derived`). */
	static function testDerivedDigests():Void {
		var root = temporaryDirectory("derived-digests"),
			storePath = Paths.join([root, "digests"]),
			paths = [for (index in 0...3) Paths.join([root, 'input-$index.txt'])],
			made = 0;
		for (index in 0...paths.length)
			HostFiles.writeText(paths[index], 'contents $index\n');
		function derive(cache:ContentDigestCache, inputs:String, files:Array<String>):String
			return cache.derived("a value", inputs, files, digests -> {
				made++;
				return std.crypto.Sha256.digest(Bytes.ofString([for (digest in digests) digest ?? "missing"].join(" ")))
					.toHex();
			});
		var now = Clock.unixTime() + 60.0, young = new ContentDigestCache(false, new DigestStore(storePath));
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
		HostFiles.writeText(paths[1], "longer contents\n");
		expect(derive(other, "one", paths) != value && made == 9, "a changed file makes the value again");
		var changedLast = new ContentDigestCache(false, new DigestStore(Paths.join([root, "unused"])));
		var asked = -1;
		expect(changedLast.derived("a value", "one", paths, _ -> "all", (index, digest) -> {
			asked = index;
			return digest;
		}) == std.crypto.Sha256.digest(HostFiles.readBytes(paths[asked])).toHex() && changedLast.hashes == 1,
			"one file can decide the value alone");
		for (path in paths)
			expect(HostFiles.status(path).changedMilliseconds <= HostFiles.status(paths[asked]).changedMilliseconds,
				"the file asked first is one that changed last");
		expect(changedLast.derived("a value", "one", paths, _ -> "all", (_, _) -> null) == "all",
			"a file that decides nothing leaves the value to all of them");
		function named(cache:ContentDigestCache):String
			return cache.derived("named", "the paths", paths, digests -> {
				made++;
				return std.crypto.Sha256.digest(Bytes.ofString([for (digest in digests) digest ?? "missing"].join(" ")))
					.toHex();
			}, null, true);
		var naming = new ContentDigestCache(false, new DigestStore(storePath));
		naming.clock = () -> Clock.unixTime() + 60.0;
		var kept = named(naming);
		expect(named(naming) == kept && made == 10, "a value whose inputs name the paths is kept");
		HostFiles.writeText(paths[0], "other contents of another length\n");
		expect(named(naming) != kept && made == 11, "a changed file makes a value whose inputs name the paths again");
		HostFiles.deleteFile(paths[2]);
		var without = derive(other, "one", paths);
		expect(derive(other, "one", paths) == without && made == 13, "a value of a missing file is never kept");
		FileTree.removeAll(root).unwrap();
	}

	/** A published file replaces the one before it as a rename does, whatever is at the destination. */
	static function testPublishedFile():Void {
		var root = temporaryDirectory("published-file"),
			from = Paths.join([root, "staged"]),
			to = Paths.join([root, "module"]);
		for (content in ["first", "second", ""]) {
			HostFiles.writeText(from, content);
			PublishedFile.replace(from, to);
			PublishedFile.startWriting(to);
			expect(HostFiles.readText(to) == content && !HostFiles.exists(from),
				"a published file takes the destination's name and leaves nothing under its own");
		}
		expectThrows(() -> PublishedFile.replace(from, to), "publishing a missing file fails");
		expect(HostFiles.readText(to) == "", "a failed publication leaves the destination as it was");
		PublishedFile.startWriting(from);
		var directory = Paths.join([root, "directory"]);
		HostFiles.createDirectory(directory);
		HostFiles.writeText(from, "staged");
		expectThrows(() -> PublishedFile.replace(from, directory), "a file is not published over a directory");
		expect(HostFiles.readText(from) == "staged" && HostFiles.isDirectory(directory),
			"a refused publication leaves both in place");
		FileTree.removeAll(root).unwrap();
	}

	/**
	 * A checkout's compiler sources are checked against the listing kept from the last build (`build.SourceTreeSnapshot`): it
	 * answers only while every directory and file is as it was, so each change to the trees gives the digest of the new ones.
	 */
	static function testSourceTreeSnapshot():Void {
		var root = temporaryDirectory("source-tree-snapshot"),
			home = Paths.join([root, "home"]),
			source = Paths.join([root, "compiler"]),
			nested = Paths.join([source, "nested"]),
			one = Paths.join([source, "A.hx"]),
			two = Paths.join([nested, "B.hx"]),
			storePath = Paths.join([root, "digests"]);
		HostFiles.createDirectory(Paths.join([home, "stdlib"]));
		HostFiles.writeText(Paths.join([home, Sdk.MANIFEST]), '[roots]\nstdlib = "stdlib"\n');
		HostFiles.createDirectory(nested);
		HostFiles.writeText(one, "class A {}\n");
		HostFiles.writeText(two, "class B {}\n");
		// A process of its own each time, with a clock far enough ahead that what is on disk has settled.
		function cache():ContentDigestCache {
			var made = new ContentDigestCache(false, new DigestStore(storePath)), now = Clock.unixTime() + 60.0;
			made.clock = () -> now;
			return made;
		}
		function digest():String {
			var digests = cache(), value = build.AotCompiler.sourcesDigest(home, source, digests);
			digests.save();
			return value;
		}
		// What the trees' digest is without anything kept.
		function fresh():String
			return build.AotCompiler.sourcesDigest(home, source,
				new ContentDigestCache(false, new DigestStore(Paths.join([root, "none-kept"]))));
		var last = digest();
		function changed(what:String):Void {
			var next = digest();
			expect(next != last && next == fresh(), 'the compiler sources\' digest follows $what');
			last = next;
			expect(digest() == last, 'the compiler sources\' digest stays after $what');
		}
		var unhashed = cache();
		expect(build.AotCompiler.sourcesDigest(home, source, unhashed) == last && unhashed.hashes == 0,
			"unchanged compiler sources are not read again");
		// The status change time is in whole seconds: let an edit fall in a later one than the snapshot's.
		Clock.sleep(1.1);
		var before = HostFiles.status(one);
		HostFiles.writeText(one, "class Z {}\n");
		expect(HostFiles.status(one).size == before.size, "the edit keeps the file's size");
		changed("a same-size edit");
		HostFiles.writeText(two, "class B { var x:Int; }\n");
		changed("an edit in a nested directory");
		Clock.sleep(1.1);
		HostFiles.writeText(Paths.join([nested, "C.hx"]), "class C {}\n");
		changed("an added file");
		Clock.sleep(1.1);
		HostFiles.deleteFile(Paths.join([nested, "C.hx"]));
		changed("a deleted file");
		Clock.sleep(1.1);
		HostFiles.rename(two, Paths.join([nested, "D.hx"]));
		changed("a renamed file");
		Clock.sleep(1.1);
		HostFiles.createDirectory(Paths.join([source, "added"]));
		HostFiles.writeText(Paths.join([source, "added", "E.hx"]), "class E {}\n");
		changed("an added directory");
		Clock.sleep(1.1);
		HostFiles.writeText(Paths.join([home, "stdlib", "F.hx"]), "class F {}\n");
		changed("an added standard library file");

		// A content input asked late enters the fingerprint as one given with the action does.
		function fingerprint(content:String):String
			return ActionFingerprint.compute(ExecutionAction.create(new ActionId("deferred"), [], [], [], "",
				ExecutionAction.ActionKind.InProcess([], () -> false),
				new ActionFlags().deferred(() -> content)), root, "host", []);
		expect(fingerprint("sources:one") != fingerprint("sources:two"),
			"a deferred content input enters the fingerprint");
		FileTree.removeAll(root).unwrap();
	}

	/**
	 * A build with nothing to do is answered from its receipt (`build.NoopReceipt`) only while everything it read is as it was:
	 * each change to the project, the toolchain or the command leaves the command to the full build.
	 */
	static function testNoopReceipt():Void {
		var root = temporaryDirectory("noop-receipt"),
			home = Paths.join([root, "home"]),
			checkout = Paths.join([root, "checkout"]),
			compiler = Paths.join([checkout, "src"]),
			app = Paths.join([root, "work", "app"]),
			manifest = Paths.join([app, "haxeon.toml"]),
			main = Paths.join([app, "src", "Main.hx"]),
			nested = Paths.join([app, "src", "nested"]),
			builtin = Paths.join([home, "stdlib", "F.hx"]),
			output = Paths.join([app, "build", "host", "main.hl"]),
			report = output + ".inputs.tsv",
			store = new DigestStore(Paths.join([root, "store", "digests"]));
		for (directory in [
			Paths.join([home, "stdlib"]),
			compiler,
			Paths.join([checkout, "bootstrap"]),
			nested,
			Paths.directory(output)
		])
			Files.createDirectory(directory).unwrap();
		HostFiles.writeText(Paths.join([home, Sdk.MANIFEST]),
			'source = "$checkout"\n[roots]\nstdlib = "stdlib"\n');
		HostFiles.writeText(builtin, "class F {}\n");
		HostFiles.writeText(Paths.join([compiler, "Compiler.hx"]), "class Compiler {}\n");
		HostFiles.writeText(Paths.join([checkout, "bootstrap", "compiler.hl"]), "compiler\n");
		HostFiles.writeText(manifest, 'version = 1\nentry = "Main"\n\n[package]\nname = "app"\n');
		HostFiles.writeText(main, "class Main {}\n");
		HostFiles.writeText(output, "module\n");
		HostFiles.writeText(report, 'Main\t$main\tdigest\nF\t$builtin\tdigest\n');
		var project = ProjectDiscovery.resolve(manifest),
			environment = BuildEnvironment.ofProject(project, BuildProfile.Release, Target.detectHost()),
			action = new ExecutionAction(new ActionId("compile-project:app"), [],
				[Paths.join([checkout, "bootstrap", "compiler.hl"])], [output, report], "compile",
				Compiler("compiler", ['--inputs-output=$report'], app, new Map(), () -> 0)),
			plan = new ExecutionPlan([action]),
			arguments = ["--project", app];
		ActionFingerprint.save(environment.buildRoot, action, "fingerprint");

		function receipt(?command:Array<String>):build.NoopReceipt
			return new build.NoopReceipt(home, app, command ?? arguments, store);
		// A command of its own, which looked at the files long after they were written.
		function record(?planned:ExecutionPlan):Void {
			var recording = receipt();
			recording.startedAt = Clock.unixTime() + 60.0;
			recording.record({
				name: "app",
				target: "host",
				mode: "development",
				output: output
			}, project, environment, planned ?? plan);
		}
		function answers():Bool
			return receipt().recall() != null;

		receipt().record({
			name: "app",
			target: "host",
			mode: "development",
			output: output
		}, project, environment, plan);
		expect(!answers(), "files changed just before a build are not trusted to its receipt");
		record(new ExecutionPlan([
			action,
			new ExecutionAction(new ActionId("ffi-import:app"), [], [], [], "import",
				ExecutionAction.ActionKind.InProcess([], () -> false))
		]));
		expect(!answers(), "a build of more than a compile has no receipt");
		record();
		if (HostSystem.isWindows()) {
			expect(receipt().recall() == null, "Windows does not record a no-op receipt");
			FileTree.removeAll(root).unwrap();
			return;
		}
		var summary = receipt().recall();
		expect(summary != null && summary.name == "app" && summary.output == output,
			"an unchanged project is answered from its receipt");

		// Times are whole seconds: each change falls in a later one than what was recorded.
		function invalidates(what:String, change:Void->Void):Void {
			record();
			expect(answers(), 'the receipt answers before $what');
			Clock.sleep(1.1);
			change();
			expect(!answers(), 'the receipt does not survive $what');
		}
		for (other in [
			["--project", app, "--build-mode", "release"],
			["--project", app, "--target", "wasm32"],
			["--project", app, "--plan"]
		])
			expect(receipt(other).recall() == null, 'another command (${other[2]}) has its own receipt');
		invalidates("a same-size edit of a source", () -> HostFiles.writeText(main, "class Mein {}\n"));
		invalidates("an added source",
			() -> HostFiles.writeText(Paths.join([app, "src", "Added.hx"]), "class Added {}\n"));
		invalidates("a deleted source", () -> HostFiles.deleteFile(Paths.join([app, "src", "Added.hx"])));
		invalidates("a source added in a nested directory",
			() -> HostFiles.writeText(Paths.join([nested, "N.hx"]), "class N {}\n"));
		invalidates("an edited manifest", () -> HostFiles.writeText(manifest, HostFiles.readText(manifest) + "\n"));
		invalidates("a new lockfile", () -> HostFiles.writeText(Paths.join([app, "haxeon.lock"]), ""));
		invalidates("a new enclosing workspace",
			() -> HostFiles.writeText(Paths.join([root, "work", "all.workspace.toml"]), "members = []\n"));
		HostFiles.deleteFile(Paths.join([root, "work", "all.workspace.toml"]));
		invalidates("an edited standard library file", () -> HostFiles.writeText(builtin, "class F { }\n"));
		invalidates("an edited compiler source",
			() -> HostFiles.writeText(Paths.join([compiler, "Compiler.hx"]), "class Compiler { }\n"));
		invalidates("an added compiler source",
			() -> HostFiles.writeText(Paths.join([compiler, "Pass.hx"]), "class Pass {}\n"));
		invalidates("another compiler builder",
			() -> HostFiles.writeText(Paths.join([checkout, "bootstrap", "compiler.hl"]), "newer compiler\n"));
		invalidates("a changed output", () -> HostFiles.writeText(output, "another module\n"));
		record();
		var restore = NamedMains.keeping(["CFLAGS"]);
		Environment.setVariable("CFLAGS", "-DCHANGED");
		expect(!answers(), "the receipt does not survive a changed environment variable");
		restore();
		invalidates("a deleted output", () -> HostFiles.deleteFile(output));
		FileTree.removeAll(root).unwrap();
	}

	static function testDigestStore():Void {
		var root = temporaryDirectory("digest-store"),
			source = Paths.join([root, "input.txt"]),
			unused = Paths.join([root, "unused.txt"]),
			other = Paths.join([root, "other.txt"]),
			storePath = Paths.join([root, "store", "content-digests"]);
		HostFiles.writeText(source, "first contents\n");
		HostFiles.writeText(unused, "unused\n");
		HostFiles.writeText(other, "other\n");
		// Just written: a hash now is within the margin of the file's times, so the store keeps nothing.
		var racy = new ContentDigestCache(false, new DigestStore(storePath));
		racy.file(source);
		racy.save();
		expect(!HostFiles.exists(storePath), "a digest of a file changed within the margin is not stored");
		// A clock far enough ahead makes the files old relative to the hash, as files last changed long ago are.
		var first = new ContentDigestCache(false, new DigestStore(storePath)), now = Clock.unixTime() + 60.0;
		first.clock = () -> now;
		var digest = first.file(source);
		first.file(unused);
		first.save();
		var second = new ContentDigestCache(false, new DigestStore(storePath));
		expect(second.file(source) == digest && second.hashes == 0,
			"another process reads a settled digest from the store without reading the file");
		HostFiles.writeText(source, "a longer replacement\n");
		var third = new ContentDigestCache(false, new DigestStore(storePath));
		expect(third.file(source) == std.crypto.Sha256.digest(HostFiles.readBytes(source)).toHex() && third.hashes == 1,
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
		HostFiles.writeText(storePath, "not a digest store\n");
		var corrupt = new ContentDigestCache(false, new DigestStore(storePath));
		expect(corrupt.file(source) == std.crypto.Sha256.digest(HostFiles.readBytes(source)).toHex()
			&& corrupt.hashes == 1,
			"an unreadable store is an empty one");
		// Parallel resolveAll produces identical digests in input order, deduplicates repeats, and persists settled entries.
		var batchDir = Paths.join([root, "batch"]),
			batchPaths:Array<String> = [],
			expected:Array<String> = [],
			batchStorePath = Paths.join([root, "store", "batch-digests"]);
		HostFiles.createDirectory(batchDir);
		for (i in 0...40) {
			var file = Paths.join([batchDir, 'file-$i.txt']),
				content = 'entry-$i-' + "".padStart(i * 17, "x");
			HostFiles.writeText(file, content);
			batchPaths.push(file);
			expected.push(std.crypto.Sha256.digest(Bytes.ofString(content)).toHex());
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
			var file = Paths.join([batchDir, i % 3 == 0 ? 'file-$i.txt' : 'more-$i.txt']),
				content = 'changed entry $i, longer';
			HostFiles.writeText(file, content + "".padStart(700, "y"));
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
			var file = Paths.join([batchDir, 'long-$i.txt']);
			if (i != 700)
				HostFiles.writeText(file, 'long $i');
			longPaths.push(file);
			longExpected.push(i == 700 ? null : std.crypto.Sha256.digest(Bytes.ofString('long $i')).toHex());
		}
		var long = new ContentDigestCache(false, new DigestStore(Paths.join([root, "store", "long-digests"]))),
			longResolved = long.resolveAll(longPaths),
			longMatch = longResolved.length == longExpected.length && long.hashes == 1099;
		for (i in 0...longExpected.length)
			if (longResolved[i] != longExpected[i])
				longMatch = false;
		expect(longMatch, "a long list keeps its digests in order, with a missing file left null");
		// Past its limit a store keeps the newest digests, those its process used, and its own.
		var fullPath = Paths.join([root, "store", "full-digests"]),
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
		var output = new CollectedBytes(), long = "".padStart(9000, "é");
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
		HostFiles.createDirectory(Paths.join([root, "directory"]));
		HostFiles.writeText(Paths.join([root, "file"]), "file");
		if (HostSystem.systemName() != "Windows")
			for (link => target in ["file-link" => "file", "broken-link" => "missing", "directory-link" => "directory"])
				expect(ProcessStatus.run("ln", ["-s", target, Paths.join([root, link])]) == 0, 'cannot link $link');
		// A link in the tree is deleted, not what it points to.
		var outside = temporaryDirectory("tree-removal-outside"), kept = Paths.join([outside, "kept"]);
		HostFiles.writeText(kept, "kept");
		if (HostSystem.systemName() != "Windows")
			expect(ProcessStatus.run("ln", ["-s", outside, Paths.join([root, "directory", "outside"])]) == 0,
				"cannot link outside");
		FileTree.removeAll(root).unwrap();
		expect(!HostFiles.exists(root) && HostFiles.exists(kept), "removing a tree leaves what its links point to");
		if (HostSystem.systemName() != "Windows") {
			expect(ProcessStatus.run("ln", ["-s", outside, root]) == 0, "cannot link the root");
			FileTree.removeAll(root).unwrap();
			expect(!HostFiles.exists(root) && HostFiles.exists(kept), "removing a link leaves what it points to");
		}
		// Read-only entries, as Git writes its objects: POSIX deletes them, and Windows only once the attribute is cleared.
		var objects = Paths.join([root, "objects"]),
			object = Paths.join([objects, "object"]),
			empty = Paths.join([root, "empty"]),
			linked = Paths.join([outside, "linked"]);
		for (directory in [root, objects, empty])
			HostFiles.createDirectory(directory);
		HostFiles.writeText(object, "object");
		HostFiles.writeText(linked, "linked");
		var windows = HostSystem.systemName() == "Windows",
			native = (path:String) -> path.replace("/", "\\"),
			link = Paths.join([objects, "linked"]);
		var linkedOk = windows ? switch Command.shell('mklink /H "${native(link)}" "${native(linked)}"').status() {
			case Ok(Exited(0)): true;
			case _: false;
		} : ProcessStatus.run("ln", [linked, link]) == 0;
		expect(linkedOk, "cannot make a hard link");
		// attrib takes a `-` in a path for a switch and rejects quoted `"+R"` ("Parameter format not correct"), exiting 0 all
		// the same, so Command.shell runs it verbatim in each entry's directory and the permissions say whether it took.
		for (path in [object, linked, empty]) {
			var madeReadOnly = windows ? switch Command.shell('attrib +R "${Paths.withoutDirectory(path)}"')
				.directory(native(Paths.directory(path)))
				.status() {
					case Ok(Exited(0)): true;
					case _: false;
				} : ProcessStatus.run("chmod", [path == empty ? "555" : "444", path]) == 0;
			expect(madeReadOnly, 'cannot make $path read-only');
			expect((HostFiles.status(path).mode & 0x80) == 0, '$path is still writable');
		}
		FileTree.removeAll(root).unwrap();
		expect(!HostFiles.exists(root), "a tree holding read-only files and directories is removed");
		expect((HostFiles.status(linked).mode & 0x80) == 0,
			"removing a hard link leaves the file's other names read-only");
		if (windows) {
			var madeWritable = switch Command.shell('attrib -R "linked"').directory(native(outside)).status() {
				case Ok(Exited(0)): true;
				case _: false;
			};
			expect(madeWritable, "cannot make the file writable");
		}
		FileTree.removeAll(root).unwrap();
		FileTree.removeAll(outside).unwrap();
		expect(!HostFiles.exists(outside), "a tree is removed whole, and a missing one is no error");
	}

	static function testSharedDigestsAcrossExecutions():Void {
		var root = temporaryDirectory("shared-digests"),
			buildRoot = Paths.join([root, "build"]),
			source = Paths.join([root, "input.txt"]),
			output = Paths.join([root, "output.txt"]);
		HostFiles.writeText(source, "version one
");
		var environment = new BuildEnvironment(root, buildRoot),
			runs = 0,
			action = new ExecutionAction(new ActionId("shared-digests"), [], [source], [output], "write output",
				Compiler("compiler", [], root, new Map(), () -> {
					runs++;
					HostFiles.writeText(output, "built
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
		HostFiles.writeText(source, "version two
");
		var edited = executor().execute(new ExecutionPlan([action]));
		expect(edited.exitCode == 0 && !edited.actions[0].skipped && runs == 2,
			"an edited input reruns the action through a shared cache");
		HostFiles.writeText(source, "version 333
");
		HostFiles.writeText(source, "version 444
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
			buildRoot = Paths.join([root, "build"]),
			source = Paths.join([root, "input.txt"]),
			output = Paths.join([root, "output.txt"]),
			runs = 0;
		HostFiles.writeText(source, "input\n");
		var environment = new BuildEnvironment(root, buildRoot),
			action = new ExecutionAction(new ActionId("idle-work"), [], [source], [output], "write output",
				Compiler("compiler", [], root, new Map(), () -> {
					runs++;
					HostFiles.writeText(output, "built\n");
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
			source = Paths.join([root, "compiler"]),
			home = Paths.join([root, "home"]);
		HostFiles.createDirectory(Paths.join([home, "stdlib"]));
		HostFiles.writeText(Paths.join([home, Sdk.MANIFEST]), '[roots]\nstdlib = "stdlib"\n');
		HostFiles.createDirectory(source);
		HostFiles.writeText(Paths.join([source, "A.hx"]), "class A {}
");
		var one = CompilerClient.workerVersion("haxe", source, home, root, null, session),
			baseline = session.workerVersionsComputed;
		HostFiles.writeText(Paths.join([source, "A.hx"]), "class A { var x:Int; }
");
		expect(CompilerClient.workerVersion("haxe", source, home, root, null, session) == one
			&& session.workerVersionsComputed == baseline,
			"a watch session keeps the worker it chose after the compiler sources change");
		expect(CompilerClient.workerVersion("haxe", source, home, root, null) != one,
			"without a session the version follows the sources");
		expect(CompilerClient.workerVersion("haxe", source, home, root, "4242", session) != one,
			"a profile port selects a different worker");

		var executable = build.AotCompiler.executable(home), stamp = build.AotCompiler.stamp(home);
		HostFiles.createDirectory(Paths.directory(executable));
		HostFiles.writeText(executable, "first compiler binary");
		function prebuiltVersion():String {
			HostFiles.writeText(stamp, build.AotCompiler.sourcesDigest(home, source) + "\n");
			var program = build.AotCompiler.program(home, source);
			if (program == null)
				throw "expected a current prebuilt compiler";
			return CompilerClient.workerVersion("haxe", source, home, root, null, null, program);
		}
		var prebuilt = prebuiltVersion();
		HostFiles.writeText(Paths.join([home, "stdlib", "Library.hx"]), "class Library {}\n");
		var newLibrary = prebuiltVersion();
		expect(newLibrary != prebuilt,
			"a prebuilt worker follows a changed standard library even if its binary is identical");
		HostFiles.writeText(executable, "replacement compiler binary");
		expect(prebuiltVersion() != newLibrary,
			"a replacement binary selects a new worker even with the same source stamp");
		// Large (>128 KiB) prebuilt binaries use sampled head+tail identity and still detect replacement.
		var largeA = Bytes.alloc(160 * 1024), largeB = Bytes.alloc(160 * 1024);
		largeA.set(0, 1);
		largeB.set(0, 1);
		largeB.set(largeB.length - 1, 2);
		HostFiles.writeBytes(executable, largeA);
		var largeVersionA = prebuiltVersion();
		HostFiles.writeBytes(executable, largeB);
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
		var project = ProjectDiscovery.discover(Paths.join([root, "haxeon.toml"])),
			main = Paths.join([root, "src", "app", "Main.hx"]);
		function missing(source:Null<String>):String {
			if (source != null) {
				ensureDirectory(Paths.directory(main));
				HostFiles.writeText(main, source);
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
		expect(missing('package app;\nclass Main {\n\tstatic function main() {}\n\t${points.replace("tick", "step")}}\n')
			== "tick", "an entry class without tick is relaunched, and tick is named");
		expect(missing('package app;\nclass Main {\n\tfunction new() {}\n\tstatic function main() {}\n\t'
			+ points.replace("static function close", "function close") + '}\n') == "close",
			"an instance close is not the entry point");
		expect(missing('package app;\nclass Other {\n\t$points}\nclass Main {\n\tstatic function main() {}\n}\n')
			== all,
			"another class's entry points are not the entry class's");
		expect(missing('package app;\nfunction main() {}\n' + points.replace("static ", "") + '\n') == "",
			"module-level functions are the entry class's static functions");
		expect(missing('package app;\nclass Main {\n\tstatic function main() {}\n#if never\n\t$points#end\n}\n') == all,
			"entry points left out by conditional compilation are missing");
		expect(missing("package app;\nclass Main {") == all,
			"an entry module that does not parse has none of the entry points");
		FileTree.removeAll(root).unwrap();

		// Scoped package-name flat layout: `[package] name = "app"`, `sourceRoots = ["src"]`, `entry = "app.Main"` -> `src/Main.hx`.
		var flatRoot = temporaryDirectory("live-entry-points-flat");
		writePackage(flatRoot, '{"version":1,"package":{"name":"app"},"entry":"app.Main","sourceRoots":["src"]}', []);
		var flatProject = ProjectDiscovery.discover(Paths.join([flatRoot, "haxeon.toml"])),
			flatMain = Paths.join([flatRoot, "src", "Main.hx"]);
		function missingFlat(source:Null<String>):String {
			if (source != null) {
				ensureDirectory(Paths.directory(flatMain));
				HostFiles.writeText(flatMain, source);
			}
			return LiveHostBuild.missingEntryPoints(flatProject).join(",");
		}
		expect(missingFlat(null) == all, "a flat scoped project without src/Main.hx has none of the entry points");
		expect(missingFlat('package app;\nclass Main {\n\tstatic function main() {}\n\t$points}\n') == "",
			"a flat scoped project's src/Main.hx with all live entry points can be patched live");
		expect(missingFlat('package app;\nclass Main {\n\tstatic function main() {}\n\t${points.replace("tick", "step")}}\n')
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
		var rootedProject = ProjectDiscovery.discover(Paths.join([rooted, "haxeon.toml"])),
			rootedMain = Paths.join([rooted, "src", "Main.hx"]);
		ensureDirectory(Paths.directory(rootedMain));
		HostFiles.writeText(rootedMain,
			'package acme.studio;\nclass Main {\n\tstatic function main() {}\n\t$points}\n');
		expect(LiveHostBuild.missingEntryPoints(rootedProject).join(",") == "",
			"rootPackage flat src/Main.hx resolves acme.studio.Main regardless of scopeSourceRoots");
		HostFiles.writeText(rootedMain,
			'package acme.studio;\nclass Main {\n\tstatic function main() {}\n\t${points.replace("close", "finish")}}\n');
		expect(LiveHostBuild.missingEntryPoints(rootedProject).join(",") == "close",
			"rootPackage flat src/Main.hx reports missing entry points");
		FileTree.removeAll(rooted).unwrap();

		var rootedSub = temporaryDirectory("live-entry-points-root-package-sub");
		writePackage(rootedSub,
			'{"version":1,"package":{"name":"studio"},"rootPackage":"acme.studio","entry":"acme.studio.app.Main","sourceRoots":["src"]}',
			[]);
		var rootedSubProject = ProjectDiscovery.discover(Paths.join([rootedSub, "haxeon.toml"])),
			rootedSubMain = Paths.join([rootedSub, "src", "app", "Main.hx"]);
		ensureDirectory(Paths.directory(rootedSubMain));
		HostFiles.writeText(rootedSubMain,
			'package acme.studio.app;\nclass Main {\n\tstatic function main() {}\n\t$points}\n');
		expect(LiveHostBuild.missingEntryPoints(rootedSubProject).join(",") == "",
			"rootPackage subpackage src/app/Main.hx resolves acme.studio.app.Main");
		FileTree.removeAll(rootedSub).unwrap();

		// Without `rootPackage` and with `scopeSourceRoots = false`, `src/Main.hx` is not `app.Main`.
		var unscoped = temporaryDirectory("live-entry-points-unscoped");
		writePackage(unscoped,
			'{"version":1,"package":{"name":"app"},"scopeSourceRoots":false,"entry":"app.Main","sourceRoots":["src"]}',
			[]);
		var unscopedProject = ProjectDiscovery.discover(Paths.join([unscoped, "haxeon.toml"])),
			unscopedMain = Paths.join([unscoped, "src", "Main.hx"]);
		ensureDirectory(Paths.directory(unscopedMain));
		HostFiles.writeText(unscopedMain, 'package app;\nclass Main {\n\tstatic function main() {}\n\t$points}\n');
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
		ensureDirectory(Paths.join([root, "src", "empty"]));
		var project = ProjectDiscovery.discover(Paths.join([root, "haxeon.toml"])),
			files = WatchRun.snapshot(project),
			names = [
				for (path in files.keys())
					path.split("\\").join("/").removePrefix(root.split("\\").join("/") + "/")
			];
		std.Comparison.sort(names);
		expect(names.join(",") == "haxeon.toml,src/Main.hx,src/deep/er/B.hx,src/folder.hx/C.hx",
			"the snapshot holds the manifest and the Haxe files, not directories or other files: " + names.join(","));
		for (path => stamp in files) {
			var stat = HostFiles.status(path);
			expect(stamp.startsWith('${stat.modifiedMilliseconds}:${stat.size}'),
				"a snapshot entry is the file's modification time and size");
		}
		expect(WatchRun.same(files, WatchRun.snapshot(project)), "files nobody wrote keep their snapshot");
		// The time has a resolution of a second: a same-size save just after the snapshot differs only in its content.
		var main = Paths.join([root, "src", "Main.hx"]), text = HostFiles.readText(main);
		HostFiles.writeText(main,
			text.slice(text.startIndex(), text.indexBefore(text.endIndex())) + (text.endsWith("x") ? "y" : "x"));
		expect(!WatchRun.same(files, WatchRun.snapshot(project)), "a same-size save right after a snapshot changes it");
		HostFiles.writeText(main, text);
		HostFiles.writeText(Paths.join([root, "src", "Main.hx"]), "class Main { static function main() {} }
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
		var project = ProjectDiscovery.discover(Paths.join([root, "haxeon.toml"])),
			source = Paths.join([
				root,
				"src",
				"Main.hx"
			]);
		var saves = 1;
		function save():Void HostFiles.writeText(source,
			"class Main { static function main() {} }" + "".padStart(saves++, " ") + "\n");
		Thread.spawn("test", function() {
			Clock.sleep(1.0);
			save();
		});
		var builds:Array<String> = [];
		var program = Environment.programPath().toString();
		// The app sleeps long enough for every build; each successful build relaunches it.
		var status = WatchRun.run(project, Environment.executablePath().toString(), program, ["--watch-test-app", "6"],
			null, "Main", null,
			function(_) {
				builds.push(HostFiles.readText(source));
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
			}, compiler.core.Verbosity.Minimal);
		expect(status == 0, "the watched app exits normally");
		expect(builds.length == 3, 'every save made during a build is built: ${builds.length} builds for 3 saves');
		expect(builds[2] == HostFiles.readText(source), "the last build saw the last save");
		var kinds:Array<String> = [];
		for (line in HostFiles.readText(WatchEvents.pathFor(program)).split("\n"))
			if (!line.isEmpty())
				kinds.push(DynamicJson.parse(line).kind);
		expect(kinds.join(",")
			== "rebuild-started,build-failed,rebuild-started,build-ok,reload,rebuild-started,build-failed",
			"the events file records each rebuild and its result: " + kinds.join(","));
		expect(Environment.variable(WatchEvents.ENVIRONMENT) == WatchEvents.pathFor(program),
			"the watched app learns the events file from its environment");
		HostFiles.deleteFile(WatchEvents.pathFor(program));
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
		var root = temporaryDirectory("watch-events"), path = WatchEvents.pathFor(Paths.join([root, "live.hl"]));
		HostFiles.writeText(path, "stale\n");
		WatchEvents.reset(path);
		WatchEvents.emit(path, "rebuild-started", 1, null, null, ["src/A.hx"]);
		WatchEvents.emit(path, "output-line", 1, null, "src/A.hx:4:2: E1005: \"quoted\"");
		WatchEvents.emit(path, "patch-rejected", null, 3, null, null, null, "refused");
		WatchEvents.emit(null, "ignored");
		var events:Array<Dynamic> =
			[for (line in HostFiles.readText(path).split("\n")) if (!line.isEmpty()) DynamicJson.parse(line)];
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
		while (HostFiles.readText(path).split("\n").length - 1 < 500 && waited < 10.0) {
			Clock.sleep(0.05);
			waited += 0.05;
		}
		expect(HostFiles.readText(path).split("\n").length - 1 == 500,
			"queued lines reach the file while the build still runs");
		OutputCapture.record("last\n");
		OutputCapture.end();
		batch.close();
		WatchEvents.emit(path, "build-failed", 2);
		var batched:Array<Dynamic> =
			[for (line in HostFiles.readText(path).split("\n")) if (!line.isEmpty()) DynamicJson.parse(line)];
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
			buildRoot = Paths.join([root, "build"]),
			nativeSource = Paths.join([root, "native.c"]),
			binding = Paths.join([root, "api.hxi"]),
			stamp = Paths.join([root, "native.stamp"]),
			output = Paths.join([root, "app.hl"]),
			nativeRuns = 0,
			compilerRuns = 0,
			failNative = false;
		HostFiles.writeText(nativeSource, "first native implementation");
		HostFiles.writeText(binding, "first binding");
		var nativeAction = new ExecutionAction(new ActionId("native-cmake-build:fixture"), [], [nativeSource], [stamp],
			"native",
			Compiler("fixture-native", [], root, new Map(),
			() -> {
				nativeRuns++;
				HostFiles.writeText(stamp, ValueText.of(nativeRuns));
				return failNative ? 1 : 0;
			}),
				true, true),
				compileAction = new ExecutionAction(new ActionId("fixture-compile"), [nativeAction.id], [binding],
				[output], "compile",
				Compiler("fixture-compiler", [], root, new Map(), () -> {
			compilerRuns++;
			HostFiles.writeText(output, "bytecode");
			return 0;
		}), false),
			plan = new ExecutionPlan([nativeAction, compileAction]),
			environment = new BuildEnvironment(root, buildRoot);
		expect(new Executor(environment, 1, _ -> {}).execute(plan).exitCode == 0, "initial delegated build succeeds");
		HostFiles.writeText(nativeSource, "changed native implementation");
		expect(new Executor(environment, 1, _ -> {}).execute(plan).exitCode == 0 && nativeRuns == 2
			&& compilerRuns == 1,
			"native changes run the delegate without recompiling independent bytecode");
		HostFiles.writeText(binding, "changed FFI binding");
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
			buildRoot = Paths.join([root, "build"]),
			source = Paths.join([root, "source"]),
			library = Paths.join([root, "out", "library.dll"]),
			beside = Paths.join([root, "out", "beside.dll"]),
			linked = Paths.join([root, "linked.txt"]),
			rewrite = true,
			version = "A",
			links = 0;
		HostFiles.createDirectory(source);
		HostFiles.createDirectory(Paths.join([root, "out"]));
		for (name in ["a", "b", "c", "d", "e"])
			HostFiles.writeText(Paths.join([source, name + ".c"]), name);
		// Persistent, as a watch session's is: the cache an execution shares with the next one.
		var digests = new ContentDigestCache(true, new DigestStore(Paths.join([root, "digests"]))),
			delegated = new ExecutionAction(new ActionId("native-cmake-build:produced"), [], [source], [library],
				"delegated", Compiler("fixture-native", [], root, new Map(), () -> {
					if (rewrite)
						HostFiles.writeText(library, "library " + version);
					return 0;
				}), true, true),
					link = new ExecutionAction(new ActionId("link:produced"), [delegated.id], [], [linked], "link",
					Compiler("fixture-link", [], root, new Map(), () -> {
			links++;
			HostFiles.writeText(linked, ValueText.of(links));
			return 0;
		})),
			plan = new ExecutionPlan([delegated, link]),
			environment = new BuildEnvironment(root, buildRoot),
			execute = () -> new Executor(environment, 1, _ -> {}, digests).execute(plan);
		expect(execute().exitCode == 0 && links == 1, "the first build links");
		var hashed = digests.hashes;
		rewrite = false;
		HostFiles.writeText(Paths.join([source, "a.c"]), "edited, but the delegate decides");
		expect(execute().exitCode == 0 && links == 1,
			"outputs the delegate left alone keep the next actions up to date");
		expect(digests.hashes - hashed <= 1,
			'only the declared output is hashed, not the delegate\'s source tree (${digests.hashes - hashed} files hashed)');
		// The same size, and as a rule within the same second as the first write: only the content tells them apart.
		rewrite = true;
		version = "B";
		expect(execute().exitCode == 0 && links == 2, "outputs the delegate rewrote rerun the next actions");
		rewrite = false;
		HostFiles.writeText(beside, "a library a CMake target left beside the declared one");
		expect(execute().exitCode == 0 && links == 3, "a library beside the declared outputs counts as produced");
		HostFiles.writeText(Paths.join([root, "out", "notes.txt"]), "other extension");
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
		var root = Paths.normalize(temporaryDirectory("shared-lock-slots")),
			script = checkoutScript("haxeon-locked.cmake"),
			environment = new BuildEnvironment(root, Paths.join([root, "build"])),
			log = Paths.join([root, "log.txt"]),
			append = Paths.join([root, "append.cmake"]);
		HostFiles.writeText(log, "");
		HostFiles.writeText(append,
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
			step("a", Paths.join([root, "one.lock"]), "0.4"), new ActionFlags().underSharedLock()),
			second = ExecutionAction.create(new ActionId("b-second"), [], [], [], "second",
				step("b", Paths.join([root, "two.lock"]), "0.4"), new ActionFlags().underSharedLock());
		var result = new Executor(environment, 1, _ -> {}).execute(new ExecutionPlan([first, second]));
		expect(result.exitCode == 0 && HostFiles.readText(log) == "a+a-b+b-",
			'with one worker, steps under the locks of different trees run one at a time: ${HostFiles.readText(log)}');

		HostFiles.writeText(log, "");
		var held = Paths.join([root, "held.lock"]), holderDone = new Semaphore();
		Thread.spawn("test", () -> {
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
		var deadline = Clock.unixTime() + 30;
		while (!HostFiles.exists(held + ".holder") && Clock.unixTime() < deadline)
			Clock.sleep(0.02);
		var waiting = ExecutionAction.create(new ActionId("a-waiting"), [], [], [], "waiting", step("w", held, "0"),
			new ActionFlags().underSharedLock()),
			quick = ExecutionAction.create(new ActionId("b-quick"), [], [], [], "quick", step("q", null, "0"),
				new ActionFlags());
		result = new Executor(environment, 1, _ -> {}).execute(new ExecutionPlan([waiting, quick]));
		holderDone.acquire();
		expect(result.exitCode == 0 && HostFiles.readText(log) == "q+q-w+w-",
			'with one worker, a step waiting for another build\'s lock gives its slot to a ready action: ${HostFiles.readText(log)}');
		FileTree.removeAll(root).unwrap();
	}

	/** A compile, the long action at the end of a short chain, starts before the steps of longer chains. */
	static function testCompilesStartFirst():Void {
		var root = temporaryDirectory("compiles-first"),
			environment = new BuildEnvironment(root, Paths.join([root, "build"])),
			// The order depends on the kind of action, so the configure is a process: HashLink itself, as in
			// testLaunchEnvironmentCopies, is sure to start on Windows, and `sh` elsewhere.
			windows = HostSystem.systemName() == "Windows",
			configure = ExecutionAction.create(new ActionId("a-configure"), [], [], [], "configure",
				Process(windows ? Environment.executablePath().toString() : "sh",
				windows ? ["--version"] : ["-c", "true"], root,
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
		writePackage(Paths.join([root, "lib"]),
			'{"version":1,"package":{"name":"lib"},"sourceRoots":["src"],"native":{"cmake":{"source":"native","target":"lib_native","library":"lib_native"}}}',
			["src/Lib.hx", "native/CMakeLists.txt"]);
		writePackage(Paths.join([root, "app"]),
			'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"dependencies":{"lib":{"path":"../lib"}}}',
			["src/Main.hx"]);
		var project = ProjectDiscovery.discover(Paths.join([root, "app", "haxeon.toml"])),
			env = new BuildEnvironment(project.root, Paths.join([project.root, "build"])),
			plan = BuildPlanner.project(project, BuildIntent.Build, env.target, NativeArtifactDemand.Shared),
			execution = PlanLowerer.lower(plan, new LoweringContext(env, {
				project: project,
				output: Paths.join([project.buildDirectory, "host", "main.hl"]),
				compilerHome: sdk()
			})),
			compile = Needed.present(compilerAction(execution), "compile-project action"),
			compileDeps = [for (dep in compile.dependencies) dep.key()];
		for (dep in compileDeps)
			expect(!dep.startsWith("native-cmake-"),
				'HL compile-project must not wait on native CMake action "$dep"');
		var cmakeActions = [
			for (item in execution.actions)
				if (item.id.key().startsWith("native-cmake-")) item
		];
		expect(cmakeActions.length >= 2, "expected native CMake configure and build actions in lowered plan");
		expect(cli.AppRunner.nativeTargets(project).join(",") == "lib_native",
			"AppRunner.nativeTargets must return the project's native CMake targets");

		// With 2 workers and 2 ready compiler actions plus 1 ready native process action, the process action must overlap
		// with the first compiler instead of starving behind both compilers.
		var marker = Paths.join([root, "native-started"]),
			overlapped = false,
			windows = HostSystem.systemName() == "Windows",
			waitForMarker = () -> {
				var deadline = Clock.unixTime() + 1.5;
				while (Clock.unixTime() < deadline) {
					if (HostFiles.exists(marker))
						return true;
					Clock.sleep(0.01);
				}
				return HostFiles.exists(marker);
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
			nativeCmd = windows ? Environment.executablePath().toString() : "sh",
			nativeArgs = windows ? ["--version"] : [
				"-c",
				'echo ok > "${marker}"'
			],
			nativeProc = ExecutionAction.create(new ActionId("native-cmake-configure:lib"), [], [], [], "configure",
			Process(nativeCmd, nativeArgs, root, new Map()), new ActionFlags().delegated());
		var execResult = new Executor(env, 2, _ -> {}).execute(new ExecutionPlan([unitA, unitB, nativeProc]));
		expect(execResult.exitCode == 0, "overlap execution must succeed");
		if (!windows)
			expect(overlapped && HostFiles.exists(marker),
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
		var root = Paths.normalize(temporaryDirectory("locked-coalesce")),
			script = checkoutScript("haxeon-locked.cmake"),
			lock = Paths.join([root, "tree.lock"]),
			counter = Paths.join([root, "runs.txt"]),
			output = Paths.join([root, "output.txt"]),
			epoch = Paths.join([root, "epoch.txt"]),
			bump = Paths.join([root, "bump.cmake"]);
		HostFiles.writeText(counter, "");
		HostFiles.writeText(bump, 'file(APPEND "${counter}" "x")\nfile(WRITE "${output}" "made")\n'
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
			return HostFiles.readText(counter).byteLength();
		var before = millisecondsFromNow(-60);
		expect(run(millisecondsFromNow(-60)) == 0 && runs() == 1, "a first run of a step runs it");
		expect(run(before) == 0 && runs() == 1, "a build that began before the last run skips the step");
		expect(run(millisecondsFromNow(0)) == 0 && runs() == 2, "a build that began after the last run runs it");
		expect(run(null) == 0 && runs() == 3, "without a start time nothing is skipped");
		expect(run(before, false, "b") == 0 && runs() == 4, "another command is another step");
		expect(run(before) == 0 && runs() == 5,
			"a later run of another command of the step replaces the stamp, so the first command runs again");
		expect(run(before) == 0 && runs() == 5, "and is then up to date again");
		HostFiles.deleteFile(output);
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
			&& HostFiles.readText(epoch) == "1", "the command sees SOURCE_DATE_EPOCH");
		expect(run(before, false, "c", "build", fixed) == 0 && runs() == 13,
			"with SOURCE_DATE_EPOCH set, a run after this build began is still recognised");

		// A CMake cache of another source is dropped before the step is checked, so the step runs and configures the tree anew.
		var tree = Paths.join([root, "tree"]),
			cache = Paths.join([tree, "CMakeCache.txt"]),
			writeCache = Paths.join([root, "write-cache.cmake"]);
		HostFiles.createDirectory(tree);
		HostFiles.writeText(writeCache,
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
		HostFiles.writeText(cache, "CMAKE_HOME_DIRECTORY:INTERNAL=" + Paths.join([root, "elsewhere"]) + "\n");
		expect(configure(before) == 0 && runs() == 15 && !HostFiles.readText(cache).contains("elsewhere"),
			"a cache that another source generated is not taken for this build's configure");

		#if (target.threaded && !eval)
		// Two builds of one step at once: the second waits for the first, then skips the step.
		var slow = Paths.join([root, "slow.cmake"]), slowOutput = Paths.join([root, "slow.txt"]);
		HostFiles.writeText(slow,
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
		function holding(lockFile:String, started:String):Semaphore {
			var done = new Semaphore();
			Thread.spawn("test", () -> {
				runSlow(lockFile, started);
				done.release();
			});
			var deadline = Clock.unixTime() + 30;
			while (!HostFiles.exists(lockFile + ".holder") && Clock.unixTime() < deadline)
				Clock.sleep(0.02);
			return done;
		}
		var started = millisecondsFromNow(0),
			together = Paths.join([root, "together.lock"]),
			first = holding(together, started);
		expect(runSlow(together, started) == 0, "the second build of a step waits for the first");
		first.acquire();
		expect(runs() == 16, "two builds that start one step together run it once");

		// Told where to report a held lock, a run reports it instead of waiting; a wait-only run then waits and runs nothing.
		var busy = Paths.join([root, "busy"]), reported = Paths.join([root, "reported.lock"]);
		started = millisecondsFromNow(0);
		FileTree.removeAll(slowOutput).unwrap();
		var holder = holding(reported, started);
		expect(runSlow(reported, started, ["HAXEON_LOCK_BUSY" => busy]) == 0 && HostFiles.exists(busy),
			"a held lock is reported to the executor rather than waited for");
		expect(runSlow(reported, started, ["HAXEON_LOCK_WAIT_ONLY" => "1"]) == 0 && HostFiles.exists(slowOutput),
			"a wait-only run returns once the other build is done");
		holder.acquire();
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
		var root = Paths.normalize(temporaryDirectory("probe-retry")),
			script = checkoutScript("haxeon-locked.cmake"),
			version = cmakeVersion(),
			counter = Paths.join([root, "runs.txt"]),
			probe = Paths.join([root, "probe"]),
			mark = Paths.join([probe, "probed"]),
			initialCache = Paths.join([probe, "initial-cache.cmake"]),
			command = Paths.join([root, "command.cmake"]);
		HostFiles.writeText(counter, "");
		HostFiles.writeText(command,
			'file(APPEND "${counter}" "x")\nif("$$ENV{FAIL}")\n  message(FATAL_ERROR "failing")\nendif()\n');
		function run(fail:Bool):Int
			return ProcessRunner.run("cmake", [
				"-DLOCK=" + probe + ".lock",
				"-DHOLDER=test",
				"-DSTEP=probe",
				"-DPROBE_SOURCE=" + Paths.join([probe, "source"]),
				"-DPROBE_BUILD=" + Paths.join([probe, "build"]),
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
			return HostFiles.readText(counter).byteLength();
		function recorded():String
			return HostFiles.readText(mark).trim();
		expect(run(true) == 0 && runs() == 1 && recorded().startsWith("1 "),
			'a failed probe does not fail the build, and its mark records the failure: ${recorded()}');
		expect(run(true) == 0 && runs() == 2, "a failed probe leaves nothing to skip to");
		expect(run(false) == 0 && runs() == 3 && recorded() == "0 " + version,
			'a successful probe records the CMake version that ran it: ${recorded()}');
		expect(run(false) == 0 && runs() == 3, "a successful probe is not repeated");
		expect(HostFiles.readText(initialCache).contains('set(SECOND [==[two]==] CACHE STRING "")'),
			"the probe writes the initial cache from its entries");

		var restore = NamedMains.keeping(["HAXEON_NATIVE_CACHE"]);
		Environment.setVariable("HAXEON_NATIVE_CACHE", Paths.join([root, "cache"]));
		var environment = new BuildEnvironment(root, Paths.join([root, "build"])),
			cacheRoot = NativeCache.root(sdk(), environment);
		restore();
		var layout = new TargetLayout(environment),
			resolvedCacheRoot = Needed.present(cacheRoot, "NativeCache.root"),
			lowered = () -> NativeCache.toolchainProbe(resolvedCacheRoot, layout, environment, ["FIRST=one"], "ninja"),
			marker = lowered().marker;
		ensureDirectory(Paths.directory(marker));
		for (content in ["1 " + version, "0 0.0.1", "0"]) {
			HostFiles.writeText(marker, content + "\n");
			lowered();
			expect(!HostFiles.exists(marker), 'lowering forgets a probe recorded as "$content", so it runs again');
		}
		expect([for (name in HostFiles.readDirectory(Paths.directory(marker))) if (name.contains(".unusable-"))
			name].length == 0,
			"a forgotten probe's mark leaves no copy behind");
		HostFiles.writeText(marker, "0 " + version + "\n");
		lowered();
		expect(HostFiles.exists(marker), "lowering keeps a successful probe of this CMake version");
		FileTree.removeAll(root).unwrap();
	}

	/**
		Windows: a tree configured for the first time with the probe's seed takes the probe's compiler and runs no compiler
		detection of its own; a seed from another CMake version is not used.
	 **/
	static function testSeededTreeSkipsDetection():Void {
		if (HostSystem.systemName() != "Windows" || !cmakeAvailable()
			|| !build.native.MsvcEnvironment.ensure(TargetArch.X64))
			return;
		var ninja = NativeCMakeProvider.ninjaExecutable(sdk());
		if (ProcessRunner.capture(ninja, ["--version"]).status != 0)
			return;
		var root = Paths.normalize(temporaryDirectory("seeded-tree")),
			script = checkoutScript("haxeon-locked.cmake"),
			version = cmakeVersion(),
			probe = Paths.join([root, "probe"]),
			mark = Paths.join([probe, "probed"]),
			initialCache = Paths.join([probe, "initial-cache.cmake"]),
			seed = Paths.join([probe, "build", "CMakeFiles"]),
			source = Paths.join([root, "source"]),
			generator = ["-G", "Ninja",
				"-DCMAKE_BUILD_TYPE=Release"].concat(Paths.isAbsolute(ninja) ? ["-DCMAKE_MAKE_PROGRAM=" + ninja] : []);
		var status = ProcessRunner.run("cmake", [
			"-DLOCK=" + probe + ".lock",
			"-DHOLDER=test",
			"-DSTEP=probe",
			"-DPROBE_SOURCE=" + Paths.join([probe, "source"]),
			"-DPROBE_BUILD=" + Paths.join([probe, "build"]),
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
			Paths.join([probe, "source"]),
			"-B",
			Paths.join([probe, "build"])
		].concat(generator), root, new Map());
		expect(status == 0 && HostFiles.readText(mark).trim() == "0 " + version,
			"the probe detects the toolchain");
		expect(HostFiles.exists(Paths.join([seed, version, "CompilerIdC"])),
			"the probe identified the C compiler itself");
		ensureDirectory(source);
		// The project reports the compiler it configured with: a seeded tree's cache keeps the initial cache's `cl`, and the
		// compiler CMake uses comes from the probe's CMakeCCompiler.cmake.
		HostFiles.writeText(Paths.join([source, "CMakeLists.txt"]),
			"cmake_minimum_required(VERSION 3.19)\nproject(seeded LANGUAGES C)\n"
			+ 'file(WRITE "$${CMAKE_BINARY_DIR}/compiler.txt" "$${CMAKE_C_COMPILER}")\n');
		function configure(tree:String):Int
			return ProcessRunner.run("cmake", [
				"-DLOCK=" + tree + ".lock",
				"-DHOLDER=test",
				"-DSTEP=configure",
				"-DCACHE_FILE=" + Paths.join([tree, "CMakeCache.txt"]),
				"-DSOURCE=" + source,
				"-DSEED=" + seed,
				"-DSEED_MARK=" + mark,
				"-DEXPECT=" + Paths.join([tree, "CMakeCache.txt"]),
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
			for (line in HostFiles.readText(Paths.join([tree, "CMakeCache.txt"])).split("\n"))
				if (line.startsWith(name + ":"))
					return (line.splitOnce("=")?.after ?? line).trim();
			return null;
		}
		function detected(tree:String):Bool {
			var log = Paths.join([tree, "CMakeFiles", "CMakeConfigureLog.yaml"]);
			return HostFiles.exists(Paths.join([tree, "CMakeFiles", version, "CompilerIdC"]))
				|| (HostFiles.exists(log) && HostFiles.readText(log).contains("Detecting C compiler ABI info"));
		}
		var seeded = Paths.join([root, "seeded"]);
		expect(configure(seeded) == 0, "a seeded tree configures");
		var probeCompiler = cacheEntry(Paths.join([probe, "build"]), "CMAKE_C_COMPILER"),
			seededCompiler = HostFiles.readText(Paths.join([seeded, "compiler.txt"])).trim();
		expect(probeCompiler != null && Paths.isAbsolute(probeCompiler) && seededCompiler == probeCompiler
			&& cacheEntry(seeded, "CMAKE_PLATFORM_INFO_INITIALIZED") == "1",
			'a seeded tree configures with the compiler the probe found: $seededCompiler, probe $probeCompiler');
		expect(!detected(seeded), "a seeded tree runs no compiler detection");
		HostFiles.writeText(mark, "0 0.0.1\n");
		var unseeded = Paths.join([root, "unseeded"]);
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
		var root = Paths.normalize(temporaryDirectory("native-prune")),
			app = Paths.join([root, "app"]),
			lost = Paths.join([root, "lost"]),
			publish = checkoutScript("haxeon-publish.cmake"),
			built = Paths.join([root, "built"]);
		writePackage(app,
			'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"dependencies":{"lost":{"path":"../lost"}}}',
			["src/Main.hx"]);
		// Had a CMake project; now builds its native code from sources, so this plan writes its directory but publishes nothing.
		writePackage(lost,
			'{"version":1,"package":{"name":"lost"},"sourceRoots":["src"],"native":{"sources":["native/lost.c"]}}',
			["src/Lost.hx", "native/lost.c"]);
		var project = ProjectDiscovery.discover(Paths.join([app, "haxeon.toml"])),
			environment = new BuildEnvironment(project.root, Paths.join([project.root, "build"])),
			layout = new TargetLayout(environment),
			context = new LoweringContext(environment, {
				project: project,
				output: layout.hashLinkModulePath("main"),
				compilerHome: sdk(),
				nativeCache: () -> Paths.join([root, "cache"])
			}),
			plan = BuildPlanner.project(project, BuildIntent.Build, environment.target, NativeArtifactDemand.Shared);
		function prune():Array<ExecutionAction>
			return [
				for (action in PlanLowerer.lower(plan, context).actions)
					if (action.id.key().startsWith("native-prune:")) action
			];
		expect(prune().length == 0, "a project that never published native libraries prunes nothing");
		// What earlier builds published, when the project still had these native packages.
		ensureDirectory(built);
		HostFiles.writeText(Paths.join([built, "library.dll"]), "library");
		for (name in ["app", "kept", "lost"])
			expect(ProcessRunner.run("cmake", ["-DFROM=" + built, "-DTO=" + layout.packageRoot(name), "-P", publish],
				root,
				new Map()) == 0, 'the package $name publishes');
		// A file of the package's own, not published (an FFI library): it stays.
		HostFiles.writeText(Paths.join([layout.packageRoot("lost"), "liblost-ffi.dll"]), "ffi");
		var foreign = layout.packageRoot("foreign");
		ensureDirectory(foreign);
		HostFiles.writeText(Paths.join([foreign, "notes.txt"]), "not made by haxeon-publish.cmake");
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
		var writer = ExecutionAction.create(new ActionId("write-lost"), [], [], [Paths.join([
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
		var action = switch actions[0].action {
			case InProcess(_, _):
				actions[0];
			case Process(_, _, _, _) | Compiler(_, _, _, _, _):
				throw "the prune step is in-process";
		}
		expect(new Executor(environment, 1, _ -> {}).execute(new ExecutionPlan([action])).exitCode == 0,
			"the prune step succeeds");
		expect(!HostFiles.exists(layout.packageRoot("app")) && !HostFiles.exists(layout.packageRoot("kept"))
			&& HostFiles.exists(Paths.join([foreign, "notes.txt"])),
			"published directories of packages the project no longer builds are gone, other directories stay");
		var lostRoot = layout.packageRoot("lost");
		expect(!HostFiles.exists(Paths.join([lostRoot, "library.dll"]))
			&& !HostFiles.exists(Paths.join([lostRoot, ".haxeon-published"]))
			&& HostFiles.exists(Paths.join([lostRoot, "liblost-ffi.dll"])),
			"a package that lost its CMake project loses the libraries it published and their record, nothing else");
		expect(prune().length == 0, "the next build has nothing to prune");
		FileTree.removeAll(root).unwrap();
	}

	/**
		A tree configures once the trees it builds on are configured, while they still build; its build waits for theirs. The
		plan merges the actions several packages lower (the toolchain probe) into one, and refuses ones that differ.
	 **/
	static function testNativeConfigureOrderingAndDedupe():Void {
		var root = Paths.normalize(temporaryDirectory("native-ordering")),
			app = Paths.join([root, "app"]),
			lib = Paths.join([root, "lib"]);
		writePackage(lib,
			'{"version":1,"package":{"name":"lib"},"sourceRoots":["src"],"native":{"cmake":{"source":"native","target":"lib_native"}}}',
			["native/CMakeLists.txt"]);
		writePackage(app,
			'{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"dependencies":{"lib":{"path":"../lib"}},'
			+ '"native":{"cmake":{"source":"native","target":"app_native"}}}',
			["src/Main.hx", "native/CMakeLists.txt"]);
		var project = ProjectDiscovery.discover(Paths.join([app, "haxeon.toml"])),
			environment = new BuildEnvironment(project.root, Paths.join([project.root, "build"])),
			context = new LoweringContext(environment, {
				project: project,
				output: new TargetLayout(environment).hashLinkModulePath("main"),
				compilerHome: sdk(),
				nativeCache: () -> Paths.join([root, "cache"])
			}),
			plan = BuildPlanner.project(project, BuildIntent.Build, environment.target, NativeArtifactDemand.Shared),
			execution = PlanLowerer.lower(plan, context);
		function find(prefix:String):ExecutionAction {
			for (action in execution.actions)
				if (action.id.key().startsWith(prefix))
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
		var probes =
			[for (action in execution.actions) if (action.id.key().startsWith("native-cmake-toolchain:")) action];
		// Shared MSVC trees with Ninja have a probe; elsewhere there is none.
		var probed = HostSystem.systemName() == "Windows" && build.native.MsvcEnvironment.ensure(TargetArch.X64)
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
		var checkout = Paths.join([Files.workingDirectory().toString(), "cmake", name]);
		return HostFiles.exists(checkout) ? checkout : Paths.join([Sdk.cmakeDirectory(sdk()), name]);
	}

	static function cmakeAvailable():Bool
		return ProcessRunner.capture("cmake", ["--version"]).status == 0;

	/** CMake's `CMAKE_VERSION`, as `cmake --version` reports it. */
	static function cmakeVersion():String {
		var pattern = Regex.compile("version ([0-9][^ \\t\\r\\n]*)").unwrap();
		var found = pattern.find(ProcessRunner.capture("cmake", ["--version"]).output);
		return found == null ? "" : found.group(1) ?? "";
	}

	/** Milliseconds since the epoch, `offsetSeconds` from now, as the executor hands them to haxeon-locked.cmake. */
	static function millisecondsFromNow(offsetSeconds:Float):String {
		var now = Clock.unixTime() + offsetSeconds, seconds = Math.ffloor(now);
		return ValueText.of(Math.trunc(seconds)) + ValueText.of(Math.trunc((now - seconds) * 1000.0)).padStart(3, "0");
	}

	static function testArtifactCache():Void {
		var cache = temporaryDirectory("artifact-cache-store"),
			firstRoot = temporaryDirectory("artifact-cache-first"),
			secondRoot = temporaryDirectory("artifact-cache-second"),
			firstSource = Paths.join([firstRoot, "source.txt"]),
			firstOutput = Paths.join([firstRoot, "output.txt"]),
			secondSource = Paths.join([secondRoot, "source.txt"]),
			secondOutput = Paths.join([secondRoot, "output.txt"]);
		HostFiles.writeText(firstSource, "same input\n");
		HostFiles.writeText(secondSource, "same input\n");
		if (HostSystem.systemName() != "Windows" && ProcessStatus.run("chmod", ["751", firstSource]) != 0)
			throw "Could not prepare executable artifact-cache fixture";
		var restore = NamedMains.keeping(["HAXEON_ARTIFACT_CACHE"]);
		Environment.setVariable("HAXEON_ARTIFACT_CACHE", cache);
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
			firstEnvironment = new BuildEnvironment(firstRoot, Paths.join([firstRoot, "build"])),
			secondEnvironment = new BuildEnvironment(secondRoot, Paths.join([secondRoot, "build"]));
		var firstResult = new Executor(firstEnvironment, 1, _ -> {}).execute(new ExecutionPlan([firstAction]));
		var secondResult = new Executor(secondEnvironment, 1, _ -> {}).execute(new ExecutionPlan([secondAction]));
		expect(firstResult.exitCode == 0
			&& secondResult.exitCode == 0
			&& secondResult.actions[0].skipped
			&& HostFiles.readText(secondOutput) == "same input\n"
			&& (HostSystem.systemName() == "Windows" || (HostFiles.status(secondOutput).mode & 0x40) != 0),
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
