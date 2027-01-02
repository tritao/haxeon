package haxeon.platform.window;

import haxeon.platform.BindingError;
import haxeon.platform.app.Runtime;
import haxeon.platform.event.EventPump;
import haxeon.platform.event.EventSubscription;
import haxeon.platform.interop.DisposalRegistration;
import haxeon.platform.interop.DisposalRegistry;
import haxeon.platform.window.Surface;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes.Handle;
import nativekit.ffi.NativeKitTypes.InputAction;
import nativekit.ffi.NativeKitTypes.Key;
import nativekit.ffi.NativeKitTypes.Modifiers;
import nativekit.ffi.NativeKitWindow;
import nativekit.ffi.NativeKitWindowTypes.OwnedWindowHandle;
import nativekit.ffi.NativeKitWindowTypes.SurfaceOptions as NativeSurfaceOptions;
import nativekit.ffi.NativeKitWindowTypes.WebviewOptions as NativeWebViewOptions;
import nativekit.ffi.NativeKitWindowTypes.WindowDecorationRegion as NativeWindowDecorationRegion;
import nativekit.ffi.NativeKitWindowTypes.WindowDecorationRegionBuffer as NativeWindowDecorationRegionBuffer;
import nativekit.ffi.NativeKitWindowTypes.WindowHandle;

/** Owns one NativeKit top-level window and resources created inside it. */
class Window implements Disposable {
	final value:WindowHandle;
	final children = DisposalRegistry();
	// Reused across synchronous decoration updates; active length is cleared immediately after.
	final decorationRegions = NativeWindowDecorationRegionBuffer();
	var owner:Null<DisposalRegistration>;
	var disposed:Bool = false;
	var disposing:Bool = false;

	/** Transfers the fresh native handle into this retryable managed owner. */
	@:allow(haxeon.platform.app.Runtime)
	private function new(owned:OwnedWindowHandle, final events:EventPump) {
		this.value = owned.borrow();
	}

	/** The native window, for packages that host content in it and for interop. */
	public function nativeHandle():WindowHandle {
		ensureLive();
		return value;
	}

	/** Receives keys for this window in registration order. Return true to handle a key. */
	public function onKey(escaping handler:(Key, Int, InputAction, Modifiers) -> Bool):EventSubscription {
		ensureCanCreate();
		if (handler == null)
			throw BindingError.invalidArgument("Window.onKey", "Key handler is required");
		return events.listenSource(Handle(value.rawValue), event -> switch event {
			case Key(_, key, scancode, action, modifiers): handler(key, scancode, action, modifiers);
			case _: false;
		}).ownedBy(children);
	}

	/** Observes a close request from this window. */
	public function onClose(escaping handler:() -> Void):EventSubscription {
		ensureCanCreate();
		if (handler == null)
			throw BindingError.invalidArgument("Window.onClose", "Close handler is required");
		return events.listenSource(Handle(value.rawValue), event -> {
			if (event is WindowClose(_)) {
				handler();
			}
			return false;
		}).ownedBy(children);
	}

	/** Observes changes to the window's logical client size. */
	public function onResize(escaping handler:(Int, Int) -> Void):EventSubscription {
		ensureCanCreate();
		if (handler == null)
			throw BindingError.invalidArgument("Window.onResize", "Resize handler is required");
		return events.listenSource(Handle(value.rawValue), event -> {
			if (event is WindowResize(_, width, height)) {
				handler(width, height);
			}
			return false;
		}).ownedBy(children);
	}

	/** Replaces the logical hit-test regions used by custom native window chrome. */
	public function setDecorationRegions(regions:Array<WindowDecorationRegion>):Void {
		ensureLive();
		var count = regions.length;
		decorationRegions.resize(count);
		defer decorationRegions.clear();
		for (index in 0...count) {
			var region = regions[index];
			decorationRegions.set_x(index, region.x);
			decorationRegions.set_y(index, region.y);
			decorationRegions.set_width(index, region.width);
			decorationRegions.set_height(index, region.height);
			decorationRegions.set_kind(index, region.kind);
		}
		NativeKitWindow.nk_window_set_decoration_regions_packed_checked(value, decorationRegions);
	}

	/** Raw ABI entrypoint for native window chrome integrations. */
	public function setDecorationRegionsNative(regions:Array<NativeWindowDecorationRegion>):Void {
		ensureLive();
		NativeKitWindow.nk_window_set_decoration_regions_checked(value, regions);
	}

	/** Adds a drawing surface, disposed with the window. */
	public function createSurface(options:SurfaceOptions):Surface
		return createSurfaceNative(options.nativeValue());

	/** Adds a surface from a generated options record. */
	public function createSurfaceNative(options:NativeSurfaceOptions):Surface {
		ensureCanCreate();
		var surface = Surface.adopt(NativeKitWindow.nk_surface_create_checked(Handle(value.rawValue), options), events);
		surface.attachOwner(children.register(surface.dispose));
		return surface;
	}

	/** Adds a web view, disposed with the window. */
	public function createWebView(options:WebViewOptions):WebView
		return createWebViewNative(options.nativeValue());

	/** Adds a web view from a generated options record. */
	public function createWebViewNative(options:NativeWebViewOptions):WebView {
		ensureCanCreate();
		var webview = WebView(NativeKitWindow.nk_webview_create_checked(Handle(value.rawValue), options));
		webview.attachOwner(children.register(webview.dispose));
		return webview;
	}

	/** Registers an adapter-owned child that must be released before this window. */
	public function registerDependent(escaping dispose:() -> Void):DisposalRegistration {
		ensureCanCreate();
		return children.register(dispose);
	}

	/** Destroys children before the window; safe to call more than once. */
	public function dispose():Void {
		if (disposed || disposing)
			return;
		disposing = true;
		try {
			children.releaseAll();
			NativeKitWindow.nk_window_destroy_checked(value);
		} catch (error:Exception) {
			disposing = false;
			throw error;
		}
		disposing = false;
		disposed = true;
		owner?.detach();
	}

	/** Whether it has been disposed. */
	public function isDisposed():Bool
		return disposed;

	@:allow(haxeon.platform.app.Runtime)
	function attachOwner(registration:DisposalRegistration):Void owner = registration;

	function ensureCanCreate():Void {
		ensureLive();
		if (disposing) {
			throw BindingError.invalidState("Window.ensureCanCreate",
				"Cannot create children while a NativeKit window is being disposed");
		}
	}

	function ensureLive():Void {
		if (disposed)
			throw BindingError.disposed("Window.ensureLive", "NativeKit window has been disposed");
	}
}
