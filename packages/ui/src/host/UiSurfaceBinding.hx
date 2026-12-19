package haxeon.ui.host;

import haxeon.platform.BindingError;
import haxeon.platform.event.EventPump;
import haxeon.platform.interop.DisposalRegistration;
import haxeon.platform.window.Surface;
import haxeon.platform.window.SurfaceFrame;
import haxeon.platform.window.SurfaceFrameStep;
import haxeon.platform.window.Window;
import haxeon.ui.FrameInfo;
import haxeon.ui.LayoutFrame;
import haxeon.ui.Renderer;
import haxeon.ui.core.NativeInputAdapter;
import haxeon.ui.core.UiContext;
import nativekit.ffi.NativeKitTypes;

/**
 * Connects a UI context to the platform: the window and surface it draws in, and the event pump that feeds it. A
 * connected context takes the window's input, reads the clipboard through the pump (text fields paste), places its
 * window chrome and text input on the window and surface, and asks the surface for a frame when it animates. This is
 * the one way a host connects a context, so none of that can be left out; `dispose` disconnects all of it.
 */
class UiSurfaceBinding implements Disposable {
	final context:UiContext;
	final input:NativeInputAdapter;
	final surface:Surface;
	final events:EventPump;
	var windowAttached = false;
	var owner:Null<DisposalRegistration>;
	var disposed = false;

	/**
	 * Connects `context` to a window the runtime manages. The connection ends when it is disposed or when the window
	 * is. `redrawOnInput` asks for a frame after each input event that left the context dirty.
	 */
	public static function attach(context:UiContext, window:Window, surface:Surface,
			events:EventPump, redrawOnInput:Bool = false):UiSurfaceBinding {
		return connect(context, window.nativeHandle(), surface, events, redrawOnInput, window);
	}

	/**
	 * Connects `context` to a window and surface native code manages. `requestFrame` replaces the surface's own frame
	 * request when the host schedules frames itself.
	 */
	public static function attachNative(context:UiContext, window:WindowHandle, surface:Surface,
			events:EventPump, ?requestFrame:Void->Void, redrawOnInput:Bool = false):UiSurfaceBinding {
		return connect(context, window, surface, events, redrawOnInput, null, requestFrame);
	}

	static function connect(context:UiContext, window:WindowHandle, surface:Surface, events:EventPump,
			redrawOnInput:Bool, managedWindow:Null<Window>, ?requestFrame:Void->Void):UiSurfaceBinding {
		var binding = new UiSurfaceBinding(context, window, surface, events);
		var ready = false;
		defer if (!ready) binding.dispose();
		context.attachPlatformSurface(surface);
		if (window.isValid()) {
			context.attachPlatformWindow(window);
			binding.windowAttached = true;
		}
		binding.input.attach(events, redrawOnInput);
		context.clipboard.attach(events.requests);
		context.onAnimationFrameRequested = requestFrame == null ? surface.requestFrame : requestFrame;
		if (managedWindow != null)
			binding.owner = managedWindow.registerDependent(binding.dispose);
		ready = true;
		return binding;
	}

	function new(context:UiContext, window:WindowHandle, surface:Surface, events:EventPump) {
		this.context = context;
		this.surface = surface;
		this.events = events;
		var surfaceSource = new Handle(surface.nativeHandle().rawValue);
		var source = window.isValid() ? new Handle(window.rawValue) : surfaceSource;
		input = new NativeInputAdapter(context, source, surfaceSource);
	}

	/** Scales platform coordinates into the context's layout units, for a context drawn zoomed or at a fixed size. */
	public function setCoordinateScale(value:Float):Void {
		input.coordinateScale = value;
		context.textInput.coordinateScale = value;
		context.platformCoordinateScale = value;
	}

	public function dispose():Void {
		if (disposed)
			return;
		disposed = true;
		context.onAnimationFrameRequested = null;
		defer if (owner != null) owner.detach();
		defer context.detachPlatformSurface(surface);
		defer if (windowAttached) context.detachPlatformWindow();
		input.detach();
		context.clipboard.detach(events.requests);
	}
}

/** Reuses the layout frame and render target for every callback on one surface. */
internal class UiSurfaceFrame {
	public final layout:LayoutFrame;
	public final dimensions:FrameInfo;
	final target:Surface;
	// The steps a frame submits, kept so a frame makes no array.
	final submitted:Array<SurfaceFrameStep> = [];

	public function new(surface:Surface, width:Int, height:Int) {
		layout = new LayoutFrame(width, height);
		dimensions = new FrameInfo(width, height, width, height, 1.0);
		target = surface;
	}

	public function configure(width:Float, height:Float, framebufferWidth:Int, framebufferHeight:Int,
			scale:Float, deltaSeconds:Float):Void {
		layout.setViewport(width, height);
		layout.deltaSeconds = deltaSeconds;
		layout.pixelScale = scale;
		dimensions.set(width, height, framebufferWidth, framebufferHeight, scale);
	}

	public function prepare(renderer:Renderer):Int
		return renderer.prepare(target);

	/**
	 * Draws the frame. `applicationSteps` are the steps the application queued while it built and painted
	 * (`UiHostContext.submitFrameStep`); they run first, in order, and are taken either way.
	 */
	public function render(context:UiContext, renderer:Renderer, applicationSteps:Array<SurfaceFrameStep>,
			?acquired:SurfaceFrame):Void {
		if (acquired == null) {
			defer disposeSteps(applicationSteps);
			context.render(renderer, target, dimensions);
			if (applicationSteps.length > 0)
				throw BindingError.invalidState("UiHostContext.submitFrameStep",
					"frame steps need a host that draws in acquired surface frames");
		} else {
			defer disposeSteps(applicationSteps);
			var step = context.frameStep(renderer, acquired, dimensions);
			defer {
				disposeSteps(submitted);
				step.dispose();
			}
			for (queued in applicationSteps) submitted.push(queued);
			submitted.push(step);
			acquired.submit(submitted);
		}
	}

	/** Disposes of the steps a submit did not consume (a consumed step ignores it) and empties the list. */
	static function disposeSteps(steps:Array<SurfaceFrameStep>):Void {
		for (step in steps) step.dispose();
		steps.truncate(0);
	}
}
