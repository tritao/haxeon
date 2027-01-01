package cli.live;

import build.LiveEntryPoints;
import cli.live.LivePublication.LiveDescription;
import compiler.core.InternalError;
import compiler.core.JsonText;
import compiler.core.JsonValues;
import compiler.driver.LiveRefusal;
import platform.Console;
import platform.HostFiles;
import std.code.CodeError;
import std.code.LoadedModule;
import std.code.Patch;
import std.encoding.Base64;
import std.process.Environment;
import std.profile.ProfileSpan;
import std.time.Clock;

private typedef FullModule = {
	final module:std.bytes.Bytes;
	final identity:std.bytes.Bytes;
}

/** Stable process that calls one application pump step at a time. */
class LiveHost {
	/**
	 * `haxeon run --watch --strict-live`: an edit that cannot patch is reported and left out instead of reloading the
	 * module, so a reload the edit should not have needed cannot pass unnoticed. That includes the builds of a compiler that
	 * lost the running module's history (a new compiler session, after a worker crash say, or one that numbers the module
	 * from scratch): none of them can patch, so each is refused, and starting the app afresh loads the latest.
	 */
	static final strict:Bool = Environment.variable("HAXEON_LIVE_STRICT") == "1";

	static final color:Bool = detectColor();

	static inline final RESET = "\x1b[0m";
	static inline final DIM = "\x1b[2m";
	static inline final DIM_CYAN = "\x1b[2;36m";
	static inline final GREEN = "\x1b[32m";
	static inline final YELLOW = "\x1b[33m";
	static inline final BOLD_YELLOW = "\x1b[1;33m";

	static function detectColor():Bool {
		var noColor = Environment.variable("NO_COLOR");
		if (noColor != null && noColor != "")
			return false;
		var liveColor = Environment.variable("HAXEON_LIVE_COLOR");
		if (liveColor != null && liveColor != "")
			return liveColor == "1";
		return Environment.variable("TERM") != "dumb" && Environment.variable("HAXEON_STDERR_TERMINAL") == "1";
	}

