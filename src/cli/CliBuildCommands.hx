package cli;

import build.AotCompiler;
import build.BuildOutput;
import build.BuildScope;
import build.BuildSession;
import build.HashLinkPath;
import build.NativeTargetSupport;
import build.ProjectBuild;
import build.Sdk;
import build.Target;
import build.provider.FfiProvider;
import build.execution.OutputCapture;
import build.execution.ProcessRunner;
import build.execution.ProcessStatus;
import build.native.ConsoleProgram;
import build.native.HostCommand;
import build.native.ToolchainCheck;
import cli.CliBuildOptions.BuildCommand;
import cli.CliBuildOptions.BuildOptions;
import cli.HaxeArguments.HaxeCompilation;
import cli.live.AndroidWatch;
import cli.live.LiveEntryPoints;
import cli.live.LiveHostBuild;
import cli.live.WatchRun;
import cli.live.WatchRun.WatchChange;
import cli.live.WatchRun.WatchProfiling;
import compiler.core.InternalError;
import compiler.core.UsageError;
import compiler.driver.Verbosity;
import haxe.Json;
import haxe.io.Bytes;
import haxe.io.Path;
import portable.ContentDigest;
import project.PackageManifest;
import project.ProjectDiscovery;
import project.ResolvedProject;
import sys.FileSystem;
import sys.io.File;

/** Build, run, test, script, Haxe-CLI and profiling commands and helpers. */
class CliBuildCommands {
  /** Set by `haxeon script.hx`: the program runs in the directory the command was invoked from. */
  static var scriptRun = false;

  static inline final ANSI_RESET = "\x1b[0m";
  static inline final ANSI_DIM = "\x1b[2m";
  static inline final ANSI_DIM_CYAN = "\x1b[2;36m";
  static inline final ANSI_CYAN = "\x1b[36m";
  static inline final ANSI_BOLD_CYAN = "\x1b[1;36m";
  static inline final ANSI_RED = "\x1b[31m";
  static inline final ANSI_BOLD_GREEN = "\x1b[1;32m";
  static inline final ANSI_BOLD_RED = "\x1b[1;31m";

  static function paint(enabled:Bool, style:String, text:String):String
    return enabled ? style + text + ANSI_RESET : text;

  /** `haxeon [--compat=haxe] script.hx [arguments]`: build quietly, then run in the invoking directory (ScriptRun). */
  public static function runScript(script:String, arguments:Array<String>, compatHaxe:Bool = false):Int {
    scriptRun = true;
    var program = ScriptRun.program(script);
    // The program finds its own file through std.script.Script.path().
    Sys.putEnv("HAXEON_SCRIPT", Path.normalize(FileSystem.fullPath(script)));
    // Each line out as it is printed, as a shell script's, also into a pipe or a CI log (unless the caller chose).
    if (Sys.getEnv("HL_STDOUT_FLUSH") == null)
      Sys.putEnv("HL_STDOUT_FLUSH", "1");
    return buildWith(CliBuildOptions.programOptions("development", Verbosity.Minimal, false, true, arguments,
      compatHaxe ? true : null), Run, program);
  }

  /** Ends a `--quiet` build's capture, printing what it kept to standard error when the build failed. */
  static function releaseQuietOutput(options:BuildOptions, failed:Bool):Void {
    if (!options.quiet)
      return;
    var lines = BuildOutput.release();
    if (failed)
      for (line in lines)
        Sys.stderr().writeString(line + "\n");
  }

  /**
	 * The line a `minimal` build starts with, `Building NAME (TARGET, MODE)…` (`Checking NAME (TARGET)…` for a check); none for a
	 * plan or a `--quiet` build. Returns when the build started.
	 */
  public static function announceBuild(options:BuildOptions, project:ResolvedProject, target:String, mode:String,
      check = false):Float {
    if (!options.plan && !options.quiet && options.verbosity.atLeast(Verbosity.Minimal)) {
      var color = options.style.color;
      BuildOutput.line(paint(color, ANSI_CYAN, check ? "Checking" : "Building") + " " + project.rootPackage.name
        + " " + paint(color, ANSI_DIM, check ? '($target)\u2026' : '($target, $mode)\u2026'));
    }
    return Sys.time();
  }

  /**
	 * The line a `minimal` build ends with: what it wrote (or `done`, for a check, which writes nothing) and how long it took, or
	 * that it failed.
	 */
  public static function reportBuilt(options:BuildOptions, output:Null<String>, status:Int, started:Float,
      ?done:String):Void {
    if (options.plan || options.quiet || !options.verbosity.atLeast(Verbosity.Minimal))
      return;
    var color = options.style.color,
      tenths = Math.round((Sys.time() - started) * 10),
      seconds = paint(color, ANSI_DIM, ' (${Std.int(tenths / 10)}.${tenths % 10} s)');
    if (status != 0)
      BuildOutput.error(paint(color, ANSI_BOLD_RED, "\u2718") + " "
        + paint(color, ANSI_RED, '${done == null ? "Build" : "Check"} failed') + seconds);
    else if (done != null)
      BuildOutput.line(paint(color, ANSI_BOLD_GREEN, "\u2714") + ' $done$seconds');
    else if (output != null)
      BuildOutput.line(paint(color, ANSI_BOLD_GREEN, "\u2714") + ' ${Cli.displayPath(output)}$seconds');
  }

  /** `haxeon build`, `run`, `test` and `check`, of the project the options name. */
  public static function build(arguments:Array<String>, command:BuildCommand):Int {
    var options = CliBuildOptions.parse(arguments);
    if (options.standardLibrary && command != Doc)
      throw new UsageError('Option "--standard-library" is only valid with "haxeon doc"');
    return buildWith(options, command,
      options.standardLibrary ? CliDocAndFormatCommands.standardLibraryProgram() : null);
  }

