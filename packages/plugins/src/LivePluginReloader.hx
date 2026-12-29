package haxeon.plugins;

import haxeon.plugins.SourcePlugin.PreparedRefresh;
import haxeon.plugins.SourcePlugin.RefreshOutcome;
import std.Disposable;
import std.Exception;
import std.fs.Files;
import std.thread.Mutex;
import std.thread.Thread;

/** Timing and threading options for `LivePluginReloader`. */
typedef LiveReloadOptions = {
	/** Minimum interval in seconds between file metadata polls (default `0.25`). */
	final ?pollSeconds:Float;

	/** Quiet period in seconds after a file change before starting background compilation (default `0.3`). */
	final ?debounceSeconds:Float;

	/** Periodic content audit interval in seconds to catch edits with unchanged mtime/size (default `2.0`). */
	final ?contentAuditSeconds:Float;

	/** Debugger/profiler name for the background compiler thread (default `"haxeon.plugin.build"`). */
	final ?threadName:String;
}

private class ReloadCompletion {
	public function new(public final generation:Int, public final prepared:Null<PreparedRefresh>,
			public final error:Null<String>) {}
}

/**
	Debounced file-change watcher and background compiler driver for a `SourcePlugin`.

	Polls source file stamps on the host loop (`update(now)`), compiles changed sources off-thread with
	`SourcePlugin.prepareRefresh()`, and publishes live patches or stateful reloads back on the host thread via
	`SourcePlugin.applyPrepared()`.
 **/
class LivePluginReloader implements Disposable {
	/** The underlying live-reloading `SourcePlugin` managed by this reloader. */
	public final plugin:SourcePlugin;

	final pollSeconds:Float;
	final debounceSeconds:Float;
	final contentAuditSeconds:Float;
	final threadName:String;
	final sourceStamps:Array<String> = [];
	final completionMutex = Mutex();
	static final compilerMutex = Mutex();

	var nextPollAt:Float = 0.0;
	var changedAt:Float = -1.0;
	var nextContentAuditAt:Float = 0.0;
	var observationGeneration:Int = 0;
	var compiling:Bool = false;
	var disposed:Bool = false;
	var completion:Null<ReloadCompletion> = null;

	/** Creates a reloader driving `plugin` with optional polling/debounce `options`. */
	public function new(plugin:SourcePlugin, ?options:LiveReloadOptions) {
		this.plugin = plugin;
		this.pollSeconds = options?.pollSeconds ?? 0.25;
		this.debounceSeconds = options?.debounceSeconds ?? 0.3;
		this.contentAuditSeconds = options?.contentAuditSeconds ?? 2.0;
		this.threadName = options?.threadName ?? "haxeon.plugin.build";
		for (source in plugin.sources)
			sourceStamps.push(sourceStamp(source));
	}

	/** Whether a background compilation is currently in flight. */
	public function busy():Bool
		return compiling;

	/**
		Drives one host tick at monotonic timestamp `now` (in seconds):
		1. Publishes any completed background build (returning `true` when published cleanly).
		2. Checks file metadata stamps every `pollSeconds`, debouncing edits for `debounceSeconds` before launching a
		   background `prepareRefresh()`.
	 **/
	public function update(now:Float, ?beforeSwap:() -> Void, ?afterSwap:() -> Void,
			?onRollback:() -> Void):Bool {
		var published = publishCompletion(beforeSwap, afterSwap, onRollback);
		if (disposed || now < nextPollAt)
			return published;
		nextPollAt = now + pollSeconds;
		var observedChange = false;
		for (index in 0...plugin.sources.length) {
			var stamp = sourceStamp(plugin.sources[index]);
			if (stamp != sourceStamps[index]) {
				sourceStamps[index] = stamp;
				observedChange = true;
			}
		}
		var audit = false;
		if (now >= nextContentAuditAt) {
			nextContentAuditAt = now + contentAuditSeconds;
			audit = true;
		}
		if (observedChange) {
			changedAt = now;
			observationGeneration++;
		} else if (audit) {
			changedAt = now;
		}
		if (changedAt < 0.0 || now - changedAt < debounceSeconds)
			return published;
		changedAt = -1.0;
		requestRefresh();
		return published;
	}

	/** Starts a background compilation if one is not already running. Returns `true` if a build was scheduled. */
	public function requestRefresh():Bool {
		if (compiling || disposed)
			return false;
		var generation = observationGeneration;
		compiling = true;
		_ = Thread.spawn(threadName, () -> {
			var prepared:Null<PreparedRefresh> = null;
			var error:Null<String> = null;
			compilerMutex.with(() -> {
				try {
					switch plugin.prepareRefresh() {
						case Ok(result):
							prepared = result;
						case Err(message):
							error = message;
					}
				} catch (failure:Exception) {
					error = failure.message;
				}
			});
			completionMutex.with(() -> {
				if (disposed) {
					if (prepared != null)
						plugin.rejectPrepared(prepared);
					compiling = false;
				} else {
					completion = ReloadCompletion(generation, prepared, error);
				}
			});
		});
		return true;
	}

	/**
		Synchronously re-reads sources, compiles if changed, and publishes the result. Returns `Ok(null)` when no source
		changed (or a background compile is already running), `Ok(outcome)` when a build was published, or `Err(message)`.
	 **/
	public function refresh(?beforeSwap:() -> Void, ?afterSwap:() -> Void,
			?onRollback:() -> Void):Result<Null<RefreshOutcome>, String> {
		if (compiling || disposed)
			return Ok(null);
		return switch plugin.prepareRefresh() {
			case Ok(prepared):
				if (prepared == null) {
					plugin.recordError(null);
					return Ok(null);
				}
				switch plugin.applyPrepared(prepared, beforeSwap, afterSwap, onRollback) {
					case Ok(outcome): Ok(outcome);
					case Err(message): Err(message);
				};
			case Err(message):
				plugin.recordError(message);
				Err(message);
		};
	}

	/** Cancels any pending completion without disposing the underlying `SourcePlugin` (caller owns `plugin.dispose()`). */
	public function dispose():Void {
		completionMutex.with(() -> {
			disposed = true;
			var finished = completion;
			completion = null;
			if (finished != null && finished.prepared != null)
				plugin.rejectPrepared(finished.prepared);
		});
	}

	function publishCompletion(?beforeSwap:() -> Void, ?afterSwap:() -> Void, ?onRollback:() -> Void):Bool {
		var finished:Null<ReloadCompletion> = completionMutex.with(() -> {
			var pending = completion;
			completion = null;
			return pending;
		});
		if (finished == null)
			return false;
		compiling = false;
		if (finished.generation != observationGeneration) {
			if (finished.prepared != null)
				plugin.rejectPrepared(finished.prepared);
			return false;
		}
		if (finished.error != null) {
			plugin.recordError(finished.error);
			return false;
		}
		var prepared = finished.prepared;
		if (prepared == null) {
			plugin.recordError(null);
			return false;
		}
		return switch plugin.applyPrepared(prepared, beforeSwap, afterSwap, onRollback) {
			case Ok(_): true;
			case Err(_): false;
		};
	}

	static function sourceStamp(path:String):String {
		return switch Files.metadata(path) {
			case Ok(meta): '${meta.size}:${meta.modified}';
			case Err(_): "missing";
		};
	}
}
