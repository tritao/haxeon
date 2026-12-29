package haxeon.plugins;

#if !wasm
import haxeon.plugins.ffi.PluginHostApi;
import haxeon.plugins.ffi.PluginHostTypes.DispatchCallback;
#end
import std.Exception;

/**
	Owns the retained native callback bridge (`haxeon_plugin_host`) that lets dynamically loaded HashLink modules invoke
	host methods with UTF-8 payloads: `(token, method, payload) -> response`.
 **/
class PluginBridge {
	/** Portable HXI declaration that plugin compilers register so plugins can call back into `PluginBridge`. */
	public static final NATIVE_INTERFACE =
		'interface HaxeonPluginHost @target("portable-abi64") @library("haxeon_plugin_host") { '
		+ 'extern fn hostCall(token: utf8, method: utf8, payload: utf8) -> utf8 '
		+ '@symbol("haxeon_plugin_host_call") @borrowed; }';

	#if !wasm
	static var dispatchCallback:Null<DispatchCallback>;
	#end

	/** Installs `dispatch` as the active host callback, releasing any previously installed bridge callback. */
	public static function install(dispatch:(String, String, String) -> String):Void {
		#if wasm
		throw Exception("Native plugin bridge is unavailable on WebAssembly");
		#else
		var replacement = DispatchCallback(dispatch);
		PluginHostApi.haxeon_plugin_host_install(replacement);
		var retired = dispatchCallback;
		dispatchCallback = replacement;
		retired?.close();
		#end
	}

	/** Uninstalls the active host callback and releases its retained native closure. */
	public static function close():Void {
		#if !wasm
		PluginHostApi.haxeon_plugin_host_install(null);
		var retired = dispatchCallback;
		dispatchCallback = null;
		retired?.close();
		#end
	}

	/** Invokes the installed host callback directly (primarily for host-side tests and in-process callers). */
	public static function call(token:String, method:String, payload:String):String {
		#if wasm
		throw Exception("Native plugin bridge is unavailable on WebAssembly");
		#else
		var callback = dispatchCallback;
		if (callback == null)
			throw Exception("Haxeon plugin bridge is not installed");
		var result = PluginHostApi.haxeon_plugin_host_call(token, method, payload);
		var error = callback.takeError();
		if (error != null)
			throw Exception(error.toString());
		return result;
		#end
	}
}
