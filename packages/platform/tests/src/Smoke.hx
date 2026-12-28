import haxeon.platform.app.App;
import haxeon.platform.app.Runtime;
import haxeon.platform.event.EventBytes;
import haxeon.platform.event.PlatformEvent;
import haxeon.platform.window.FrameLimit;
import haxeon.platform.window.FrameTick;
import haxeon.platform.window.SurfaceFrame;
import haxeon.platform.window.SurfaceOptions;
import haxeon.platform.window.WindowOptions;
import nativekit.ffi.NativeKitWindowTypes.FileDialogOptions as NativeFileDialogOptions;
import nativekit.ffi.NativeKitWindowTypes.TextInputState as NativeTextInputState;
import nativekit.ffi.NativeKitWindowTypes.WindowOptions as NativeWindowOptions;
import std.async.Outcome;
import std.async.Promise;

import haxeon.platform.BindingError;
import haxeon.platform.BindingErrorKind;

import NativeKitFileWatchTests;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitConstants;
import nativekit.ffi.NativeKitTypes;
import nativekit.ffi.NativeKitWindow;
import nativekit.ffi.NativeKitWindowConstants;
import nativekit.ffi.NativeKitWindowTypes;
import std.test.Expect;

using haxeon.platform.async.DesktopRequests;