	static function main():Void {
		var args = Environment.arguments();
		if (args.length != 3)
			throw new InternalError("Usage: LiveHost <module.hl> <entry> <arguments-json>");
		var path = args[0], entry = args[1], arguments = args[2];
		// An application that starts another copy of itself (a second window) starts it through a host the same way.
		Environment.setVariable("HAXEON_LIVE_MODULE", HostFiles.absolutePath(path));
		Environment.setVariable("HAXEON_LIVE_ENTRY", entry);
		var stamp = readStamp(path);
		var description = readDescription(path);
		// The compiler publishes a patch before the full module, so the description can lead the module files.
		// Nothing is on screen yet, so waiting here is cheap; a compiler that writes no marker is trusted after a second.
		var waitingSince = Clock.unixTime(),
			loadedBytes = readFullModule(path, description, false);
		while (loadedBytes == null) {
			Clock.sleep(0.02);
			stamp = readStamp(path);
			description = readDescription(path);
			loadedBytes = readFullModule(path, description, Clock.unixTime() - waitingSince > 1.0);
		}
		var module = LoadedModule.load(loadedBytes.module, loadedBytes.identity).unwrap();
		var revision = description.revision;
		var rejectedPublication = "";
		// Strict mode: why the compiler no longer has the running module's history, once a build showed it. No build of that
		// compiler can patch this app again, so each is refused; starting the app afresh loads the latest.
		var lostHistory:Null<String> = null;
		// A reload whose full module is not published yet waits here while the current module keeps running.
		var pendingReload:Null<LiveDescription> = null, pendingSince = 0.0;
		try {
			module.callStringArg(entryPoint(module, entry + "." + LiveEntryPoints.START), arguments);
			var running = true;
			while (running) {
				running = module.callInt(entryPoint(module, entry + "." + LiveEntryPoints.TICK)) != 0;
				var published = readStamp(path);
				var seenAt = Clock.unixTime();
				var candidate = published == null || published != stamp ? tryDescription(path) : null;
				var describedAt = Clock.unixTime();
				if (candidate != null)
					stamp = published;
				if (candidate != null
					&& (candidate.revision != revision || candidate.moduleIdentity != description.moduleIdentity)
					&& publicationKey(candidate) != rejectedPublication) {
					// The same module numbered from scratch is a history the running module never had, like a new session.
					var restarted = candidate.moduleIdentity == description.moduleIdentity
						&& candidate.revision < revision,
						sameHistory = candidate.moduleIdentity == description.moduleIdentity && !restarted,
						patchable = LivePublication.canPatch(description, candidate);
					if (strict && !sameHistory && lostHistory == null)
						lostHistory = reloadCause(description, candidate);
					if (strict && lostHistory != null)
						rejectedPublication = refuse(path, description, revision, candidate,
							'the compiler no longer has the history of the running module ($lostHistory), so none of its builds can patch it; restart the app to load revision ${candidate.revision}',
							false);
					else if (strict && sameHistory && candidate.patchAvailable && !candidate.requiresReload
						&& candidate.baseRevision >= 0
						&& candidate.baseRevision != revision)
						rejectedPublication = refuse(path, description, revision, candidate,
							'its patch applies to revision ${candidate.baseRevision}, which this app refused; the next build patches revision $revision',
							true);
					else if (patchable) {
						var failure:Null<String> = null, applied = false, held = false, readAt = describedAt;
						// The app's hooks that threw: its errors, reported apart. The patch's outcome is what the runtime did.
						var hookErrors:Array<String> = [];
						ProfileSpan.begin("live.patch");
						try {
							var patchBytes = HostFiles.readBytes(path + ".hlp");
							readAt = Clock.unixTime();
							// An app that rebuilds its UI from its code lets go of it around the patch (`LoadedModule.applyRebuilding`).
							switch module.applyRebuilding(new Patch(revision, candidate.revision, patchBytes,
								candidate.changedFunctions),
								module.functionId(entry + "." + LiveEntryPoints.RELEASE),
								module.functionId(entry + "." + LiveEntryPoints.REBUILD),
								(rebuilding,
								error) -> hookErrors.push('$entry.${rebuilding ? LiveEntryPoints.REBUILD : LiveEntryPoints.RELEASE}() threw: $error')) {
								case Ok(_):
									applied = true;
								case Err(error):
									failure = error.describe();
									applied = error.match(MigrationFailed(_));
									// Closures the app stored still reach a function the edit drops; the message names it and what holds them.
									held = error.match(ClosuresHeld(_));
							}
						} catch (error:Exception) {
							failure = '$error';
						}
						ProfileSpan.end("live.patch");
						for (error in hookErrors)
							reportStyled(YELLOW, 'warning: $error');
						if (applied) {
							// The summary stands in for the 1 MB full description.
							description = candidate;
							revision = candidate.revision;
							rejectedPublication = "";
						}
						if (failure == null) {
							reportStyled(DIM,
								'patch timing ms: description=${Math.round((describedAt - seenAt) * 1000)} read=${Math.round((readAt - describedAt) * 1000)} apply=${Math.round((Clock.unixTime() - readAt) * 1000)}');
							reportStyled(GREEN, 'patched live module to revision $revision');
							event("patch-applied", revision, 'patched the running app to revision $revision');
						} else if (applied && strict) {
							// The revision runs and cannot be taken back; the objects that missed their initializers stay as they are.
							banner('LIVE PATCH INCOMPLETE (--strict-live): revision $revision runs, but objects made before it lack field values', [
								failure,
								'those fields hold zero values (null, 0, false); restart the app to run revision $revision from a fresh state'
							]);
							event("patch-applied", revision,
								'revision $revision runs, but objects made before it lack field values: $failure');
						} else if (strict)
							rejectedPublication = refuse(path, description, revision, candidate,
								held ? failure : 'the runtime rejected its patch: $failure', true);
						else {
							reportStyled(YELLOW, applied ? 'patch incomplete; reloading module: $failure'
								: 'patch rejected; reloading module: $failure');
							event("reload", candidate.revision,
								(applied ? 'patch incomplete; reloading the module: '
								: 'patch rejected; reloading the module: ') + failure);
							var full = completeDescription(path, candidate);
							if (full == null)
								rejectedPublication = publicationKey(candidate);
							else {
								pendingReload = full;
								pendingSince = Clock.unixTime();
							}
						}
					} else if (strict)
						rejectedPublication = refuse(path, description, revision, candidate,
							reloadCause(description, candidate), true);
					else {
						reportStyled(YELLOW,
							'revision ${candidate.revision} cannot patch revision $revision (${reloadCause(description, candidate)}); reloading module');
						event("reload", candidate.revision,
							'revision ${candidate.revision} cannot patch revision $revision (${reloadCause(description, candidate)}); reloading the module');
						var full = completeDescription(path, candidate);
						if (full == null)
							rejectedPublication = publicationKey(candidate);
						else {
							pendingReload = full;
							pendingSince = Clock.unixTime();
						}
					}
				}
				var pending = pendingReload;
				if (pending != null) {
					// Never block the app's thread on the compiler: check once per tick. A compiler that writes no marker
					// is trusted after a few seconds.
					var bytes = readFullModule(path, pending, Clock.unixTime() - pendingSince > 3.0);
					if (bytes != null) {
						pendingReload = null;
						var replacement = reload(module, description, pending, bytes, entry, arguments);
						if (replacement == null) {
							rejectedPublication = publicationKey(pending);
							event("patch-rejected", pending.revision,
								'reloading to revision ${pending.revision} failed; still running revision $revision (see the app log)');
						} else {
							module = replacement;
							description = pending;
							revision = pending.revision;
							rejectedPublication = "";
							event("reload", revision, 'reloaded the module at revision $revision');
						}
					}
				}
			}
			var status = module.callInt(entryPoint(module, entry + "." + LiveEntryPoints.CLOSE));
			if (status != 0)
				Environment.exit(status);
		} catch (error:Exception) {
			try
				module.callInt(entryPoint(module, entry + "." + LiveEntryPoints.CLOSE))
			catch (_:Exception) {}
			module.dispose();
			throw error;
		}
		module.dispose();
	}

