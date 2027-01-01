package cli.live;

import build.ProjectBuild;
import cli.ProfileCapture;
import compiler.core.InternalError;
import compiler.core.JsonText;
import compiler.core.JsonValues;
import compiler.core.Paths;
import compiler.core.Verbosity;
import platform.Console;
import platform.FileStatus;
import platform.HostFiles;
import platform.HostSystem;
import platform.OutputCapture;
import platform.ProcessRunner;
import platform.ProcessStatus;
import platform.Target;
import project.PackageManifest;
import project.ResolvedProject;
import project.ShaderInputs;
import std.bytes.Bytes;
import std.fs.Files;
import std.fs.WatchEvent;
import std.fs.Watcher;
import std.json.JsonValue;
import std.process.Child;
import std.process.Environment;
import std.process.ShellQuote;
import std.time.Clock;

/** Profiles every launch of a watched app into its own capture under root. */
typedef WatchProfiling = {
	final profiler:String;
	final root:String;
	final processName:String;
	final sources:Array<String>;
}

/** What a settled batch of edits touched, which decides how much of the build can be reused. */
typedef WatchChange = {
	/** Only Haxe sources changed, so the native packages need no rebuild. */
	final compilerOnly:Bool;

	/** The set of watched files changed, or one that is not Haxe: the resolved project may differ and must be resolved again. */
	final structural:Bool;
}

/** Host edit loop for a resolved Haxeon project. A failed build keeps the live process. */
class WatchRun {
	static inline final RESET = "\x1b[0m";
	static inline final DIM = "\x1b[2m";
	static inline final DIM_CYAN = "\x1b[2;36m";
	static inline final CYAN = "\x1b[36m";
	static inline final YELLOW = "\x1b[33m";
	static inline final GREEN = "\x1b[32m";

	static function formatLine(color:Bool, style:String, message:String):String
		return color ? DIM_CYAN + "haxeon:" + RESET + " " + style + message + RESET : "haxeon: " + message;