  /**
	 * Builds the project the options name, or `program`, a project made in memory (a script's, a Haxe command line's), which is
	 * resolved in its cache directory and whose module is copied to its `publishTo` once built.
	 */
  public static function buildWith(options:BuildOptions, command:BuildCommand, ?program:ProgramProject):Int {
    BuildOutput.color = options.style.color;
    var launch = command == Run || command == Test,
      projectConfigPath = program != null ? program.manifestPath() : Cli.projectManifest(options.projectPath);
    if (command == Test && program == null)
      projectConfigPath = testProject(projectConfigPath);
    if (program == null && !FileSystem.exists(projectConfigPath))
      throw new UsageError('Project file not found: $projectConfigPath (run "haxeon create . --template console" to create one)');
    var requestedTarget:Null<Target> = options.target == null ? null : CliBuildOptions.parseTarget(options.target),
      requireNativeInputs = command != Check && command != Doc && !options.compilerOnly;
    // A checkout whose compiler built ahead of time is stale says so once, unless the build prints no progress.
    AotCompiler.announceStale = !options.quiet && !options.plan && options.verbosity.atLeast(Verbosity.Minimal);
    function resolveProject():ResolvedProject {
      var currentProgram = program;
      var resolved = currentProgram != null ? ProjectDiscovery.resolve(projectConfigPath, requestedTarget, false,
        currentProgram.manifest, requireNativeInputs) : Cli.discoverProject(projectConfigPath,
        requestedTarget, requireNativeInputs);
      // A build a debugger attaches to keeps every function, so each can take a breakpoint and be stepped into.
      if (options.noInline || options.debugPort != null)
        resolved = ProjectDiscovery.resolve(projectConfigPath, requestedTarget, false,
          resolved.manifest.withInlining(false), requireNativeInputs);
      if (options.compatHaxe != null)
        resolved = ProjectDiscovery.resolve(projectConfigPath, requestedTarget, false,
          resolved.manifest.withCompatHaxe(options.compatHaxe), requireNativeInputs);
      if (options.buildDirectory != null)
        resolved = resolved.withBuildDirectory(options.buildDirectory);
      // A tests project that names no entry runs the functions its sources mark @:test, from an entry written for them.
      if (command == Test && resolved.manifest.entry == null) {
        var testTarget = requestedTarget ?? Target.parse(resolved.manifest.target);
        var root = TestEntry.write(resolved, Path.join([resolved.buildDirectory, "test-entry"]),
          options.defines, testTarget, testTarget.isWasm() ? wasmTestFilter(options.runtimeArguments) : "");
        resolved = ProjectDiscovery.resolve(projectConfigPath, requestedTarget, false,
          resolved.manifest.withGeneratedEntry(TestEntry.MODULE, root), requireNativeInputs);
        if (options.buildDirectory != null)
          resolved = resolved.withBuildDirectory(options.buildDirectory);
      }
      return resolved;
    }
    var resolveStarted = Sys.time() * 1000.0,
      project = resolveProject(),
      resolutionMs = Sys.time() * 1000.0 - resolveStarted,
      target = options.target == null ? project.manifest.target : options.target,
      targetInfo = requestedTarget == null ? Target.parse(target) : requestedTarget;
    if (!options.plan && program == null)
      FfiProvider.syncProjectAudits(project, options.frozenFfi || FfiProvider.isCiEnvironment(),
        args -> Cli.runCompilerRole("ffi-audit", "compiler.ffi.AuditMain", args), Cli.displayPath,
        options.quiet);
    if (command == Check || command == Doc) {
      if (options.debugPort != null || options.diagnosticsPort != null || options.launchPlan != null)
        throw new UsageError('"--debug-port", "--diagnostics-port" and "--launch-plan" require "haxeon run"');
      return CliDocAndFormatCommands.check(options, project, targetInfo, resolutionMs, command == Doc);
    }
    if (command == Run && targetInfo.isWasm())
      throw new InternalError('Use "haxeon build --target $target" to build for WebAssembly.');
    if (launch && targetInfo.equals(Target.detectHost()))
      RuntimeLibrary.requireCurrent(Cli.haxeonHome());
    if (options.plan && launch)
      throw new UsageError('Option "--plan" is only valid with "haxeon build"');
    if (options.explain && launch)
      throw new UsageError('Option "--explain" is only valid with "haxeon build"');
    if (options.compilerOnly && launch)
      throw new UsageError('Option "--compiler-only" is only valid with "haxeon build"');
    if (options.compilerProfilePort != null && launch)
      throw new UsageError('Option "--compiler-profile-port" is only valid with "haxeon build"');
    if (options.watch && !launch)
      throw new UsageError('Option "--watch" is only valid with "haxeon run"');
    if (options.restart && !options.watch)
      throw new UsageError('Option "--restart" requires "haxeon run --watch"');
    if (options.patchable && !(options.compilerOnly && !launch))
      throw new UsageError('Option "--patchable" is only valid with "haxeon build --compiler-only"');
    if (options.strictLive && (!options.watch || options.restart))
      throw new UsageError('Option "--strict-live" requires "haxeon run --watch" without "--restart"');
    // Every target goes through the structured build (ProjectBuild); an Android build then has Gradle package it.
    var hostBuild = targetInfo.equals(Target.detectHost())
      && Target.parse(project.manifest.target).equals(Target.detectHost()),
      structuredBuild = hostBuild || targetInfo.isWasm() || targetInfo.isAndroid();
    if (options.watch && !targetInfo.isAndroid() && !hostBuild)
      throw new UsageError('Option "--watch" currently requires a host or Android project');
    if ((options.restart || options.strictLive) && targetInfo.isAndroid())
      throw new UsageError('The Android debug host patches every edit; "--restart" and "--strict-live" are for host projects');
    if ((options.debugPort != null || options.diagnosticsPort != null || options.launchPlan != null)
      && (command != Run || !hostBuild || options.watch || options.profile || options.buildMode != "development"))
      throw new UsageError('"--debug-port", "--diagnostics-port" and "--launch-plan" require a host development "haxeon run" without watching or profiling');
    if (command == Test && !hostBuild && !targetInfo.isWasm())
      throw new UsageError('"haxeon test" runs a project\'s tests on the host, wasm32 or wasm-gc; "$target" is none');
    if (command == Test && targetInfo.isWasm() && (options.watch || options.profile || options.debugPort != null))
      throw new UsageError('"haxeon test --target $target" takes no --watch, --profile or --debug-port');
    if (!launch && options.device != null)
      throw new UsageError('Option "--device" is only valid with "haxeon run --target android"');
    if (!targetInfo.isAndroid() && options.device != null)
      throw new UsageError('Option "--device" requires "--target android"');
    if (options.gradleInputs != null && (launch || !targetInfo.isAndroid()))
      throw new UsageError('Option "--gradle-inputs" is only valid with "haxeon build --target android"');
    if ((options.plan || options.explain || options.timings) && !structuredBuild)
      throw new UsageError('Plan, explanation, and timing output are available for host, wasm32 and android builds only');
    // The compiler accepts each only for its own target, and only a Wasm build passes them on.
    if (options.wasmMemoryStats && targetInfo.toString() != "wasm32")
      throw new UsageError('Option "--wasm-memory-stats" requires "--target wasm32"');
    if (options.wasmGcAllocationCount && targetInfo.toString() != "wasm-gc")
      throw new UsageError('Option "--wasm-gc-allocation-count" requires "--target wasm-gc"');
    if (options.selfHosted && !structuredBuild)
      throw new UsageError('The self-hosted compiler is available for host, wasm32 and android builds only');
    if (options.profile && (!launch || !hostBuild))
      throw new UsageError('Profiling is currently available for "haxeon run" host builds only');
    if (options.gcConcurrentMark && (command != Run || !hostBuild))
      throw new UsageError('Option "--gc-concurrent-mark" is only valid with "haxeon run" on the host target');
    // The instrument source runs the instrumented build flavor, which builds into a directory of its own.
    var instrument = options.profile && options.profileSources.indexOf("instrument") >= 0;
    ProfileCapture.controls = options.profileControls;
    ProfileCapture.minCallMicros = options.profileControls.minCallMicros != null
      ? options.profileControls.minCallMicros : project.manifest.instrument.minCallMicros;
    if (options.profile && options.profileControls.start == "manual")
      Sys.println("haxeon: recording starts paused; the program starts it with std.profile.ProfileRecording.start() or toggle()");
    // The runtime installs the boundary hooks this asks for; the launched app inherits it.
    if (instrument)
      Sys.putEnv("HL_PROF_BOUNDARY", ProfileCapture.boundaryConfiguration(project.manifest.instrument));

    var home = Cli.haxeonHome(),
      app = program == null ? project.manifest.app : null,
      webHost = app != null && targetInfo.isWasm() ? AppRunner.webHost(project, home) : null;
    NativeTargetSupport.validate(project, targetInfo, webHost != null || (command == Test && targetInfo.isWasm()));
    if (hostBuild) {
      // An app builds through its runner project (docs/design/PROJECT_BUILDS.md); a script or another program as before.
      if (app != null && options.profile)
        throw new UsageError("Profiling an app through its runner is not supported yet");
      if (app != null && options.gcConcurrentMark)
        throw new UsageError('Option "--gc-concurrent-mark" is not supported with app runners yet');
      var hostPlatform = AppRunner.hostPlatform();
      if (app != null && !options.plan && !options.compilerOnly) {
        AppRunner.runnerDirectory(project, app, home, hostPlatform);
        AppRunner.ensureToolchain(hostPlatform);
      }
      var appScope = app != null && !options.compilerOnly ? BuildScope.Module : scope(options);
      // A release build is compiled ahead of time: its program is C, which an app's runner compiles into the app's
      // executable (docs/design/PROJECT_BUILDS.md) and which a console program's build compiles into one that ships with
      // its native libraries (`ConsoleProgram`). A development build keeps the JIT, which --watch patches.
      var consoleRelease = app == null && program == null && !options.compilerOnly
        && options.buildMode == "release",
        aheadOfTime = options.buildMode == "release" && (app != null || consoleRelease);
      if (aheadOfTime && options.watch)
        throw new UsageError((app == null ? "A console program's" : "An app's")
          + " release build is compiled ahead of time and cannot be watched or patched live; use the development build mode");
      if (consoleRelease && options.profile)
        throw new UsageError("Profiling a console program's release build is not supported yet; profile its development build");
      if (consoleRelease && options.gcConcurrentMark)
        throw new UsageError('Option "--gc-concurrent-mark" is only available for host development builds');
      // A watch patches the app in the live host when its entry class has the host's entry points, unless told to restart.
      var live = options.patchable || options.watch && !options.restart && watchesLive(project, options);
      var buildDirectory = ProjectBuild.outputDirectory(project, instrument);
      // A program compiled ahead of time is C, written at `main.c/`.
      var output = options.output == null
        ? Path.join([buildDirectory, "host", aheadOfTime ? "main" : "main.hl"])
        : Cli.resolvePath(options.output,
        project.root),
        executable = consoleRelease ? ConsoleProgram.executablePath(buildDirectory, Target.detectHost(),
          project.rootPackage.name) : null;
      if (consoleRelease && !options.plan)
        ToolchainCheck.requireAheadOfTime();
      // A stamp left by an earlier compiler would pin the live host to that revision if this compiler (a bootstrap
      // one, say) writes none; without a stamp the host reads the description every tick.
      if (live && FileSystem.exists(output + ".live.stamp"))
        FileSystem.deleteFile(output + ".live.stamp");
      // A watching process keeps file hashes and its compiler worker choice between builds, starting with this one so the first
      // edit is already warm.
      var session = options.watch ? new BuildSession() : null;
      if (options.quiet)
        BuildOutput.capture();
      var started = announceBuild(options, project, "host", options.buildMode);
      // For HL bytecode app builds, native package targets do not depend on main.hl, so configure and build them
      // concurrently with Haxe compilation when multiple jobs are allowed. The final AppRunner.build step runs after
      // both finish to link/copy the executable, module, and build id.
      #if (target.threaded && !eval)
      var overlapNative = app != null && !options.plan && !options.compilerOnly && !aheadOfTime
        && options.jobs > 1 && AppRunner.nativeTargets(project).length > 0;
      var nativeDone:Null<sys.thread.Lock> = null;
      var nativeStatus = 0;
      var nativeError:Null<haxe.Exception> = null;
      if (overlapNative) {
        var done = new sys.thread.Lock();
        nativeDone = done;
        sys.thread.Thread.create(() -> {
          portable.CurrentThread.setName("haxeon.build.native");
          try {
            nativeStatus = AppRunner.prepareNative(project, home, hostPlatform, output, options.quiet);
          } catch (error:haxe.Exception) {
            nativeError = error;
            nativeStatus = 1;
          }
          done.release();
        });
      }
      #end
      var buildStatus = try ProjectBuild.build(project, home, output, {
        defines: options.defines,
        warnings: options.warnings,
        buildCache: options.buildCache,
        compilerProfilePort: options.compilerProfilePort,
        jobs: options.jobs,
        planOnly: options.plan,
        explain: options.explain,
        timings: options.timings,
        resolutionMs: resolutionMs,
        selfHosted: options.selfHosted,
        scope: appScope,
        live: live,
        instrument: instrument,
        session: session,
        developmentMetadata: options.buildMode == "development",
        style: options.style,
        aheadOfTime: aheadOfTime,
        scriptModule: program == null ? null : program.scriptModule,
        consoleProgram: consoleRelease
      }) catch (error:haxe.Exception) {
        #if (target.threaded && !eval)
        if (nativeDone != null)
          nativeDone.wait();
        #end
        releaseQuietOutput(options, true);
        throw error;
      }
      #if (target.threaded && !eval)
      if (nativeDone != null) {
        nativeDone.wait();
        var error = nativeError;
        if (buildStatus == 0 && error != null) {
          releaseQuietOutput(options, true);
          throw error;
        }
        if (buildStatus == 0 && nativeStatus != 0)
          buildStatus = nativeStatus;
      }
      #end
      if (app != null && buildStatus == 0 && !options.plan && !options.compilerOnly)
        buildStatus = AppRunner.build(project, home, hostPlatform, output, aheadOfTime,
          options.quiet);
      var publishTo = program == null ? null : program.publishTo;
      if (buildStatus == 0 && publishTo != null && !options.plan) {
        Cli.ensureDirectory(Path.directory(publishTo));
        File.copy(output, publishTo);
      }
      reportBuilt(options, executable != null ? executable : publishTo == null ? output : publishTo, buildStatus,
        started);
      releaseQuietOutput(options, buildStatus != 0);
      if (buildStatus != 0 || !launch)
        return buildStatus;
      // Under the build's PATH, which chooses the worker the rebuilds will reach.
      if (live && session != null)
        session.warmLiveCompiler();
      // An app runs as its runner's executable and a console program's release as its own, each of which finds its native
      // libraries beside itself.
      var runner = app == null ? executable : AppRunner.executable(project, AppRunner.hostPlatform());
      var hashlink = runner != null
        ? runner : Path.join([HashLinkPath.directory(home), "hl" + Cli.executableSuffix()]);
      if (!FileSystem.exists(hashlink))
        throw new InternalError(runner != null ? 'Executable is missing: $runner'
          : 'HashLink is missing: $hashlink (run scripts/build-native.sh)');
      var nativeDirectories = [
        for (resolvedPackage in project.packages.packages)
          if (resolvedPackage.nativeSources.length > 0
          || (resolvedPackage.manifest.native != null
          && (resolvedPackage.manifest.native.cmake != null
          || resolvedPackage.manifest.native.cargo != null))) Path.join([
            buildDirectory,
            "host",
            "native",
            resolvedPackage.name
          ])
      ];
      var cwd = scriptRun ? Cli.invokedFrom : project.root,
        arguments:Array<String> = [];
      if (options.debugPort != null)
        arguments = runner == null ? ["--debug-wait", "--debug", Std.string(options.debugPort)]
          : ['--vm-debug-port=${options.debugPort}'];
      if (options.gcConcurrentMark && runner == null)
        arguments.push("--gc-concurrent-mark");
      if (options.diagnosticsPort != null)
        arguments = arguments.concat(runner == null
          ? ["--diagnostics", Std.string(options.diagnosticsPort), "--diagnostics-wait"]
          : ['--vm-diagnostics-port=${options.diagnosticsPort}']);
      if (runner == null)
        arguments.push(output);
      arguments = arguments.concat(options.runtimeArguments);
      var environment = Cli.launchEnvironment(),
        libraryPath = consoleRelease ? null : runtimeLibraryPath(home, nativeDirectories);
      if (libraryPath != null)
        environment.set(libraryPath.name, libraryPath.value);
      var launchPlan = options.launchPlan;
      if (launchPlan != null) {
        // Where the program finds its shared libraries, in the order the loader searches them: the library path,
        // and an app's own directory, which Windows searches first and other systems after the path (its rpath).
        var pathDirectories = HashLinkPath.libraryPath(home).concat(nativeDirectories);
        var libraryDirectories = runner == null ? pathDirectories : Sys.systemName() == "Windows"
          ? [Path.directory(runner)].concat(pathDirectories)
          : pathDirectories.concat([Path.directory(runner)]);
        var planEnvironment:Dynamic = {};
        for (key => value in environment)
          Reflect.setField(planEnvironment, key, value);
        File.saveContent(Cli.resolvePath(launchPlan, Cli.invokedFrom), Json.stringify({
          command: hashlink,
          arguments: arguments,
          cwd: cwd,
          program: output,
          classPaths: [for (resolved in project.packages.packages) for (root in resolved.sourceRoots) root],
          environment: planEnvironment,
          libraryDirectories: libraryDirectories,
          // What runs, as one digest: the module, the executable and the libraries it loads.
          identity: LaunchIdentity.of(hashlink, output, libraryDirectories)
        }));
        return 0;
      }
      // On Windows the app finds its libraries through PATH, but builds choose their compiler worker by a fingerprint
      // that includes PATH. Rebuilds keep the PATH the first build had, so they reach the same worker and its module
      // identity, and a live app can be patched instead of reloaded.
      var buildPath = environmentCopy("PATH");
      if (libraryPath != null)
        Sys.putEnv(libraryPath.name, libraryPath.value);
      var runPath = environmentCopy("PATH");
      if (options.watch) {
        var liveHost:Null<String> = null;
        // The live host inherits these so it matches the CLI's strict-live and colour choices.
        if (options.strictLive)
          Sys.putEnv("HAXEON_LIVE_STRICT", "1");
        Sys.putEnv("HAXEON_LIVE_COLOR", options.style.color ? "1" : "0");
        if (live) {
          // Under the build PATH, like the rebuilds below, so the host build reaches the same compiler worker.
          if (buildPath != null && runPath != null) {
            Sys.putEnv("PATH", buildPath);
            try
              liveHost = LiveHostBuild.program(home, options.jobs, instrument, session, options.style)
            catch (error:haxe.Exception) {
              Sys.putEnv("PATH", runPath);
              throw error;
            }
            Sys.putEnv("PATH", runPath);
          } else
            liveHost = LiveHostBuild.program(home, options.jobs, instrument, session, options.style);
        }
        // Each launch is profiled into its own capture, from launch to exit or relaunch.
        if (options.profileOutput != null && Path.extension(options.profileOutput) == "hlpc")
          throw new UsageError('With --watch, --profile-output names the directory that holds one capture per launch, not an .hlpc file');
        var entry = project.manifest.entry;
        if (entry == null)
          throw new InternalError("Built project has no entry");
        var profiling:Null<WatchProfiling> = options.profile ? {
          profiler: profilerTool(home),
          root: options.profileOutput == null ? Path.join([Path.directory(output), "profile"])
            : Cli.resolvePath(options.profileOutput, project.root),
          processName: entry,
          sources: options.profileSources
        } : null;
        // The resolved project is reused while edits only change Haxe file contents. The lockfile is not watched, so its stamp
        // is checked here.
        var cachedProject = project,
          cachedLock:Null<String> = lockfileStamp(projectConfigPath);
        return WatchRun.run(project, hashlink, output, options.runtimeArguments, liveHost,
          entry, profiling,
          (change:WatchChange) -> {
            var savedBuildPath = buildPath,
              savedRunPath = runPath,
              windows = Sys.systemName() == "Windows" && savedBuildPath != null && savedRunPath != null;
            if (windows && savedBuildPath != null)
              Sys.putEnv("PATH", savedBuildPath);
            try {
              // A project resolved again is kept even if its build fails: the next, content-only edit must not fall back to the
              // project from before the structural change.
              var lock = lockfileStamp(projectConfigPath);
              if (change.structural || lock != cachedLock) {
                cachedLock = null; // resolve again next time if this throws
                cachedProject = resolveProject();
                cachedLock = lock;
              }
              var candidate = cachedProject;
              var status = ProjectBuild.build(candidate, home, output, {
                defines: options.defines,
                warnings: options.warnings,
                buildCache: options.buildCache,
                jobs: options.jobs,
                selfHosted: options.selfHosted,
                scope: change.compilerOnly ? Edit : app != null ? BuildScope.Module : Full,
                live: live,
                instrument: instrument,
                session: session,
                developmentMetadata: options.buildMode == "development",
                style: options.style
              });
              if (app != null && status == 0 && !change.compilerOnly)
                status = AppRunner.build(candidate, home, AppRunner.hostPlatform(), output, false,
                  options.quiet);
              if (windows && savedRunPath != null)
                Sys.putEnv("PATH", savedRunPath);
              return status == 0 ? candidate : null;
            } catch (error:haxe.Exception) {
              if (windows && savedRunPath != null)
                Sys.putEnv("PATH", savedRunPath);
              Sys.stderr().writeString("haxeon: " + Std.string(error) + "\n");
              // The watch loop reports the failure from what the build printed.
              OutputCapture.record("haxeon: " + Std.string(error) + "\n");
              return null;
            }
          }, options.verbosity, session, runner != null, instrument, options.gcConcurrentMark,
            options.style.color);
      }
      if (options.profile) {
        var entry = project.manifest.entry;
        if (entry == null)
          throw new InternalError("Built project has no entry");
        var capture = options.profileOutput == null ? ProfileCapture.nextCapture(Path.join([
          Path.directory(output),
          "profile"
        ])) : Cli.resolvePath(options.profileOutput,
          project.root);
        return runProfiled(home, output, options.runtimeArguments, project.root, capture,
          entry, options.profileSources, options.gcConcurrentMark);
      }
      if (!options.quiet && options.verbosity.atLeast(Verbosity.Normal))
        Sys.println(paint(options.style.color, ANSI_BOLD_CYAN, "Launching")
          + ' ${runner != null ? runner : output}');
      // A script runs where it was invoked; a project in its root.
      var status = ProcessRunner.run(hashlink, arguments, cwd, environment);
      return command == Test ? testStatus(options, status) : status;
    }
    if (targetInfo.isWasm()) {
      var targetName = targetInfo.toString();
      // The runner's exports.txt names the functions its page calls. A compile alone writes no managed runner.
      var webRunner:Null<String> = null;
      if (app != null && options.compilerOnly)
        webRunner = AppRunner.ejectedRunner(project, "web");
      else if (app != null)
        webRunner = AppRunner.runnerDirectory(project, app, home, "web");
      var output = options.output == null ? Path.join([
        ProjectBuild.outputDirectory(project, false),
        targetName,
        "main.wasm"
      ]) : Cli.resolvePath(options.output, project.root);
      if (webHost != null && app != null && !options.plan)
        AppRunner.prepareWebHost(project, app, home, webHost, output, options.quiet);
      if (options.quiet)
        BuildOutput.capture();
      var started = announceBuild(options, project, targetName, options.buildMode);
      var buildStatus = try ProjectBuild.build(project, home, output, {
        defines: options.defines,
        warnings: options.warnings,
        buildCache: options.buildCache,
        compilerProfilePort: options.compilerProfilePort,
        jobs: options.jobs,
        planOnly: options.plan,
        explain: options.explain,
        timings: options.timings,
        resolutionMs: resolutionMs,
        selfHosted: options.selfHosted,
        scope: scope(options),
        developmentMetadata: options.buildMode == "development",
        target: targetInfo,
        style: options.style,
        webHost: webHost,
        webRunner: webRunner,
        nativesFromHost: command == Test,
        wasmMemoryStats: options.wasmMemoryStats,
        wasmGcAllocationCount: options.wasmGcAllocationCount
      }) catch (error:haxe.Exception) {
        releaseQuietOutput(options, true);
        throw error;
      }
      releaseQuietOutput(options, buildStatus != 0);
      if (buildStatus == 0 && app != null && !options.plan && !options.compilerOnly)
        output = AppRunner.bundleWeb(project, app, home, targetInfo, output, webHost, options.quiet,
          options.buildMode == "release");
      reportBuilt(options, output, buildStatus, started);
      if (buildStatus != 0 || command != Test)
        return buildStatus;
      // The module runs under Node with the shipped host, which gives no native library: a test that needs one is
      // left out of Wasm builds by conditional compilation.
      if (HostCommand.text("node", ["--version"]) == null)
        throw new UsageError('"haxeon test --target $target" runs the module under Node, which is not on PATH');
      var runner = Path.join([Sdk.stdlib(home), "runtime", "wasm", "test-runner.cjs"]);
      return testStatus(options, ProcessRunner.run("node", [runner, output], project.root,
        Cli.launchEnvironment()));
    }
    if (!targetInfo.isAndroid())
      throw new UsageError('Target "$target" cannot be built yet; build for the host, wasm32 or android');
    // The Android debug host always accepts live patches.
    if (options.buildModeExplicit && options.buildMode == "release")
      throw new UsageError("The Android live-patch host requires development build mode");
    if (app == null && !options.compilerOnly)
      throw new UsageError("Packaging for Android requires an app with an Android runner");
    var runner = app != null
      && !options.compilerOnly ? AppRunner.runnerDirectory(project, app, home, "android") : null,
      applicationId = app == null ? null : app.id;
    CliToolchainCommands.configureAndroidEnvironment(home);
    // A watch keeps the session so edits reach the compiler worker that built the module.
    var module = ProjectBuild.androidModulePath(project, targetInfo),
      session = options.watch ? new BuildSession() : null;
    if (options.quiet)
      BuildOutput.capture();
    var started = announceBuild(options, project, "android", "development");
    var buildStatus = try ProjectBuild.build(project, home, module, {
      defines: options.defines,
      warnings: options.warnings,
      buildCache: options.buildCache,
      compilerProfilePort: options.compilerProfilePort,
      jobs: options.jobs,
      planOnly: options.plan,
      explain: options.explain,
      timings: options.timings,
      resolutionMs: resolutionMs,
      selfHosted: options.selfHosted,
      scope: options.compilerOnly ? scope(options) : BuildScope.Module,
      session: session,
      target: targetInfo,
      style: options.style
    }) catch (error:haxe.Exception) {
      releaseQuietOutput(options, true);
      throw error;
    }
    // Gradle packages the module next, and says so itself.
    reportBuilt(options, options.compilerOnly ? module : null, buildStatus, started);
    releaseQuietOutput(options, buildStatus != 0);
    if (buildStatus != 0 || options.plan || options.compilerOnly)
      return buildStatus;
    if (app == null || runner == null || applicationId == null)
      throw new UsageError("Packaging for Android requires an app with an Android runner");
    var fragment = AppRunner.writeFragment(project, app, home, "android", module),
      gradleInputs = CliToolchainCommands.writeGradleInputs(project, app, home, module, Path.directory(fragment),
        options.gradleInputs);
    if (options.gradleInputs != null)
      return 0;
    var androidOutput = options.output == null ? Path.join([
      ProjectBuild.outputDirectory(project, false),
      "android",
      "app-debug.apk"
    ]) : Cli.resolvePath(options.output, project.root);
    var status = CliToolchainCommands.buildAndroid(runner, androidOutput, gradleInputs, home);
    if (status != 0 || !launch)
      return status;
    var launched = CliToolchainCommands.installAndLaunchAndroid(home, androidOutput, applicationId,
      options.device);
    if (launched != 0 || !options.watch)
      return launched;
    // Each saved edit is compiled against the baseline this build wrote and sent to the running app (AndroidWatch).
    var adb = CliToolchainCommands.androidExecutable(home, "adb");
    var device = CliToolchainCommands.selectAndroidDevice(adb, options.device);
    return AndroidWatch.run(home, project, targetInfo, module, options.defines, options.jobs, options.selfHosted,
      session, adb, device);
  }

