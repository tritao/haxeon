package haxeon.platform.window;

import nativekit.ffi.NativeKitTypes.WebViewHandle;

/** What runs a page's scripts: a `WebView` of `haxeon-platform`. A program without that package has none to give. */
interface ScriptHost {
	/** The native web view. */
	function nativeHandle():WebViewHandle;
}