	public static function run(initial:ResolvedProject, runtime:String, output:String, arguments:Array<String>,
			liveHost:Null<String>, entry:String,
			profiling:Null<WatchProfiling>, rebuild:(WatchChange) -> Null<ResolvedProject>, verbosity:Verbosity,
			?session:build.BuildSession, runner:Bool = false, instrument:Bool = false,
			gcConcurrentMark:Bool = false, color:Bool = false):Int {
		var backend = Watcher.backend();
		if (backend == null)
			throw new InternalError("haxeon run --watch currently requires Linux, macOS or Windows");
		// Each edit's result goes to the events file too, and the app (and a live host) learns its path from the environment.
		var events = WatchEvents.pathFor(output),
			timings = WatchEvents.timingsEnabled(),
			rebuilds = 0;
		WatchEvents.reset(events);
		Environment.setVariable(WatchEvents.ENVIRONMENT, events);
		var project = initial,
			baseline = snapshot(project, null, instrument),
			logPath = output + ".watch.log",
			profile = startProfile(profiling),
			process:Null<Child> = launch(runtime, output, arguments, project.root, logPath, liveHost, entry, profile,
				runner, gcConcurrentMark, color),
			logOffset = 0,
			result = 0,
			lastFullScan = Clock.unixTime();
		var watched = watchedDirectories(project, baseline), watcher = openWatcher(watched, project);
		if (verbosity.atLeast(Verbosity.Detailed))
			println(formatLine(color, DIM, watcher == null
				? 'polling every $POLL_SECONDS s'
				: 'watching ${watched.length} directories ($backend)'));
		try {
			while (true) {
				// A notification wakes the loop at once; the timeout is the poll that backs it up, covering anything not watched.
				var saved:Array<WatchEvent> = [];
				if (watcher != null)
					saved = watcher.wait(POLL_SECONDS);
				else
					Clock.sleep(POLL_SECONDS);
				var notified = saved.length > 0;
				logOffset = printLog(logPath, logOffset);
				// The compiler worker would otherwise exit during a long pause, and the next edit would compile cold.
				if (session != null)
					session.keepWorkersAlive();
				var status = process != null ? ProcessStatus.poll(process) : null;
				if (status != null) {
					result = status;
					break;
				}
				// The app waits on its diagnostics port until the recorder resumes it, so a recorder that failed would leave it held.
				var recorderStatus = profile == null ? null : profile.recorderFailure();
				if (profile != null && recorderStatus != null) {
					Console.writeError(formatLine(color, YELLOW,
						'the profiler stopped while the app was running (status $recorderStatus); stopping the app. See ${profile.recorderLog()}')
						+ "\n");
					if (process != null) {
						kill(process);
						ProcessStatus.wait(process);
					}
					result = 1;
					break;
				}
				// Scan once the save has finished, not halfway through it and then again.
				var notifiedAt = timings ? Clock.unixTime() : 0.0;
				if (watcher != null && notified)
					saved = coalesce(watcher, saved);
				var coalescedAt = timings ? Clock.unixTime() : 0.0;
				// After a notification only the paths it named are compared again (`refresh`); without notifications, run a
				// backup full scan only every BACKUP_POLL_SECONDS when an OS watcher is active.
				var observed:Null<Map<String, String>> = null;
				if (notified) {
					observed = refresh(project, baseline, saved, instrument);
					if (observed == null) {
						observed = snapshot(project, null, instrument);
						lastFullScan = Clock.unixTime();
					}
				} else if (watcher == null || Clock.unixTime() - lastFullScan >= BACKUP_POLL_SECONDS) {
					observed = snapshot(project, null, instrument);
					lastFullScan = Clock.unixTime();
				} else {
					observed = baseline;
				}
				var scannedAt = timings ? Clock.unixTime() : 0.0;
				if (same(baseline, observed)) {
					// Writes that are not edits (the app's log, build output) also notify; do not scan again for them at once.
					if (notified)
						Clock.sleep(NOTIFIED_IDLE_SECONDS);
					else if (session != null)
						// No save is pending and the sources are as the last build found them: what it left for later is done now.
						session.runIdleWork();
					continue;
				}
				var previous = baseline;
				baseline = observed;
				while (true) {
					// With notifications the scan saw a finished save unless one arrived while it ran; otherwise wait out a polling
					// interval and compare again.
					if (watcher != null) {
						var more = watcher.wait(0);
						if (more.length == 0)
							break;
						observed = refresh(project, baseline, coalesce(watcher, more), instrument);
						if (observed == null)
							observed = snapshot(project, null, instrument);
					} else {
						Clock.sleep(0.5);
						observed = snapshot(project, null, instrument);
					}
					if (same(baseline, observed))
						break;
					baseline = observed;
				}
				// Under HAXEON_WATCH_TIMINGS=1: how the time from the notification to the build went (ms).
				if (timings)
					WatchEvents.mark('detect coalesce=${Math.round((coalescedAt - notifiedAt) * 1000)} scan=${Math.round((scannedAt - coalescedAt) * 1000)} settle=${Math.round((Clock.unixTime() - scannedAt) * 1000)}');
				var change = classify(previous, baseline),
					compilerOnly = change.compilerOnly;
				println(formatLine(color, CYAN,
					"source changed; rebuilding" + (compilerOnly ? " Haxe code" : " project")));
				// `baseline` stays the snapshot this build started from: a save that lands while it runs differs from it, so the
				// next pass builds again. Snapshotting after the build would take such a save as built.
				var build = ++rebuilds;
				rotateEvents(events);
				WatchEvents.emit(events, "rebuild-started", build, null, null, changedPaths(previous, baseline));
				// The build's output streams into the events file as it prints: its console is not where anyone looks.
				// Lines are queued under the capture lock and appended in batches (WatchEventLines), all before the result event.
				var lines = new WatchEventLines(events, build);
				OutputCapture.begin(lines.add);
				var updated = try rebuild(change) catch (error:Exception) {
					OutputCapture.end();
					lines.close();
					throw error;
				}
				OutputCapture.end();
				if (timings)
					WatchEvents.mark("rebuild-returned");
				lines.close();
				if (timings)
					WatchEvents.mark("lines-closed");
				if (updated == null) {
					Console.writeError(formatLine(color, YELLOW,
						"build failed; keeping the current app open") + "\n");
					WatchEvents.emit(events, "build-failed", build);
					continue;
				}
				// A project resolved again may watch other directories; an edit of Haxe contents keeps the same one.
				if (updated != project)
					watcher = reopenWatcher(watcher, updated, instrument);
				project = updated;
				var published = liveHost == null ? null : publication(output);
				WatchEvents.emit(events, "build-ok", build, published == null ? null : published.revision);
				if (liveHost != null && compilerOnly && published != null)
					WatchEvents.emit(events, "patch-published", build, published.revision, null, null,
						published.reloadReasons);
				if (liveHost != null && compilerOnly) {
					if (profile != null)
						profile.keepRevision(output);
					continue;
				}
				logOffset = printLog(logPath, logOffset);
				var exited = process != null ? ProcessStatus.poll(process) : null;
				if (exited != null) {
					result = exited;
					break;
				}
				if (process != null) {
					kill(process);
					ProcessStatus.wait(process);
					process.close();
					process = null;
				}
				finishProfile(profile, color);
				profile = startProfile(profiling);
				WatchEvents.emit(events, "reload", build, null, null, null, null, "restarting the app");
				process = launch(runtime, output, arguments, project.root, logPath, liveHost, entry, profile, runner,
					gcConcurrentMark, color);
				logOffset = 0;
			}
		} catch (error:Exception) {
			if (watcher != null)
				watcher.close();
			if (process != null)
				stop(process);
			finishProfile(profile, color);
			printLog(logPath, logOffset);
			throw error;
		}
		if (watcher != null)
			watcher.close();
		if (session != null)
			session.runIdleWork();
		if (process != null)
			process.close();
		finishProfile(profile, color);
		printLog(logPath, logOffset);
		return result;
	}

