package haxeon.platform.async;

import std.async.Future;
import std.async.Outcome;
import std.async.Promise;
import haxeon.platform.BindingError;
import haxeon.platform.NativeKitError;
import haxeon.platform.event.Completion;
import haxeon.platform.event.Delivery;
import haxeon.platform.event.PlatformEvent;
import haxeon.platform.resource.Resource;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes.ResourceStreamHandle;

/**
 * One registry owns completion, cancellation, and detachment for every request and task. What asks a desktop, such as the
 * clipboard or a dialog, is `DesktopRequests` of `haxeon-platform`.
 */
class Requests {
	final entries:Map<String, NativeRequestEntry> = [];
	var pendingCount:Int = 0;
	var disposed:Bool = false;

	@:allow(haxeon.platform.event.EventPump)
	private function new() {}

	/** Reads all of `resource`'s bytes; cancelling the future stops the load. */
	public function loadResource(resource:Resource):Future<Result<std.bytes.Bytes, NativeKitError>> {
		ensureLive();
		if (resource == null) throw BindingError.invalidArgument("Requests.loadResource", "Resource cannot be null");
		var request = NativeKit.nk_resource_load_async_checked(resource.nativeValue());
		return registerRequest(request, (value, _) -> switch value {
			case Answered(ResourceData(_, bytes)): settled(bytes);
			case _: wrongEvent("resource load");
		}, () -> NativeKit.nk_resource_load_cancel_checked(request));
	}

	/** Commits a raw writable stream; `Ok(true)` means a download was initiated. */
	public function commitResourceNative(stream:ResourceStreamHandle):Future<Result<Bool, NativeKitError>> {
		ensureLive();
		return registerRequest(NativeKit.nk_resource_commit_checked(stream), (value, _) -> switch value {
			case Answered(ResourceCommit(_, downloadInitiated)): settled(downloadInitiated);
			case _: wrongEvent("resource commit");
		});
	}

	/**
	 * Explicit interop for a native request, whose `decode` gives its outcome. A decoder that throws has a bug: the future
	 * settles as `Stopped` and the exception reaches the event pump.
	 */
	public function trackNative<T>(request:Int64, escaping decode:(PlatformEvent) -> Outcome<T>,
			?cancelNative:() -> Void):Future<T> {
		ensureLive();
		if (decode == null) throw BindingError.invalidArgument("Requests.trackNative", "Decoder cannot be null");
		return registerRequest(request, (value, _) -> switch value {
			case Happened(event): decode(event);
			case _: wrongEvent("native request");
		}, cancelNative);
	}

	/** Observes a native task without installing a managed worker callback. The caller owns the task. */
	public function trackTask<T>(task:Task, escaping decode:(std.bytes.Bytes) -> T):Future<Result<T, NativeKitError>> {
		ensureLive();
		if (task == null || decode == null) {
			throw BindingError.invalidArgument("Requests.trackTask",
				"Task and decoder cannot be null");
		}
		return register("task:" + task.nativeHandle().rawValue, (value, _) -> switch value {
			// register() catches decoder exceptions separately from completion-observer exceptions.
			case Answered(TaskComplete(_, data)): Success(Ok(decode(data)));
			case Answered(TaskFailed(_, error, _)): settled(Err(error));
			case Answered(TaskCancelled(_)): Outcome.Cancelled;
			case _: wrongEvent("task");
		}, task.cancel);
	}

	/** Follows the native request `request`, whose `decode` is told whether its future was asked to cancel. */
	internal function registerRequest<T>(request:Int64, escaping decode:(Delivery, Bool) -> Outcome<T>,
			?cancelNative:() -> Void):Future<T> {
		if (request == 0) {
			throw BindingError.invalidArgument("Requests.registerRequest",
				"Request ID cannot be zero");
		}
		return register("request:" + request, decode, cancelNative);
	}

