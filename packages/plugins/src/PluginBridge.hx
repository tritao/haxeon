package haxeon.plugins;

import haxeon.plugins.ffi.PluginHostApi;
import haxeon.plugins.ffi.PluginHostTypes.DispatchCallback;
import std.Exception;

/**
	Owns the retained native callback bridge (`haxeon_plugin_host`) that lets dynamically loaded HashLink modules invoke
	host services with UTF-8 string payloads.
 **/
class PluginBridge {
	/** Portable HXI declaration that plugin compilers can register to call back into `PluginBridge`. */
	public static final NATIVE_INTERFACE = 'interface HaxeonPluginHost @target("portable-abi64") @library("haxeon_plugin_host") { '
		+ 'extern fn hostCall(operation: i32, token: utf8, a: utf8, b: utf8, c: utf8) -> utf8 '
		+ '@symbol("haxeon_plugin_host_call") @borrowed; }';

	static var dispatchCallback:Null<DispatchCallback>;

	/** Installs `dispatch` as the active host callback, releasing any previously installed bridge callback. */
	public static function install(dispatch:(Int, String, String, String, String) -> String):Void {
		var replacement = DispatchCallback(dispatch);
		PluginHostApi.haxeon_plugin_host_install(replacement);
		var retired = dispatchCallback;
		dispatchCallback = replacement;
		retired?.close();
	}

	/** Uninstalls the active host callback and releases its retained native closure. */
	public static function close():Void {
		PluginHostApi.haxeon_plugin_host_install(null);
		var retired = dispatchCallback;
		dispatchCallback = null;
		retired?.close();
	}

	/** Invokes the installed host callback directly (primarily for host-side tests and in-process callers). */
	public static function call(operation:Int, token:String, a:String, b:String, c:String):String {
		var callback = dispatchCallback;
		if (callback == null)
			throw Exception("Haxeon plugin bridge is not installed");
		var result = PluginHostApi.haxeon_plugin_host_call(operation, token, a, b, c);
		var error = callback.takeError();
		if (error != null)
			throw Exception(error.toString());
		return result;
	}
}