	static function reload(current:LoadedModule, previous:LiveDescription, next:LiveDescription, bytes:FullModule,
			entry:String,
			arguments:String):Null<LoadedModule> {
		ProfileSpan.begin("live.reload");
		var replacement = try reloadModule(current, previous, next, bytes, entry,
			arguments) catch (error:Exception) {
				ProfileSpan.end("live.reload");
				throw error;
			}
		ProfileSpan.end("live.reload");
		return replacement;
	}

	static function reloadModule(current:LoadedModule, previous:LiveDescription, next:LiveDescription, bytes:FullModule,
			entry:String,
			arguments:String):Null<LoadedModule> {
		var state = try current.callString(entryPoint(current, entry + "." + LiveEntryPoints.SAVE_STATE))
			catch (error:Exception) {
				reportStyled(YELLOW,
					'could not save live state; keeping revision ${previous.revision}: ${error}');
				return null;
			}
		if (state == null) {
			reportStyled(YELLOW, 'could not save live state; keeping revision ${previous.revision}: '
				+ '$entry.${LiveEntryPoints.SAVE_STATE} returned null');
			return null;
		}
		var replacement:LoadedModule;
		try {
			replacement = LoadedModule.load(bytes.module, bytes.identity).unwrap();
		} catch (error:Exception) {
			reportStyled(YELLOW,
				'could not load replacement; keeping revision ${previous.revision}: ${error}');
			return null;
		}
		var oldClosed = false;
		try {
			oldClosed = true;
			current.callInt(entryPoint(current, entry + "." + LiveEntryPoints.CLOSE));
			replacement.callStringArg(entryPoint(replacement, entry + "." + LiveEntryPoints.START), arguments);
			replacement.callStringArg(entryPoint(replacement, entry + "." + LiveEntryPoints.RESTORE_STATE),
				state);
			try
				current.dispose()
			catch (error:Exception)
				reportStyled(YELLOW, 'previous module retirement is pending: ${error}');
			reportStyled(YELLOW, 'reloaded live module to revision ${next.revision}');
			return replacement;
		} catch (error:Exception) {
			try
				replacement.callInt(entryPoint(replacement, entry + "." + LiveEntryPoints.CLOSE))
			catch (_:Exception) {}
			try
				replacement.dispose()
			catch (_:Exception) {}
			if (oldClosed) {
				current.callStringArg(entryPoint(current, entry + "." + LiveEntryPoints.START), arguments);
				current.callStringArg(entryPoint(current, entry + "." + LiveEntryPoints.RESTORE_STATE),
					state);
			}
			reportStyled(YELLOW, 'reload failed; restored revision ${previous.revision}: ${error}');
			return null;
		}
	}