	/** Polling interval, which is also the longest an unwatched change waits to be noticed. */
	public static inline final POLL_SECONDS = 0.35;

	/** Backup full-project scan interval while an OS file watcher is active. */
	static inline final BACKUP_POLL_SECONDS = 5.0;

	/** A save counts as finished once no notification has arrived for this long. */
	static inline final COALESCE_SECONDS = 0.03;

	static inline final MAX_COALESCE_SECONDS = 0.5;

	static inline final NOTIFIED_IDLE_SECONDS = 0.1;

	/** A save's paths past this many are not compared one by one: the whole project is (a tree rewritten wholesale). */
	static inline final MAX_CHANGES = 4096;

	/**
		`events` and those that follow them until no notification has arrived for a moment. Bounded, so a tree that never goes
		quiet (an app logging under the root) still compiles.
	 **/
	public static function coalesce(watcher:Watcher, events:Array<WatchEvent>):Array<WatchEvent> {
		var quiet = Clock.unixTime() + MAX_COALESCE_SECONDS;
		while (Clock.unixTime() < quiet) {
			var more = watcher.wait(COALESCE_SECONDS);
			if (more.length == 0)
				break;
			events = events.concat(more);
		}
		return events;
	}

	static function reopenWatcher(old:Null<Watcher>, project:ResolvedProject, instrument:Bool):Null<Watcher> {
		if (old != null)
			old.close();
		return openWatcher(watchedDirectories(project, snapshot(project, null, instrument)), project);
	}

	/**
		A watcher of `directories` (a recursive one with everything under it) but the project's build output, which changes on
		every build and is never an edit; null when they cannot all be watched, and the loop polls instead.
	 **/
	public static function openWatcher(directories:Array<{path:String, recursive:Bool}>,
			project:ResolvedProject):Null<Watcher> {
		var watcher = switch Watcher.open() {
			case Ok(opened): opened;
			case Err(_): return null;
		};
		var refused = false;
		for (output in [project.buildDirectory, project.generatorDirectory])
			refused = refused || watcher.exclude(std.fs.Path.of(output)).isErr();
		for (directory in directories)
			refused = refused || watcher.add(std.fs.Path.of(directory.path), directory.recursive).isErr();
		if (refused)
			watcher.close();
		return refused ? null : watcher;
	}

	/** Package roots are watched recursively; watched files outside every root (native sources elsewhere) by their directory. */
	public static function watchedDirectories(project:ResolvedProject,
			files:Map<String, String>):Array<{
				path:String,
				recursive:Bool
			}> {
		var directories:Array<{path:String, recursive:Bool}> = [],
			roots:Array<String> = [];
		for (item in project.packages.packages) {
			var root = normalize(item.root), covered = false;
			for (other in roots)
				if (within(other, root))
					covered = true;
			if (covered)
				continue;
			roots = roots.filter(other -> !within(root, other));
			directories = directories.filter(directory -> !within(root, normalize(directory.path)));
			roots.push(root);
			directories.push({path: item.root, recursive: true});
		}
		var loose:Map<String, Bool> = [];
		for (path in files.keys()) {
			var directory = Paths.directory(path), key = normalize(directory);
			var covered = false;
			for (root in roots)
				if (within(root, key))
					covered = true;
			if (!covered && !loose.exists(key)) {
				loose.set(key, true);
				directories.push({path: directory, recursive: false});
			}
		}
		return directories;
	}