class Smoke {
	/** The number of the first check that failed, or 42 when all passed. */
	public static function check():Int {
		var graphicsApi:GraphicsApi = GraphicsApi.Opengl;
		if (graphicsApi != GraphicsApi.Opengl)
			return 17;
		var graphicsInfo = new GraphicsImageInfo();
		graphicsInfo.set_api(graphicsApi);
		if (NativeKit.nk_api_version() != NativeKitConstants.NK_API_VERSION)
			return 1;

		var capabilityMask = Capabilities.Window.insert(Capabilities.Accessibility);
		if (!capabilityMask.contains(Capabilities.Window) || !capabilityMask.contains(Capabilities.Accessibility)
			|| capabilityMask.remove(Capabilities.Window).contains(Capabilities.Window)) {
			return 16;
		}

		var initOptions = new InitOptions();
		initOptions.set_api_version(NativeKitConstants.NK_API_VERSION);
		initOptions.set_event_queue_capacity(32);
		var runtime = Runtime.startNative(initOptions);
		if (!std.profile.ProfileNativeTrace.install("nativekit"))
			return 28;
		if (runtime.isDisposed())
			return 2;
		// Counted inputs project their count from the managed array or buffer.
		// Exercise both structure arrays and byte buffers through the real ABI.
		var textRanges = [new AccessibilityTextRange(), new AccessibilityTextRange()];
		if (NativeKitWindow.nk_surface_accessibility_set_text_ranges(SurfaceHandle.invalid(),
			NativeKitWindowConstants.NK_ACCESSIBILITY_ROOT, textRanges) != Result.ErrorInvalidHandle) {
			return 23;
		}
		if (NativeKit.nk_transport_send(TransportHandle.invalid(),
			std.bytes.Bytes.ofString("counted input")) != Result.ErrorInvalidHandle) {
			return 24;
		}
		// Mutable counted buffers derive capacity and copy native writes back on GC Wasm.
		var receive = NativeKit.nk_transport_receive(TransportHandle.invalid(), std.bytes.Bytes.alloc(16));
		if (receive.status != Result.ErrorInvalidHandle || receive.out_received.toInt() != 0)
			return 25;
		var resultErrorOk = false;
		try
			NativeKitWindow.nk_window_show_checked(WindowHandle.invalid(), true)
		catch (error:BindingError)
			resultErrorOk = error.kind == BindingErrorKind.Disposed && error.operation == "nk_window_show"
			&& error.diagnostic != null;

		var events = runtime.events;
		var promise = new Promise<Int>();
		var futureValue = 0;
		promise.future.onComplete(outcome -> switch outcome {
			case Success(value): futureValue = value;
			case _: futureValue = -1;
		});
		promise.complete(42);
		var cancelPromise = new Promise<Int>();
		cancelPromise.future.stopObserving();
		var futureOk = futureValue == 42 && promise.future.isComplete() && cancelPromise.future.isComplete();
		var lifetimeSubscription = events.listen(_ -> {});
		var eventOk = !events.poll();
		try {
			EventBytes.decodeClipboardFiles(std.bytes.Bytes.alloc(4), 0);
			eventOk = false;
		} catch (_:Exception) {}
		var payloadOk = true;
		if (NativeKitWindow.nk_clipboard_set_text("nativekit ffi") == Result.Ok) {
			var completed = false;
			var requests = events.requests;
			var future = requests.readClipboardText();
			future.onComplete(outcome -> {
				payloadOk = switch outcome {
					case Success(Ok(text)): text == "nativekit ffi";
					case _: false;
				};
				completed = true;
			});
			// The read's answer settles its future and no listener: listeners see what happens, not answers.
			var leaked = false;
			var subscription = events.listen(value -> switch value {
				case Raw(kind, _, _, _, _, _, _) if (kind == EventKind.ClipboardTextComplete): leaked = true;
				case _:
			});
			payloadOk = payloadOk && !future.canCancel() && !future.cancel() && !future.isComplete()
				&& requests.pending() == 1;
			for (_ in 0...1000) {
				events.poll();
				if (completed) break;
			}
			subscription.dispose();
			payloadOk = payloadOk && completed && !leaked && requests.pending() == 0
				&& !future.stopObserving();

			var stopped = requests.readClipboardText();
			var stoppedCount = 0, successAfterStop = false;
			stopped.onComplete(outcome -> switch outcome {
				case Stopped: stoppedCount++;
				case Success(_): successAfterStop = true;
				case _:
			});
			payloadOk = payloadOk && stopped.stopObserving() && !stopped.stopObserving() && !stopped.cancel()
				&& stopped.isComplete() && stoppedCount == 1 && requests.pending() == 0;
			// The stopped read's answer still arrives, and settles nothing.
			for (_ in 0...1000)
				events.poll();
			payloadOk = payloadOk && !successAfterStop && stoppedCount == 1;

		}
		var fileArrayResult = NativeKitWindow.nk_clipboard_set_files(["/tmp/nativekit-a", "/tmp/nativekit-b"]);
		if (fileArrayResult != Result.Ok && fileArrayResult != Result.ErrorUnsupported)
			return 14;
		var resourceArrayResult = NativeKitWindow.nk_clipboard_set_resources([
			resource("file:///tmp/nativekit-a", "text/plain", "nativekit-a")
		]);
		if (resourceArrayResult != Result.Ok && resourceArrayResult != Result.ErrorUnsupported)
			return 15;

		var windowOptions = new NativeWindowOptions();
		windowOptions.set_width(320);
		windowOptions.set_height(200);
		windowOptions.set_title("NativeKit smoke");
		windowOptions.set_flags(WindowFlags.Hidden);
		windowOptions.set_owner(WindowHandle.invalid());
		windowOptions.set_kind(WindowKind.Normal);
		var textFilter = new DialogFilter();
		textFilter.set_patterns("*.txt;*.md");
		textFilter.set_name("Têxt files");
		var imageFilter = new DialogFilter();
		imageFilter.set_patterns("*.png;*.jpg");
		imageFilter.set_name("Imágenes");
		var filters = new NativeFileDialogOptions();
		filters.set_filters([textFilter, imageFilter]);
		if (filters.get_filter_count() != 2)
			return 12;
		var share = new ShareOptions();
		share.set_text("hello");
		share.set_title(null);
		share.set_flags(0);
		share.set_resources([resource("file:///tmp/nativekit.txt", "text/plain", "nativekit.txt")]);
		if (share.get_resource_count() != 1 || share.get_flags() != 0)
			return 13;
		var notification = new haxeon.platform.system.NotificationOptions("NativeKit smoke") {
			silent = true,
			timeoutSeconds = 1.5
		};
		var nativeNotification = notification.nativeValue();
		if (nativeNotification.get_flags() != NotificationFlags.Silent
			|| nativeNotification.get_title() != "NativeKit smoke"
			|| nativeNotification.get_body() != null || nativeNotification.get_timeout_ms() != 1500) {
			return 18;
		}
		if (windowOptions.get_title() != "NativeKit smoke")
			return 9;
		windowOptions.set_title(null);
		if (windowOptions.get_title() != null)
			return 10;
		var textState = new haxeon.platform.input.TextInputState("olá 👋", 200, 23, 25) {
			textStart = 20,
			compositionStart = 21,
			compositionEnd = 24,
			cursorX = 4,
			cursorY = 5,
			cursorWidth = 6,
			cursorHeight = 7
		};
		var nativeText = textState.nativeValue();
		textState.text = "changed";
		if (nativeText.get_text() != "olá 👋" || nativeText.get_struct_size() != NativeTextInputState.byteSize()
			|| nativeText.get_text_start() != 20 || nativeText.get_document_length() != 200
			|| nativeText.get_selection_start() != 23 || nativeText.get_selection_end() != 25
			|| nativeText.get_composition_start() != 21 || nativeText.get_composition_end() != 24
			|| nativeText.get_cursor_x() != 4 || nativeText.get_cursor_y() != 5
			|| nativeText.get_cursor_width() != 6 || nativeText.get_cursor_height() != 7) {
			return 11;
		}
		textState.compositionStart = null;
		textState.compositionEnd = null;
		if (textState.nativeValue().get_composition_start() != NativeKitWindowConstants.NK_TEXT_POSITION_NONE
			|| textState.nativeValue().get_composition_end() != NativeKitWindowConstants.NK_TEXT_POSITION_NONE) {
			return 11;
		}

		var windowOk = false;
		var windowCreated = false;
		var dialogCancellationOk = true;
		try {
			var configuredWindow = new WindowOptions(320, 200);
			configuredWindow.flags = WindowFlags.Hidden;
			var window = runtime.createWindow(configuredWindow);
			windowCreated = true;
			windowOk = window.nativeHandle().isValid();
			var requests = events.requests;
			{
				var options = new haxeon.platform.dialog.FileDialogOptions();
				options.title = "Cancellation smoke";
				var completed = false, cancelled = false;
				var future = requests.openResource(window, options);
				future.onComplete(outcome -> {
					cancelled = switch outcome {
						case Cancelled: true;
						case _: false;
					};
					completed = true;
				});
				dialogCancellationOk = future.canCancel() && future.cancel() && !future.cancel()
					&& future.isCancellationRequested() && !future.isComplete();
				for (_ in 0...1000) {
					events.poll();
					if (completed) break;
				}
				dialogCancellationOk = dialogCancellationOk && completed && cancelled && requests.pending() == 0
					&& !future.cancel();
			}

			{
				var options = new haxeon.platform.dialog.MessageDialogOptions("Cancel through the future") {
					title = "Cancellation smoke",
					buttons = MessageButtons.Yes | MessageButtons.No
				};
				var completed = false, cancelled = false;
				var future = requests.messageDialog(window, options);
				future.onComplete(outcome -> {
					cancelled = switch outcome {
						case Cancelled: true;
						case _: false;
					};
					completed = true;
				});
				future.cancel();
				future.cancel();
				dialogCancellationOk = !future.isComplete() && dialogCancellationOk;
				for (_ in 0...1000) {
					events.poll();
					if (completed) break;
				}
				dialogCancellationOk = dialogCancellationOk && completed && cancelled && requests.pending() == 0;
			}

			window.setDecorationRegions([]);
			var childBusy = true;
			window.registerDependent(() -> {
				if (!window.nativeHandle().isValid()) throw new Exception("dependent lost its parent handle");
				if (childBusy) throw new Exception("child is busy");
			});
			var refused = false;
			try window.dispose() catch (_:Exception) refused = true;
			windowOk = windowOk && refused && !window.isDisposed() && window.nativeHandle().isValid();
			childBusy = false;
			window.dispose();
			windowOk = windowOk && window.isDisposed();
		} catch (error:Exception) {
			trace("NativeKit window/dialog smoke failed: " + error);
			windowOk = !windowCreated && ('$error').contains("(-4)");
			if (windowCreated) dialogCancellationOk = false;
		}
		var primary = NativeKitWindow.nk_monitor_get_primary();
		var monitorOk = primary.status == Result.ErrorUnsupported;
		if (primary.status == Result.Ok) {
			var name = NativeKitWindow.nk_monitor_get_name(primary.out_monitor);
			monitorOk = primary.out_monitor.isValid() && name.status == Result.Ok && name.buffer != null;
		}

		var diagnosticOk = NativeKitWindow.nk_window_destroy(WindowHandle.invalid()) == Result.ErrorInvalidHandle
			&& NativeKit.nk_last_error() != null;
		var fileWatchOk = NativeKitFileWatchTests.run(events);
		var lifetimeOk = NativeKitLifetimeTests.run(events);
		var shutdownObserverError = false;
		try runtime.dispose() catch (error:Exception) shutdownObserverError = '$error' == "shutdown observer";
		if (!shutdownObserverError) return 28;
		if (!lifetimeOk || !NativeKitLifetimeTests.afterShutdown(events.requests)) return 27;
		if (!events.isDisposed() || !lifetimeSubscription.isDisposed())
			return 21;
		if (!eventOk)
			return 3;
		if (!windowOk)
			return 4;
		if (!dialogCancellationOk)
			return 23;
		if (!diagnosticOk)
			return 5;
		if (!resultErrorOk)
			return 19;
		if (!monitorOk)
			return 6;
		if (!futureOk)
			return 22;
		if (!payloadOk)
			return 7;
		if (!fileWatchOk)
			return 27;
		return 42;
	}