  /**
	 * Whether `haxeon run --watch` patches the app in the live host: its entry class declares every entry point the host calls.
	 * It says which way it chose, and why not live; `--strict-live` requires the live host.
	 */
  static function watchesLive(project:ResolvedProject, options:BuildOptions):Bool {
    var entry = project.manifest.entry, missing = LiveHostBuild.missingEntryPoints(project);
    if (missing.length > 0 && options.strictLive)
      throw new UsageError('Option "--strict-live" requires the live host, which calls static '
        + '${LiveEntryPoints.REQUIRED.join(", ")} of the entry class; $entry does not declare ${missing.join(", ")}');
    // Live patching needs the development build's metadata.
    if (missing.length == 0 && options.buildModeExplicit && options.buildMode != "development")
      throw new UsageError('$entry can be patched live, which needs the development build mode; pass "--restart" to rebuild '
        + 'and relaunch a release build on each edit');
    if (!options.quiet && options.verbosity.atLeast(Verbosity.Minimal)) {
      var detail = missing.length == 0
        ? 'edits patch the running app ($entry has the live entry points; --restart relaunches it instead)'
        : 'edits relaunch the app ($entry does not declare ${missing.join(", ")} for live patching)';
      Sys.println(options.style.color ? paint(true, ANSI_DIM_CYAN, "haxeon:") + " " + paint(true, ANSI_DIM,
        detail)
        : 'haxeon: $detail');
    }
    return missing.length == 0;
  }