	static function normalize(path:String):String {
		var result = Paths.normalize(path);
		while (result.byteLength() > 1 && result.endsWith("/"))
			result = result.removeSuffix("/");
		return switch Environment.operatingSystem() {
			case Windows | MacOs: result.toLowerCase();
			case _: result;
		};
	}

	static function within(parent:String, child:String):Bool
		return child == parent || child.startsWith(parent + "/");

	static function startProfile(profiling:Null<WatchProfiling>):Null<ProfileCapture>
		return profiling == null ? null : new ProfileCapture(profiling.profiler,
			ProfileCapture.nextCapture(profiling.root), profiling.processName,
			profiling.sources);

	/** Called once the launch has exited: the recorder then finalizes its capture. */
	static function finishProfile(profile:Null<ProfileCapture>, color:Bool):Void {
		if (profile == null)
			return;
		var trace = profile.finishRecorder();
		if (trace != null)
			println(formatLine(color, profile.truncated ? YELLOW : GREEN,
				'${profile.truncated ? "partial profile" : "profile"} written to $trace (open it at https://ui.perfetto.dev)'));
	}

	static function stop(process:Child):Void {
		if (ProcessStatus.poll(process) == null)
			kill(process);
		ProcessStatus.wait(process);
		process.close();
	}

	/** On Windows the app runs under cmd.exe, so the whole tree must be stopped. */
	static function kill(process:Child):Void {
		if (HostSystem.isWindows()) {
			// Captured: taskkill reports every descendant, including ones already exiting.
			_ = ProcessRunner.capture("taskkill", ["/T", "/F", "/PID", '${process.pid}']);
		} else
			process.kill();
	}

	/**
		Empties the app's log before the next app starts. The shell's redirection truncates it too, but only once the new
		process runs: a read of the log before then would take the previous app's output for the new one's and skip as
		much of the new output. On Windows it also waits out the old app: taskkill /F returns before it has closed its
		handles, and while it still holds the log the new cmd.exe redirection fails and the relaunch exits at once.
	 **/
	static function releaseLog(path:String):Void {
		var deadline = Clock.unixTime() + 10.0;
		while (true) {
			try {
				HostFiles.writeText(path, "");
				return;
			} catch (error:Exception) {
				if (Clock.unixTime() > deadline)
					throw error;
				Clock.sleep(0.1);
			}
		}
	}

	static function launch(runtime:String, output:String, arguments:Array<String>, cwd:String, logPath:String,
			liveHost:Null<String>, entry:String,
			profile:Null<ProfileCapture>, runner:Bool, gcConcurrentMark:Bool, color:Bool):Child {
		var runtimeOptions = profile == null ? [] : profile.runtimeArguments();
		if (gcConcurrentMark && !runner)
			runtimeOptions = runtimeOptions.concat(["--gc-concurrent-mark"]);
		var program = liveHost == null ? [output].concat(arguments) : [
			liveHost,
			output,
			entry,
			JsonText.strings(arguments)
		];
		// An app's runner (docs/design/PROJECT_BUILDS.md) runs the module it is given by its option, the rest as its arguments.
		if (runner)
			program = ["--haxeon-module=" + program[0]].concat(program.slice(1));
		var commandArguments = [runtime].concat(runtimeOptions).concat(program);
		var command = "exec " + commandArguments.map(ShellQuote.posix).join(" ") + " > " + ShellQuote.posix(logPath)
			+ " 2>&1";
		// macOS strips DYLD_* from what the protected /bin/sh inherits, so the app would not find its native
		// libraries. Set the search path again inside the shell.
		var dyldPath = HostSystem.isMac() ? Environment.variable("DYLD_LIBRARY_PATH") : null;
		if (dyldPath != null && !dyldPath.isEmpty())
			command = "export DYLD_LIBRARY_PATH=" + ShellQuote.posix(dyldPath) + "; " + command;
		// Without arguments, Process runs a Windows line through cmd /C, which supplies the outer quotes.
		var windowsCommand = commandArguments.map(ShellQuote.windows).join(" ") + " > " + ShellQuote.windows(logPath)
			+ " 2>&1";
		releaseLog(logPath);
		var previous = Files.workingDirectory().toString();
		var process:Null<Child> = null;
		try {
			_ = Files.setWorkingDirectory(cwd);
			if (profile != null)
				profile.keepBytecode(output);
			var started = HostSystem.isWindows()
				? ProcessStatus.start(windowsCommand) : ProcessStatus.start("/bin/sh", [
					"-c",
					command
				]);
			process = started;
			_ = Files.setWorkingDirectory(previous);
			// The app waits on its diagnostics port until the recorder attaches.
			if (profile != null)
				profile.startRecorder();
			println(formatLine(color, CYAN,
				'running $output' + (profile == null ? "" : ' (profiling to ${profile.capture})')));
			// Tools that read the watch's output from a file wait for this line, and an app that prints nothing would leave
			// it in the buffer.
			Console.flush();
			return started;
		} catch (error:Exception) {
			_ = Files.setWorkingDirectory(previous);
			if (process != null)
				stop(process);
			throw error;
		}
	}