	static function reloadCause(current:LiveDescription, candidate:LiveDescription):String {
		if (candidate.moduleIdentity != current.moduleIdentity)
			return 'module identity changed from ${current.moduleIdentity} to ${candidate.moduleIdentity}';
		if (candidate.revision < current.revision)
			return 'the compiler numbered the module from scratch';
		if (candidate.baseRevision != current.revision)
			return 'patch base revision ${candidate.baseRevision} does not match runtime revision ${current.revision}';
		if (candidate.requiresReload)
			return 'the build requires a reload'
				+ (candidate.reloadReasons.length == 0 ? '' : ': ' + candidate.reloadReasons.join(", "));
		return 'the build carries no patch';
	}

	/**
	 * Strict mode: the running revision stays, and the edit is reported where it cannot be missed. With `recordForCompiler`
	 * the compiler is told in `<module>.live.refused` (`LiveRefusal`), so its next build patches the revision this app runs
	 * instead of the refused one. Returns the refused publication's key, which the host passes over from then on.
	 */
	static function refuse(path:String, current:LiveDescription, revision:Int, candidate:LiveDescription, cause:String,
			recordForCompiler:Bool):String {
		if (recordForCompiler)
			switch std.fs.Files.writeAtomic(std.fs.Path.of(LiveRefusal.path(path)),
				std.bytes.Bytes.ofString(new LiveRefusal(current.moduleIdentity, revision,
				candidate.revision).encode())) {
				case Ok(_):
				case Err(error):
					reportStyled(YELLOW, 'could not tell the compiler about the refusal: ${error.describe()}');
			}
		banner('LIVE PATCH REFUSED (--strict-live): revision ${candidate.revision} was not applied; still running revision $revision',
			recordForCompiler ? [
				cause,
				'the next build patches revision $revision with the refused edits in it'
			] : [cause]);
		event("patch-rejected", candidate.revision,
			'revision ${candidate.revision} refused, still running revision $revision: $cause');
		return publicationKey(candidate);
	}

	/** The strict-mode banner: a headline and the lines that explain it, framed so a log reader cannot miss them. */
	static function banner(headline:String, lines:Array<String>):Void {
		reportStyled(BOLD_YELLOW, '================================================================');
		reportStyled(BOLD_YELLOW, headline);
		for (line in lines)
			reportStyled(YELLOW, line);
		reportStyled(BOLD_YELLOW, '================================================================');
	}

	/** The watch's events file (`WatchEvents`), when a watcher started this host. */
	static final events:Null<String> = WatchEvents.current();

	/** Tells the watched app and tools what the host did with a publication: `revision` is the one the event is about. */
	static function event(kind:String, revision:Int, message:String):Void
		WatchEvents.emit(events, kind, null, revision, null, null, null, message);

	/** Flushes each message because the watcher redirects this process's output to a log file. */
	static function reportStyled(style:String, message:String):Void {
		println(color ? DIM_CYAN + "haxeon:" + RESET + " " + style + message + RESET : "haxeon: " + message);
		Console.flush();
	}