  static function scope(options:BuildOptions):BuildScope
    return options.compilerOnly ? CompilerOnly : Full;

  /**
	 * The project `haxeon test` runs: the manifest in `tests` beside the project's file, where a package keeps its tests, or the
	 * project itself when it is that tests project (its directory is `tests`).
	 */
  static function testProject(manifestPath:String):String {
    var testsDirectory = Path.join([Path.directory(manifestPath), "tests"]),
      tests = FileSystem.isDirectory(testsDirectory) ? PackageManifest.find(testsDirectory) : null;
    if (tests != null)
      return tests;
    if (Path.withoutDirectory(Path.directory(manifestPath)) == "tests")
      return manifestPath;
    if (!FileSystem.exists(manifestPath))
      throw new UsageError('Project file not found: $manifestPath (run "haxeon create . --template console" to create one)');
    throw new InternalError('No tests for $manifestPath: a project keeps them in a project of their own, ${Path.join([testsDirectory, PackageManifest.TOML_NAME])}');
  }

  /**
	 * The filter of a Wasm test run's arguments (`--filter TEXT`, `-f TEXT` or `--filter=TEXT`): a Wasm module reads no
	 * command line, so its entry is written with the filter, and it takes no time limit.
	 */
  static function wasmTestFilter(arguments:Array<String>):String {
    var filter = "", index = 0;
    while (index < arguments.length) {
      var argument = arguments[index++];
      if ((argument == "--filter" || argument == "-f") && index < arguments.length)
        filter = arguments[index++];
      else if (StringTools.startsWith(argument, "--filter="))
        filter = argument.substr("--filter=".length);
      else
        throw new UsageError('A Wasm test run takes only --filter TEXT after --, not "$argument": a Wasm module has no time limit or other options');
    }
    return filter;
  }