	static function resource(uri:String, mimeType:String, displayName:String):ResourceValue {
		var value = new ResourceValue();
		value.set_uri(uri);
		value.set_mime_type(mimeType);
		value.set_display_name(displayName);
		value.set_flags(ResourceFlags.empty());
		return value;
	}
}

/**
 * The runtime's lifecycle, counted inputs, binding errors, futures, the clipboard, dialogs, monitors, windows, HTTP over
 * loopback, file watching and handle lifetimes, through the real ABI. A failure names its check's number.
 */
@:test function smoke():Void
	Expect.equal(Smoke.check(), 42);

/** An app whose frame count is limited presents exactly that many frames, then shuts down. */
@:test function frameLimit():Void {
	var app:Null<FrameLimitApp> = null;
	Runtime.launch(runtime -> app = new FrameLimitApp(runtime));
	var launched = app;
	Expect.that(launched != null && launched.disposed && launched.presented == 3,
		"expected shutdown after exactly three presented frames");
}

/** Events decode from their native snapshots, and malformed ones are refused. */
@:test function eventDecoders():Void
	Expect.that(NativeKitEventDecoderTests.run(), "an event decoder check failed; its trace says which");

/**
 * A native structure with a pointer field is just its storage until Haxe stores a managed pointer in it (ADR 0017): an
 * event, which native code fills, is a bytes object and its data.
 */