	static function printLog(path:String, offset:Int):Int {
		if (!HostFiles.exists(path))
			return offset;
		var size = HostFiles.status(path).size;
		if (size <= offset)
			return size;
		scoped var input = HostFiles.open(path, Read);
		input.seek(offset, Start).unwrap();
		var added = Bytes.alloc(size - offset);
		HostFiles.readExactly(input, added, 0, added.length);
		Console.write(added.toString());
		Console.flush();
		return size;
	}

	/**
		Each watched file's modification time and size. One stat per file: the same scan with `exists` and `isDirectory`
		before each stat made four calls per file and took ~105 ms for the editor's 1,224 files, twice per save.
	 **/
	public static function snapshot(project:ResolvedProject, ?target:Target,
			instrument:Bool = false):Map<String, String> {
		var result:Map<String, String> = [];
		for (item in project.packages.packages) {
			record(item.manifestPath, result);
			record(Paths.join([item.root, PackageManifest.TOML_NAME]), result);
			for (root in item.sourceRoots)
				collect(root, "hx", result);
			for (path in item.ffiInterfaces)
				record(path, result);
			for (path in item.ffiProjections)
				record(path, result);
			for (path in item.nativeSources)
				record(path, result);
			if (item.nativeSources.length > 0)
				for (directory in item.includeDirs) {
					collect(directory, "h", result);
					collect(directory, "hpp", result);
				}
			for (path in item.nativeCMakeInputs)
				record(path, result);
		}
		if (project.manifest.app != null)
			record(Paths.join([project.root, AppRunner.hostPlatform(), "CMakeLists.txt"]), result);
		var shaderRoots = ShaderInputs.roots(project);
		if (shaderRoots.length > 0) {
			for (root in shaderRoots)
				collect(root, "glsl", result);
			var generated = ShaderInputs.output(ProjectBuild.outputDirectory(project, instrument),
				target == null ? Target.detectHost() : target);
			var dependencies = ShaderInputs.dependencies(generated);
			if (HostFiles.exists(dependencies))
				for (line in HostFiles.readText(dependencies).split("\n"))
					if (line != "")
						record(line, result);
		}
		return result;
	}

