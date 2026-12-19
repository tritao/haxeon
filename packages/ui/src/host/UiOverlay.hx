package haxeon.ui.host;

import haxeon.platform.BindingError;
import haxeon.platform.event.EventPump;
import haxeon.platform.event.EventSubscription;
import haxeon.platform.interop.DisposalRegistration;
import haxeon.platform.window.FrameTick;
import haxeon.platform.window.Surface;
import haxeon.platform.window.SurfaceFrame;
import haxeon.platform.window.SurfaceFrameStep;
import haxeon.platform.window.Window;
import haxeon.ui.FontCollection;
import haxeon.ui.FrameInfo;
import haxeon.ui.LayoutFrame;
import haxeon.ui.Renderer;
import haxeon.ui.core.Child;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;

/** Retains a view between draws into a surface frame owned by the application. */
class UiOverlay implements Disposable {
	final surface:Surface;
	final fixedLogicalWidth:Null<Float>;
	final layout:LayoutFrame;
	final frameInfo:FrameInfo;
	final fonts:FontCollection;
	var renderer:Null<Renderer> = null;
	var context:Null<UiContext> = null;
	var binding:Null<UiSurfaceBinding> = null;
	var resizeSubscription:Null<EventSubscription> = null;
	var owner:Null<DisposalRegistration> = null;
	var lastView:Null<View> = null;
	var surfaceLogicalWidth = 0;
	var lastWidth = 0;
	var lastHeight = 0;
	var dirty = true;
	var disposed = false;

	/**
	 * Borrows the window and surface. Takes ownership of supplied fonts after
	 * validating the logical width, including when subsequent setup fails.
	 * Omit the width to lay out in the surface's logical pixels.
	 */
	public static function attach(window:Window, surface:Surface, events:EventPump, ?logicalWidth:Float,
			?fonts:FontCollection):UiOverlay {
		if (logicalWidth != null && (!logicalWidth.isFinite() || logicalWidth <= 0.0))
			throw BindingError.invalidArgument("UiOverlay.attach",
				"The overlay's logical width must be positive and finite");
		var overlay = new UiOverlay(surface, logicalWidth, fonts == null ? FontCollection.create() : fonts);
		var attached = false;
		defer if (!attached) overlay.dispose();
		if (fonts == null) overlay.fonts.addDefaultFonts();
		overlay.renderer = Renderer.create();
		var ctx = new UiContext(null, overlay.fonts);
		overlay.context = ctx;
		overlay.binding = UiSurfaceBinding.attach(ctx, window, surface, events);
		var size = nativekit.ffi.NativeKit.nk_window_get_size(window.nativeHandle());
		if (size.status == nativekit.ffi.NativeKitTypes.Result.Ok && size.out_width > 0)
			overlay.resize(size.out_width, size.out_height, size.out_width, size.out_height);
		overlay.resizeSubscription = surface.onResize(overlay.resize);
		overlay.owner = window.registerDependent(overlay.dispose);
		attached = true;
		return overlay;
	}

	function new(surface:Surface, logicalWidth:Null<Float>, fonts:FontCollection) {
		this.surface = surface;
		fixedLogicalWidth = logicalWidth;
		this.fonts = fonts;
		layout = new LayoutFrame(logicalWidth ?? 1.0, 1.0);
		frameInfo = new FrameInfo(logicalWidth ?? 1.0, 1.0, 1, 1, 1.0);
	}

	function resize(width:Int, height:Int, framebufferWidth:Int, framebufferHeight:Int):Void {
		if (width <= 0) return;
		if (fixedLogicalWidth != null) {
			var currentBinding = binding;
			if (currentBinding != null) currentBinding.setCoordinateScale(width / fixedLogicalWidth);
		} else if (surfaceLogicalWidth != width) {
			surfaceLogicalWidth = width;
			dirty = true;
		}
	}

	/**
	 * Draws `view` into `frame` for `tick`, building it again only when the view, its state or the frame's size changed,
	 * and returns the step to submit with the application's own work.
	 */
	public function frameStep(view:View, frame:SurfaceFrame, tick:FrameTick):SurfaceFrameStep {
		var ctx = context, activeRenderer = renderer;
		if (disposed || ctx == null || activeRenderer == null)
			throw BindingError.disposed("UiOverlay.frameStep", "The UI overlay has been disposed");
		var logicalWidth:Float = fixedLogicalWidth ?? (surfaceLogicalWidth > 0 ? surfaceLogicalWidth : tick.width);
		var scale = tick.width / logicalWidth;
		var height = tick.height / scale;
		if (dirty || !Child.same(lastView, view) || ctx.isDirty() || ctx.needsAnimationFrame
			|| tick.width != lastWidth || tick.height != lastHeight || scale != layout.pixelScale) {
			layout.setViewport(logicalWidth, height);
			layout.pixelScale = scale;
			layout.deltaSeconds = tick.deltaSeconds;
			dirty = false;
			try {
				ctx.submit(view, layout);
			} catch (error:Exception) {
				dirty = true;
				throw error;
			}
			lastView = view;
			lastWidth = tick.width;
			lastHeight = tick.height;
		}
		frameInfo.set(logicalWidth, height, tick.width, tick.height, scale);
		return ctx.frameStep(activeRenderer, frame, frameInfo);
	}

	/** Requests a new build after the application changes state read by the view. */
	public function invalidate():Void {
		if (disposed) return;
		dirty = true;
		surface.requestFrame();
	}

	public function dispose():Void {
		if (disposed) return;
		disposed = true;
		defer if (owner != null) owner.detach();
		defer fonts.dispose();
		defer if (renderer != null) renderer.dispose();
		defer if (context != null) context.dispose();
		defer if (binding != null) binding.dispose();
		if (resizeSubscription != null) resizeSubscription.dispose();
	}
}