  /** A test run's status: 0 when the tests passed, else 1, with a line that says which. */
  static function testStatus(options:BuildOptions, status:Int):Int {
    if (!options.quiet && options.verbosity.atLeast(Verbosity.Minimal)) {
      var color = options.style.color;
      if (status == 0)
        BuildOutput.line(paint(color, ANSI_BOLD_GREEN, "\u2714") + " Tests passed");
      else
        BuildOutput.error(paint(color, ANSI_BOLD_RED, "\u2718") + " "
          + paint(color, ANSI_RED, 'Tests failed (exit status $status)'));
    }
    return status == 0 ? 0 : 1;
  }

  /**
	 * `haxeon build.hxml`, `haxeon -cp src -main Main --hl out.hl`: a Haxe command line (HaxeArguments), one compilation after
	 * another, stopping at the first that fails, as Haxe does. A compilation with nothing to compile prints the help, as Haxe's
	 * does, and the next one runs.
	 */
  public static function haxeCommandLine(arguments:Array<String>):Int {
    for (compilation in HaxeArguments.parse(arguments, Cli.invokedFrom)) {
      var status = haxeCompilation(compilation);
      if (status != 0)
        return status;
    }
    return 0;
  }

  /**
	 * One compilation of a Haxe command line, as a program project (ProgramProject) built in the CLI's `hxml` cache
	 * (`HAXEON_HXML_CACHE`, else `~/.haxeon/cache/hxml`), in a directory named by the compilation's working directory, entry and
	 * output: the entry and the dot paths given are its sources, the class paths its source roots, and each `-lib NAME:VERSION`
	 * a Haxelib dependency. It builds in release mode (development with `--debug`), and its module is copied to `--hl FILE`;
	 * with no target, or `--no-output`, the program is only checked, as Haxe then only types it. Its `--macro nullSafety(...)`
	 * rules go to the compile as they are. Its `--cmd`s run after it succeeds.
	 */
  static function haxeCompilation(compilation:HaxeCompilation):Int {
    var main = compilation.main;
    if (main == null && compilation.modules.length == 0) {
      Sys.println(CliHelp.command("FILE.hxml"));
      return 0;
    }
    if (main == null)
      throw new UsageError("Haxeon builds a program from its entry: name it with -main CLASS");
    var sources = [];
    for (module in [main].concat(compilation.modules)) {
      var file = HaxeArguments.moduleFile(compilation, module);
      if (file == null) {
        // Haxe's own words, and its status for a compilation that fails.
        Sys.stderr().writeString('Type not found : $module\n');
        return 1;
      }
      sources.push(file);
    }
    var dependencies:Map<String, project.sources.PackageSource> = [];
    for (library in compilation.libraries)
      dependencies.set(library.name, project.sources.PackageSource.Haxelib(library.name, library.version));
    var output = compilation.noOutput ? null : compilation.hl,
      key = compilation.directory + "\n" + main + "\n" + (output == null ? "" : output),
      program = new ProgramProject(
        ProgramProject.directory("hxml", "HAXEON_HXML_CACHE",
          ContentDigest.makeHex(Bytes.ofString(key)).substr(0, 16)),
        // A class path holds any package, as Haxe's do, and legacy Haxe CLI invocations enable Haxe 4 compat.
        // Use a root off-rule instead of per-file ownPaths so the implicit working-directory class path is never walked.
        PackageManifest.program(main, main, sources, compilation.classPaths, false, compilation.defines,
          compilation.noInline ? false : null, dependencies,
          [new compiler.NullSafetyRule("",
          compiler.NullSafetyRule.NullSafetyMode.Off)].concat(compilation.nullSafety),
          false, ["haxe"], compiler.NullSafetyRule.NullSafetyMode.Strict),
        output
      ),
      options = CliBuildOptions.programOptions(compilation.debug ? "development" : "release",
        compilation.verbose ? Verbosity.Normal : Verbosity.Minimal, compilation.times, false, []);
    var status = buildWith(options, output == null ? Check : Build, program);
    if (status != 0)
      return status;
    for (command in compilation.commands) {
      var windows = Sys.systemName() == "Windows",
        result = ProcessRunner.run(windows ? "cmd" : "sh", [windows ? "/c" : "-c", command],
          compilation.directory,
          new Map());
      if (result != 0) {
        Sys.stderr().writeString('haxeon: command failed with status $result: $command\n');
        return 1;
      }
    }
    return 0;
  }