	function register<T>(key:String, escaping decode:(Delivery, Bool) -> Outcome<T>,
			cancelNative:Null<() -> Void>):Future<T> {
		ensureLive();
		if (entries.exists(key)) throw BindingError.invalidState("Requests.register", "Operation is already tracked");
		var promise = Promise<T>();
		var entry = NativeRequestEntry(value -> {
			// A decoder that throws has a bug, which the event pump reports; the future's observers learn it ended.
			var outcome:Outcome<T>;
			try {
				outcome = decode(value, promise.future.isCancellationRequested());
				if (outcome == null)
					throw BindingError.invalidData("Requests.decode", "Decoder did not return an outcome");
			} catch (error:Exception) {
				promise.resolve(Stopped);
				throw error;
			}
			promise.resolve(outcome);
		}, () -> promise.cancel());
		entries.set(key, entry);
		pendingCount++;
		promise.setControls(cancelNative, () -> {
			if (entries.get(key) == entry) {
				entries.remove(key);
				pendingCount--;
			}
		});
		return promise.future;
	}

	/**
	 * Settles the request `completion` answers, detaching its entry before invoking observers so tracking again from
	 * one is safe. Returns false when no request awaits it.
	 */
	@:allow(haxeon.platform.event.EventPump)
	internal function complete(completion:Completion):Bool {
		ensureLive();
		var key = completionKey(completion);
		var entry = entries.get(key);
		if (entry == null) return false;
		if (completion is TaskProgress(_, _)) {
			return true;
		}
		entries.remove(key);
		pendingCount--;
		entry.receive(Answered(completion));
		return true;
	}

	/** Settles the request a native event answers that only `trackNative` follows. */
	@:allow(haxeon.platform.event.EventPump)
	internal function handle(value:PlatformEvent):Bool {
		ensureLive();
		if (pendingCount == 0) return false;
		var key = eventKey(value);
		if (key == null) return false;
		var entry = entries.get(key);
		if (entry == null) return false;
		entries.remove(key);
		pendingCount--;
		entry.receive(Happened(value));
		return true;
	}

	@:allow(haxeon.platform.event.EventPump)
	function runtimeShutdown():Void {
		if (disposed) return;
		disposed = true;
		var pending = [for (entry in entries) entry];
		entries.clear();
		pendingCount = 0;
		var failure:Null<Exception> = null;
		for (entry in pending) {
			try entry.shutdown() catch (error:Exception) {
				if (failure == null)
					failure = error;
			}
		}
		if (failure != null) throw failure;
	}

	/** How many requests have not completed. */
	public function pending():Int return pendingCount;

	/** Throws when the runtime these requests are of has ended. */
	internal function ensureLive():Void {
		if (disposed) throw BindingError.disposed("Requests", "Requests have been disposed with their runtime");
	}

	static function completionKey(completion:Completion):String
		return switch completion {
			case TaskProgress(task, _) | TaskComplete(task, _) | TaskFailed(task, _, _) | TaskCancelled(task):
				"task:" + task.rawValue;
			case ClipboardText(id, _) | ClipboardFiles(id, _) | ClipboardResources(id, _) | ClipboardImage(id, _)
				| DialogResources(id, _) | DialogMessage(id, _) | WebViewEvaluation(id, _) | ResourceCommit(id, _)
				| ResourceData(id, _):
				"request:" + id;
		};

	static function eventKey(value:PlatformEvent):Null<String> {
		var key:Null<String> = switch value {
			case WebViewNavigationRequest(_, id, _): '$id';
			case ResourceAssetReady(_, id): '$id';
			case ResourceAssetLoadFailed(_, id, _): '$id';
			// An answer with no typed case.
			case Raw(_, _, id, _, _, _, _): '$id';
			case _: null;
		};
		return key == null || key == "0" ? null : "request:" + key;
	}

	/** A request's answer as its future's outcome: `Cancelled` when it was cancelled or the user dismissed it. */
	internal static function settled<T>(answer:Result<T, NativeKitError>):Outcome<Result<T, NativeKitError>>
		return switch answer {
			case Err(NativeKitError.Cancelled): Outcome.Cancelled;
			case _: Success(answer);
		};

	/** An answer `name` cannot have: a bug of the binding. */
	@:noReturn
	internal static function wrongEvent<T>(name:String):Outcome<T>
		throw BindingError.invalidData("Requests.decode", 'NativeKit $name completed with the wrong event');
}

/** The registry owns one delivery path and one shutdown path per operation. */
private class NativeRequestEntry {
	public final receive:(Delivery) -> Void;
	public final shutdown:() -> Void;

	public function new(escaping receive:(Delivery) -> Void, escaping shutdown:() -> Void) {
		this.receive = receive;
		this.shutdown = shutdown;
	}
}
