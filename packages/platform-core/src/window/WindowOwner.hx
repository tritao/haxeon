package haxeon.platform.window;

import nativekit.ffi.NativeKitTypes.WindowHandle;

/** What a dialog opens over: a `Window` of `haxeon-platform`. A program without that package has none to give. */
interface WindowOwner {
	/** The native window. */
	function nativeHandle():WindowHandle;
}