  static function pumpProcessOutput(input:haxe.io.Input, output:haxe.io.Output, outputLock:sys.thread.Mutex,
      done:sys.thread.Lock):Void {
    sys.thread.Thread.create(() -> {
      portable.CurrentThread.setName("haxeon.cli.pump");
      try {
        var bytes = haxe.io.Bytes.alloc(8192),
          count = input.readBytes(bytes, 0, bytes.length);
        while (count > 0) {
          outputLock.acquire();
          try {
            output.writeBytes(bytes, 0, count);
            output.flush();
          } catch (error:haxe.Exception) {
            outputLock.release();
            throw error;
          }
          outputLock.release();
          count = input.readBytes(bytes, 0, bytes.length);
        }
      } catch (_:haxe.Exception) {}
      done.release();
    });
  }

  /** hlprof-live, which records and exports profiler captures. */
  static function profilerTool(home:String):String {
    var profiler = Path.join([HashLinkPath.directory(home), "hlprof-live" + Cli.executableSuffix()]);
    if (!FileSystem.exists(profiler))
      throw new InternalError('hlprof-live is missing: $profiler (rebuild the native runtime)');
    return profiler;
  }

  static function runProfiled(home:String, output:String, runtimeArguments:Array<String>, projectDirectory:String,
      capture:String, processName:String, sources:Array<String>, gcConcurrentMark:Bool = false):Int {
    var runtime = Path.join([HashLinkPath.directory(home), "hl" + Cli.executableSuffix()]),
      profiler = profilerTool(home);
    if (!FileSystem.exists(runtime))
      throw new InternalError('HashLink is missing: $runtime (run scripts/build-native.sh)');
    var profile = new ProfileCapture(profiler, capture, processName, sources),
      done = new sys.thread.Lock(),
      stdoutLock = new sys.thread.Mutex(),
      stderrLock = new sys.thread.Mutex(),
      readers = 0;
    profile.keepBytecode(output);
    var vmArguments = profile.runtimeArguments();
    if (gcConcurrentMark)
      vmArguments = vmArguments.concat(["--gc-concurrent-mark"]);
    var app = new sys.io.Process(runtime, vmArguments.concat([output]).concat(runtimeArguments));
    Sys.println('Profiling $output -> $capture (diagnostics port ${profile.port})');
    var profilerProcess:sys.io.Process;
    try {
      profilerProcess = new sys.io.Process(profiler, profile.recorderArguments());
    } catch (error:haxe.Exception) {
      app.kill();
      ProcessStatus.wait(app);
      app.close();
      throw error;
    }
    // Start both processes before creating reader threads. Forking a second
    // process from the eval runtime while those threads are active can stall.
    pumpProcessOutput(app.stdout, Sys.stdout(), stdoutLock, done);
    pumpProcessOutput(app.stderr, Sys.stderr(), stderrLock, done);
    readers += 2;
    pumpProcessOutput(profilerProcess.stdout, Sys.stdout(), stdoutLock, done);
    pumpProcessOutput(profilerProcess.stderr, Sys.stderr(), stderrLock, done);
    readers += 2;
    var profilerStatus = profilerProcess.exitCode();
    if (profilerStatus != 0)
      app.kill();
    var runtimeStatus = ProcessStatus.wait(app);
    for (_ in 0...readers)
      done.wait();
    profilerProcess.close();
    app.close();
    Sys.stdout().flush();
    Sys.stderr().flush();
    if (profilerStatus != 0)
      throw new InternalError('Profiler capture did not finalize cleanly (status $profilerStatus)');
    var trace = profile.complete();
    Sys.println('Capture: $capture');
    if (trace != null)
      Sys.println('Perfetto trace: $trace (open it at https://ui.perfetto.dev)');
    ProcessRunner.run(profiler, ["report", "--top", "40", capture], projectDirectory, new Map());
    return runtimeStatus == 0 && trace == null ? 1 : runtimeStatus;
  }