	/**
		`before` (a snapshot) with the paths `events` report compared again, or null when the whole
		project must be scanned: changes were lost, a directory was added, removed or renamed, or a manifest changed, any of
		which can change which files a snapshot lists. A reported path the snapshot has is recorded again (or dropped when it
		is gone); a new file is added when a snapshot would list it (a Haxe source under a source root, a shader under a shader
		root, or a declared FFI, native or CMake input); other paths (the app's logs, editor backups) are not the project's.
		A poll still compares everything whenever no notification arrives, which bounds what a missed notification costs.
	 **/
	static function refresh(project:ResolvedProject, before:Map<String, String>,
			events:Array<WatchEvent>, instrument:Bool):Null<Map<String, String>> {
		if (events.length > MAX_CHANGES)
			return null;
		var changed:Array<String> = [];
		for (event in events)
			switch event {
				case Changed(path, _): changed.push(path.toString());
				case Rescan: return null;
			}
		var known:Map<String, String> = [];
		var knownDirs:Map<String, Bool> = [];
		for (path in before.keys()) {
			var norm = normalize(path);
			known.set(norm, path);
			var parts = norm.splitOnceLast("/");
			while (parts != null && !parts.before.isEmpty()) {
				var dir = parts.before;
				if (knownDirs.exists(dir))
					break;
				knownDirs.set(dir, true);
				parts = dir.splitOnceLast("/");
			}
		}
		var sources:Array<String> = [], shaders:Array<String> = [], declared:Map<String, Bool> = [];
		for (item in project.packages.packages) {
			for (root in item.sourceRoots)
				sources.push(normalize(root));
			for (list in [item.ffiInterfaces, item.ffiProjections, item.nativeSources, item.nativeCMakeInputs])
				for (path in list)
					declared.set(normalize(path), true);
			for (gen in item.generators)
				declared.set(normalize(gen.inputPath), true);
		}
		var shaderRoots = ShaderInputs.roots(project);
		for (root in shaderRoots)
			shaders.push(normalize(root));
		if (shaderRoots.length > 0) {
			var generated = ShaderInputs.output(ProjectBuild.outputDirectory(project, instrument),
				Target.detectHost());
			var dependencies = ShaderInputs.dependencies(generated);
			if (HostFiles.exists(dependencies))
				for (line in HostFiles.readText(dependencies).split("\n"))
					if (line != "")
						declared.set(normalize(line), true);
		}
		var result = before.copy();
		for (path in changed) {
			var key = normalize(path), name = Paths.withoutDirectory(key);
			if (name == PackageManifest.TOML_NAME.toLowerCase() || name == PackageManifest.TOML_NAME)
				return null;
			var existing = known.get(key), stat = statOrNull(path);
			if (stat != null && isDirectory(stat))
				return null;
			if (existing != null) {
				// A case-only rename on Windows/macOS changes the module's spelling and requires a full snapshot.
				if (Paths.normalize(path) != Paths.normalize(existing))
					return null;
				if (stat == null)
					result.remove(existing);
				else
					result.set(existing, signature(existing, stat));
				continue;
			}
			if (stat == null) {
				// A directory that held listed files went away (deleted, or renamed: its new name is reported as added).
				if (knownDirs.exists(key))
					return null;
				continue;
			}
			// Match `collect()`'s case-sensitive extension check against the actual path rather than lowercased `key`.
			var extension = Paths.extension(path), listed = declared.exists(key);
			if (!listed && extension == "hx")
				for (root in sources)
					if (within(root, key))
						listed = true;
			if (!listed && extension == "glsl")
				for (root in shaders)
					if (within(root, key))
						listed = true;
			// A new file a snapshot would list, spelled as its listing spells it (Paths.join normalizes to '/').
			if (listed) {
				var spelled = Paths.normalize(path);
				result.set(spelled, signature(spelled, stat));
			}
		}
		return result;
	}

	/** Records `path` if it is a file; a missing path or a directory is left out. */
	static function record(path:String, result:Map<String, String>):Void {
		var normalized = Paths.normalize(path);
		var stat = statOrNull(normalized);
		if (stat != null && !isDirectory(stat))
			result.set(normalized, signature(normalized, stat));
	}

	static function collect(root:String, extension:String, result:Map<String, String>):Void {
		var stat = statOrNull(root);
		if (stat == null)
			return;
		if (!isDirectory(stat)) {
			if (Paths.extension(root) == extension)
				result.set(root, signature(root, stat));
			return;
		}
		for (name in HostFiles.readDirectory(root)) {
			var path = Paths.join([root, name]), entry = statOrNull(path);
			if (entry == null)
				continue;
			if (isDirectory(entry))
				collect(path, extension, result);
			else if (Paths.extension(path) == extension)
				result.set(path, signature(path, entry));
		}
	}

	/** Null for a path that does not exist (or vanished since its directory was listed). */
	static function statOrNull(path:String):Null<FileStatus> {
		try {
			return HostFiles.status(path);
		} catch (_:Exception) {
			return null;
		}
	}

	static inline function isDirectory(stat:FileStatus):Bool
		return (stat.mode & 0xF000) == 0x4000;

	/**
		A file's modification time and size, and for a file modified in the last `RACY_SECONDS` its content's digest too (`sameFile`).
		The time has a resolution of one second, so a save of the same size within the second of the one before it (one digit for
		another) would otherwise look unchanged and never be built.
	 **/
	static function signature(path:String, stat:FileStatus):String {
		var modified = stat.modifiedMilliseconds, text = '$modified:${stat.size}';
		if (Clock.unixTime() * 1000 - modified >= RACY_SECONDS * 1000.0)
			return text;
		var digest = digestOrNull(path);
		return digest == null ? text : text + ":" + digest;
	}