	/**
	 * The full module and its identity when the compiler's `.live.full` marker says they belong to `target`, checking the
	 * marker again after reading; null when they don't yet (a newer build may be landing). With `trustMissing`, files with
	 * no marker and no `.live.stamp` at all are taken when `.hli` matches `target`, which is what a compiler that writes no
	 * marker leaves; a compiler that writes `.live.stamp` deletes `.live.full` while writing the full module after a patch,
	 * so its missing marker is never trusted. Never waits.
	 */
	static function readFullModule(path:String, target:LiveDescription, trustMissing:Bool):Null<FullModule> {
		var wanted = publicationKey(target), marker = readMarker(path);
		if (marker == wanted) {
			var bytes:FullModule = {module: HostFiles.readBytes(path), identity: HostFiles.readBytes(path + ".hli")};
			if (readMarker(path) == wanted)
				return bytes;
			return null;
		}
		if (marker == null && trustMissing && readStamp(path) == null) {
			var bytes:FullModule = {module: HostFiles.readBytes(path), identity: HostFiles.readBytes(path + ".hli")};
			if (identityMatches(bytes.identity, target))
				return bytes;
		}
		return null;
	}

	static function identityMatches(identity:std.bytes.Bytes, target:LiveDescription):Bool {
		if (identity.length < 24 || identity.getString(0, 3) != "HLI" || identity.get(3) != 4)
			return false;
		return Base64.encode(identity.sub(4, 16)) == target.moduleIdentity && identity.getInt32(20) == target.revision;
	}

	static function readMarker(path:String):Null<String> {
		try
			return HostFiles.readText(path + ".live.full")
		catch (_:Exception)
			return null;
	}

	static function publicationKey(description:LiveDescription):String
		return description.moduleIdentity + ":" + description.revision;

	/** The publication key the compiler stamps beside the description; null when a compiler that writes no stamp built it. */
	static function readStamp(path:String):Null<String> {
		try
			return HostFiles.readText(path + ".live.stamp")
		catch (_:Exception)
			return null;
	}

	/** Built field by field, and validated before the host attempts a patch. */
	static function readDescription(path:String, file:String = ".live.json"):LiveDescription {
		var value = JsonValues.parse(HostFiles.readText(path + file));
		var changed = JsonText.field(value, "changedFunctions"),
			reasons = JsonText.field(value, "reloadReasons"),
			identity = JsonValues.text(value.field("moduleIdentity")),
			base = JsonText.field(value, "baseRevision");
		if (changed == null || identity == null)
			throw new InternalError('Incomplete live description "$path$file"');
		return {
			revision: JsonValues.int(value.field("revision")),
			baseRevision: base == null ? -1 : JsonValues.int(base),
			moduleIdentity: identity,
			requiresReload: JsonText.field(value, "requiresReload")?.asBool() == true,
			reloadReasons: reasons == null ? [] : [
				for (reason in JsonValues.items(reasons))
					JsonValues.display(reason.field("code")) + " " + JsonValues.display(reason.field("entityId"))
			],
			patchAvailable: JsonText.field(value, "patchAvailable")?.asBool() == true,
			changedFunctions: [for (name in JsonValues.items(changed)) JsonValues.display(name)]
		};
	}

	/** The small summary the compiler writes beside the description, which a patch is applied from. */
	static function tryDescription(path:String):Null<LiveDescription> {
		try
			return readDescription(path,
				HostFiles.exists(path + ".live.patch.json") ? ".live.patch.json" : ".live.json")
		catch (_:Exception)
			return null;
	}

	/** The full description of the summary's publication, or null when another build has replaced it since. */
	static function completeDescription(path:String, summary:LiveDescription):Null<LiveDescription> {
		var full = try readDescription(path) catch (_:Exception) {
			return null;
		}
		return publicationKey(full) == publicationKey(summary) ? full : null;
	}

	/** A live entry point of the running module, found by its name as the module names it. */
	static function entryPoint(module:LoadedModule, name:String):Int {
		var id = module.functionId(name);
		if (id == null)
			throw new InternalError('Missing live entry point "$name"');
		return id;
	}
}