  /** Identifies the lockfile's current state without reading it. */
  static function lockfileStamp(manifestPath:String):String {
    var path = Cli.lockfilePath(manifestPath);
    if (!FileSystem.exists(path))
      return "absent";
    var stat = FileSystem.stat(path);
    return '${stat.mtime.getTime()}:${stat.size}';
  }

  static function runtimeLibraryPath(home:String, extraDirectories:Array<String>):{name:String, value:String} {
    var directories = HashLinkPath.libraryPath(home).concat(extraDirectories);
    var variable = switch Sys.systemName() {
      case "Windows": "PATH";
      case "Mac": "DYLD_LIBRARY_PATH";
      case _: "LD_LIBRARY_PATH";
    };
    var existing = Sys.getEnv(variable);
    if (existing != null && existing.length > 0)
      directories.push(existing);
    return {name: variable, value: directories.join(Sys.systemName() == "Windows" ? ";" : ":")};
  }

  /**
		A variable's value that stays valid after the variable is set again. On HashLink for Windows, Sys.getEnv returns a
		String over the C runtime's own copy of the value, which Sys.putEnv frees.
	**/
  static function environmentCopy(name:String):Null<String> {
    var value = Sys.getEnv(name);
    return value == null ? null : haxe.io.Bytes.ofString(value).toString();
  }
}
