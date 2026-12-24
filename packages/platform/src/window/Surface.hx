package haxeon.platform.window;

import haxeon.platform.interop.DisposalRegistration;
import haxeon.platform.interop.DisposalRegistry;
import haxeon.platform.NativeKitError;
import haxeon.platform.window.SurfaceFrameSubscription;
import haxeon.platform.window.SurfaceFrameTiming;
import haxeon.platform.window.Window;
import haxeon.platform.event.EventPump;
import haxeon.platform.event.EventSubscription;
import haxeon.platform.event.PlatformEvent;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes.Handle;
import nativekit.ffi.NativeKitTypes.OwnedSurfaceHandle;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import nativekit.ffi.NativeKitTypes.SurfaceFrameCallbackCallback;
import nativekit.ffi.NativeKitTypes.SurfaceFrameMode;
import nativekit.ffi.NativeKitTypes.SurfaceFrameTarget;
import nativekit.ffi.NativeKitTypes.SurfaceHandle;
import haxeon.platform.app.PlatformClock;
import haxeon.platform.BindingError;
import haxeon.platform.NativeKitStatus;

/** Owns one graphics surface attached to a NativeKit window. */
class Surface implements Disposable {
	final value:SurfaceHandle;
	final events:Null<EventPump>;
	final ownsHandle:Bool;
	var disposed:Bool = false;
	var owner:Null<DisposalRegistration>;
	final dependents = DisposalRegistry();
	var frameSubscription:Null<SurfaceFrameSubscription>;

	/** The step handles a frame of this surface submits, kept so a frame makes no array. */
	@:allow(haxeon.platform.window.SurfaceFrame)
	final stepHandles:Array<Int> = [];
	#if wasm
	@:allow(haxeon.platform.app.AppLoop)
	var browserDraining:Bool = false;
	@:allow(haxeon.platform.app.AppLoop)
	var browserFrameRequested:Bool = false;
	#end

	@:allow(haxeon.platform.window.Window)
	private function new(value:SurfaceHandle, ownsHandle:Bool, events:Null<EventPump>) {
		this.value = value;
		this.ownsHandle = ownsHandle;
		this.events = events;
	}

	/** Creates a non-owning view of a surface managed by a raw NativeKit host. */
	public static function borrowNativeHandle(value:SurfaceHandle, ?events:EventPump):Surface {
		if (!value.isValid())
			throw BindingError.invalidArgument("Surface.borrowNativeHandle",
				"Cannot borrow a null NativeKit surface handle");
		return Surface(value, false, events);
	}

	@:allow(haxeon.platform.window.Window)
	private static function adopt(owned:OwnedSurfaceHandle, events:EventPump):Surface
		return Surface(owned.borrow(), true, events);

	/** Whether a platform event came from this surface. */
	public function ownsEventSource(source:Handle):Bool
		return !disposed && source.rawValue == value.rawValue;

	/** The native surface, for packages that draw to it and for interop. */
	public function nativeHandle():SurfaceHandle {
		ensureLive();
		return value;
	}

	@:allow(haxeon.platform.app.Runtime)
	function usesEventPump(pump:EventPump):Bool
		return events == pump;

	/** Observes readiness for this surface. */
	public function onReady(escaping handler:Void->Void):EventSubscription {
		if (handler == null)
			throw BindingError.invalidArgument("Surface.onReady", "Ready handler is required");
		return listen(event -> switch event {
			case SurfaceReady(_): handler();
			case _:
		});
	}

	/** Observes loss of the surface drawable or context. */
	public function onLost(escaping handler:Void->Void):EventSubscription {
		if (handler == null)
			throw BindingError.invalidArgument("Surface.onLost", "Lost handler is required");
		return listen(event -> switch event {
			case SurfaceLost(_): handler();
			case _:
		});
	}

	/** Observes logical and framebuffer resize dimensions for this surface. */
	public function onResize(escaping handler:Int->Int->Int->Int->Void):EventSubscription {
		if (handler == null)
			throw BindingError.invalidArgument("Surface.onResize", "Resize handler is required");
		return listen(event -> switch event {
			case SurfaceResize(_, width, height, framebufferWidth, framebufferHeight):
				handler(width, height, framebufferWidth, framebufferHeight);
			case _:
		});
	}

	/** Observes completion of submitted frames for this surface: each frame's token, and whether it was shown. */
	public function onFrameComplete(escaping handler:Int64->Result<Void, NativeKitError>->Void):EventSubscription {
		if (handler == null)
			throw BindingError.invalidArgument("Surface.onFrameComplete", "Completion handler is required");
		return listen(event -> switch event {
			case SurfaceFrameComplete(_, token, outcome): handler(token, outcome);
			case _:
		});
	}

	function listen(escaping handler:PlatformEvent->Void):EventSubscription {
		ensureLive();
		if (events == null)
			throw BindingError.invalidState("Surface.listen", "Borrow the surface with its event pump to subscribe");
		return events.listenSource(Handle(value.rawValue), event -> {
			handler(event);
			return false;
		}).ownedBy(dependents);
	}

	/** Replaces the current frame handler and roots it until dispose/detach succeeds. */
	public function onFrame(escaping handler:Int->Int->Void):SurfaceFrameSubscription {
		ensureLive();
		clearFrameCallback();
		var handlerBridge = SurfaceFrameHandler(handler);
		var callback = SurfaceFrameCallbackCallback(handlerBridge.invoke);
		try
			NativeKit.nk_surface_set_frame_callback_checked(value, callback)
		catch (error:Exception) {
			callback.close();
			throw error;
		}
		var subscription = SurfaceFrameSubscription(this, callback);
		frameSubscription = subscription;
		return subscription;
	}