@:test function pointerStructureStorageOnly():Void {
	#if !wasm
	var before = std.memory.Collector.allocations();
	var event = new nativekit.ffi.NativeKitTypes.Event();
	var made = std.memory.Collector.allocations() - before;
	Expect.equal(made.toInt(), 2);
	Expect.equal(event.get_kind(), nativekit.ffi.NativeKitTypes.EventKind.None);
	#end
}

/** `step` stops polling when told to, and what it left is there for the next one. */
@:test function eventLoopEndsBatchEarly():Void {
	var runtime = Runtime.start();
	defer runtime.dispose();
	while (runtime.events.poll()) {}
	var ran = 0;
	var loop = haxeon.platform.app.EventLoop(runtime.events);
	// Each action posts the next, as a drag keeps bringing input: only the limit would end the batch.
	var again:Null<() -> Void> = null;
	again = () -> {
		ran++;
		if (ran < 5) runtime.events.post(again ?? () -> {});
	};
	runtime.events.post(again ?? () -> {});
	var hadEvent = false;
	loop.step(any -> {
		hadEvent = any;
		return 0.0;
	}, () -> ran < 2);
	Expect.that(hadEvent);
	Expect.equal(ran, 2);
	loop.step(_ -> 0.0);
	Expect.equal(ran, 5);
}

private class FrameLimitApp implements App {
	public var presented(default, null) = 0;
	public var disposed(default, null) = false;
	var cancelled = false;

	public function new(runtime:Runtime) {
		var window = runtime.createWindow(new WindowOptions(160, 120));
		var options = new SurfaceOptions(160, 120);
		options.api = GraphicsApi.Opengl;
		var surface = window.createSurface(options);
		surface.setFrameMode(SurfaceFrameMode.OnDemand);
		runtime.drive(surface, null, null, new FrameLimit(3));
	}

	public function ready():Void {}

	public function frame(tick:FrameTick, frame:SurfaceFrame):Void {
		// The cancelled frame must leave the presentation count unchanged.
		if (!cancelled) {
			cancelled = true;
			frame.cancel();
			return;
		}
		frame.present();
		presented++;
	}

	public function afterFrame():Void {}

	public function shouldQuit():Bool
		return false;

	public function dispose():Void
		disposed = true;
}