	static inline final RACY_SECONDS = 2.0;

	static function digestOrNull(path:String):Null<String> {
		try {
			return std.crypto.Sha256.digest(HostFiles.readBytes(path)).toHex();
		} catch (_:Exception) {
			return null;
		}
	}

	/**
		Whether the file at `path` is unchanged from its signature in an earlier snapshot (`before`) to a later one (`after`). With
		the same time and size, an earlier signature without a digest was taken once no write could share that time any more, so the
		file is unchanged; one with a digest is compared with the later digest, or with the file's when the later has none.
	 **/
	static function sameFile(path:String, before:Null<String>, after:Null<String>):Bool {
		if (before == after)
			return true;
		if (before == null || after == null)
			return false;
		var earlier = before.split(":"), later = after.split(":");
		if (earlier[0] != later[0] || earlier[1] != later[1])
			return false;
		if (earlier.length < 3)
			return true;
		var laterDigest:Null<String> = later.length < 3 ? digestOrNull(path) : later[2];
		return earlier[2] == laterDigest;
	}

	public static function same(a:Map<String, String>, b:Map<String, String>):Bool {
		for (path in a.keys())
			if (!sameFile(path, a.get(path), b.get(path)))
				return false;
		for (path in b.keys())
			if (!a.exists(path))
				return false;
		return true;
	}

	/** Resolution reads manifests and the files under the source roots, so editing a Haxe file's contents cannot change its result. */
	public static function classify(before:Map<String, String>, after:Map<String, String>):WatchChange {
		var compilerOnly = haxeOnly(before, after), structural = !compilerOnly;
		if (!structural) {
			for (path in before.keys())
				if (!after.exists(path))
					structural = true;
			for (path in after.keys())
				if (!before.exists(path))
					structural = true;
		}
		return {compilerOnly: compilerOnly, structural: structural};
	}

	static function haxeOnly(before:Map<String, String>, after:Map<String, String>):Bool {
		for (path in before.keys())
			if (!sameFile(path, before.get(path), after.get(path)) && Paths.extension(path) != "hx")
				return false;
		for (path in after.keys())
			if (!before.exists(path) && Paths.extension(path) != "hx")
				return false;
		return true;
	}

	/** Moves a file that grew past `WatchEvents.MAX_BYTES` to `<file>.1`, so a long session keeps the recent events and a bounded file. */
	static function rotateEvents(path:String):Void {
		try {
			if (!HostFiles.exists(path) || HostFiles.status(path).size < WatchEvents.MAX_BYTES)
				return;
			var previous = path + ".1";
			if (HostFiles.exists(previous))
				HostFiles.deleteFile(previous);
			HostFiles.rename(path, previous);
		} catch (_:Exception) {
			WatchEvents.reset(path);
		}
	}

	/** Paths that differ between two watch snapshots, sorted. */
	static function changedPaths(before:Map<String, String>, after:Map<String, String>):Array<String> {
		var result:Array<String> = [];
		for (path in after.keys())
			if (!sameFile(path, before.get(path), after.get(path)))
				result.push(path);
		for (path in before.keys())
			if (!after.exists(path))
				result.push(path);
		std.Comparison.sort(result);
		return result;
	}

	/** The revision and reload reasons of the live publication the compiler just wrote, or null without one. */
	static function publication(output:String):Null<{revision:Int, reloadReasons:Array<String>}> {
		try {
			var value = JsonValues.parse(HostFiles.readText(output + ".live.patch.json")),
				revision = JsonText.intOf(value.field("revision"));
			if (revision == null)
				return null;
			var reasons = JsonText.field(value, "reloadReasons");
			function describe(reason:JsonValue):String {
				var code = JsonText.field(reason, "code"), entity = JsonText.field(reason, "entityId");
				if (code == null)
					return JsonValues.display(reason);
				return entity == null ? JsonValues.display(code) : JsonValues.display(code) + " "
					+ JsonValues.display(entity);
			}
			var described = reasons == null ? [] : [for (reason in JsonValues.items(reasons)) describe(reason)];
			if (JsonText.field(value, "requiresReload")?.asBool() == true && described.length == 0)
				described.push("the build requires a reload");
			return {revision: revision, reloadReasons: described};
		} catch (_:Exception) {
			return null;
		}
	}
}