	/** Registers a frame callback with a monotonic timestamp and framebuffer dimensions. */
	public function onFrameTick(escaping handler:FrameTick->Void):SurfaceFrameSubscription {
		if (handler == null)
			throw BindingError.invalidArgument("Surface.onFrameTick", "Frame handler must not be null");
		return onFrame((width, height) -> handler(FrameTick(PlatformClock.now(), width, height)));
	}

	/** Sets the surface's bounds in logical window pixels. */
	public function setBounds(x:Int, y:Int, width:Int, height:Int):Void {
		ensureLive();
		NativeKit.nk_surface_set_bounds_checked(value, x, y, width, height);
	}

	/** Acquires the surface target for render-executor submission. */
	public function acquireFrame():SurfaceFrame {
		ensureLive();
		var target = SurfaceFrameTarget();
		target.struct_size = SurfaceFrameTarget.byteSize();
		var acquired = NativeKit.nk_surface_acquire_frame(value, target);
		if (acquired.status != NativeResult.Ok)
			throw NativeKitStatus.failure(acquired.status, "surface.acquireFrame", NativeKit.nk_last_error());
		return SurfaceFrame(this, acquired.out_frame, acquired.out_target);
	}

	/** Captures timing for the current frame callback. Backends may omit a presentation ID. */
	public function captureFrameTiming(?callbackSeconds:Float):SurfaceFrameTiming {
		ensureLive();
		var started = callbackSeconds == null ? PlatformClock.now() : callbackSeconds;
		var feedback = NativeKit.nk_surface_get_presentation_feedback(value, -1);
		if (feedback.status == NativeResult.ErrorUnsupported)
			return SurfaceFrameTiming(this, null, started);
		if (feedback.status != NativeResult.Ok)
			throw NativeKitStatus.failure(feedback.status, "surface.captureFrameTiming", NativeKit.nk_last_error());
		return SurfaceFrameTiming(this, feedback.out_frame_id, started);
	}

	@:allow(haxeon.platform.window.SurfaceFrameTiming)
	function presentationSeconds(frameId:Int64):Null<Float> {
		if (disposed)
			return null;
		var feedback = NativeKit.nk_surface_get_presentation_feedback(value, frameId);
		if (feedback.status == NativeResult.ErrorUnsupported)
			return null;
		if (feedback.status != NativeResult.Ok)
			throw NativeKitStatus.failure(feedback.status, "surface.presentationSeconds", NativeKit.nk_last_error());
		return feedback.out_presentation_seconds > 0.0 ? feedback.out_presentation_seconds : null;
	}

	/** Detaches the installed frame handler, if any. */
	public function clearFrameCallback():Void {
		ensureLive();
		if (frameSubscription != null)
			frameSubscription.dispose();
	}

	/** Selects continuous or on-demand callbacks for this surface. */
	public function setFrameMode(mode:SurfaceFrameMode):Void {
		ensureLive();
		NativeKit.nk_surface_set_frame_mode_checked(value, mode);
	}

	/**
	 * Lets a frame be drawn while the one before it is being shown, where the platform can (GTK only). A heavy animation
	 * then shows more frames per second, each up to a display refresh later: turn it on for that animation only.
	 */
	public function setFrameOverlap(enabled:Bool):Void {
		ensureLive();
		NativeKit.nk_surface_set_frame_overlap_checked(value, enabled);
	}

	/** Queues a redraw, including when the surface is in on-demand mode. */
	public function requestFrame():Void {
		ensureLive();
		#if wasm
		if (browserDraining) {
			browserFrameRequested = true;
			return;
		}
		#end
		NativeKit.nk_surface_request_frame_checked(value);
	}

	/** Registers a resource that must be released before this surface. */
	public function registerDependent(escaping release:Void->Void):DisposalRegistration {
		ensureLive();
		return dependents.register(release);
	}

	public function dispose():Void {
		if (disposed)
			return;
		clearFrameCallback();
		dependents.releaseAll();
		if (ownsHandle)
			NativeKit.nk_surface_destroy_checked(value);
		disposed = true;
		if (owner != null) owner.detach();
	}

	/** Releases a borrowed wrapper without destroying its host-owned surface. */
	public function releaseBorrowed():Void {
		if (ownsHandle)
			throw BindingError.invalidState("Surface.releaseBorrowed",
				"Cannot release a borrowed view of an owned NativeKit surface");
		dispose();
	}

	/** Whether it has been disposed. */
	public function isDisposed():Bool
		return disposed;

	@:allow(haxeon.platform.window.SurfaceFrameSubscription)
	function detach(subscription:SurfaceFrameSubscription):Void {
		if (frameSubscription != subscription) {
			subscription.releasedAfterDetach();
			return;
		}
		NativeKit.nk_surface_set_frame_callback_checked(value, null);
		frameSubscription = null;
		subscription.releasedAfterDetach();
	}

	@:allow(haxeon.platform.window.Window)
	function attachOwner(registration:DisposalRegistration):Void owner = registration;

	function ensureLive():Void {
		if (disposed)
			throw BindingError.disposed("Surface.ensureLive", "NativeKit surface has been disposed");
	}
}

/** Adapts NativeKit's full ABI callback to the ergonomic size-only surface callback. */
private class SurfaceFrameHandler {
	final handler:Int->Int->Void;

	public function new(escaping handler:Int->Int->Void)
		this.handler = handler;

	public function invoke(_surface:SurfaceHandle, width:Int, height:Int):Void
		handler(width, height);
}
