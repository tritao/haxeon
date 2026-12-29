package haxeon.plugins;

import std.Exception;
import std.collections.ReadonlyArray;
import std.json.Json;
import std.json.JsonObject;
import std.json.JsonValue;
import std.rpc.ServiceDispatch.ServiceMethodInfo;

/** Handler for calls routed to one registered plugin token: `(method, payload) -> result`. */
typedef TokenDispatchHandler = (String, String) -> String;

/** Fallback handler for calls with an unregistered or empty token: `(token, method, payload) -> result`. */
typedef FallbackDispatchHandler = (String, String, String) -> String;

/**
	Ref-counted, message-passing host router on top of `PluginBridge`.

	Handles:
	- Ref-counted `acquire()` / `release()` ownership of the native `PluginBridge`.
	- Standard `"ok:<value>"` / `"error:<message>"` wire framing with exception translation.
	- Token-bound plugin routes (`registerToken` / `unregisterToken`) as well as scoped ambient routes (`withFallback`).
	- Typed `ServiceDispatch` routing (`dispatchService`) so any `@:service` interface can be exposed to plugins over JSON.
 **/
class PluginHostRouter {
	/** Virtual source path for the shared plugin-side RPC helper module. */
	public static final RPC_CLIENT_PATH = "haxeon/PluginRpc.hx";

	/** Virtual source injected into plugins so host SDKs can invoke `PluginRpc.call(token, method, payload)`. */
	public static final RPC_CLIENT_SOURCE = [
		"package haxeon;",
		"import HaxeonPluginHost;",
		"class PluginRpc {",
		"  public static function call(token:String, method:String, payload:String = \"\"):String {",
		"    final res = HaxeonPluginHost.hostCall(token, method, payload);",
		"    if (res.startsWith(\"ok:\")) return res.removePrefix(\"ok:\");",
		"    if (res.startsWith(\"error:\")) throw res.removePrefix(\"error:\");",
		"    throw \"invalid plugin host response\";",
		"  }",
		"}",
	].join("\n") + "\n";

	static var owners:Int = 0;
	static var nextTokenId:Int = 1;
	static var tokenHandlers:Map<String, TokenDispatchHandler> = Map();
	static var fallbackHandler:Null<FallbackDispatchHandler> = null;

	/** Acquires the shared `PluginBridge`, installing the router dispatcher on the first owner. */
	public static function acquire():Void {
		if (owners == 0)
			PluginBridge.install(dispatchRaw);
		owners++;
	}

	/** Releases one owner, uninstalling `PluginBridge` and clearing routes when the last owner releases. */
	public static function release():Void {
		if (owners == 0)
			return;
		owners--;
		if (owners == 0) {
			PluginBridge.close();
			tokenHandlers = Map();
			fallbackHandler = null;
		}
	}

	/** Registers `handler` under a fresh unique token and returns that token. */
	public static function registerToken(escaping handler:TokenDispatchHandler):String {
		var token = '${nextTokenId++}';
		tokenHandlers.set(token, handler);
		return token;
	}

	/** Retires `token` so subsequent calls using it are rejected or fall through to the fallback handler. */
	public static function unregisterToken(token:String):Void {
		tokenHandlers.remove(token);
	}

	/** Sets the ambient fallback handler for calls whose token is empty or not registered. */
	public static function setFallback(escaping handler:Null<FallbackDispatchHandler>):Void {
		fallbackHandler = handler;
	}

	/** Runs `body` with `handler` temporarily installed as the fallback dispatcher, restoring the prior one on exit. */
	public static function withFallback<T>(escaping handler:FallbackDispatchHandler, body:() -> T):T {
		var previous = fallbackHandler;
		fallbackHandler = handler;
		defer fallbackHandler = previous;
		return body();
	}

	/**
		Dispatches `(method, payload)` against a typed `ServiceDispatch` method table (`ReadonlyArray<ServiceMethodInfo>`).
		Empty `payload` defaults to `{}`. Returns compact JSON on success, or throws `Exception` on unknown method / error.
	 **/
	public static function dispatchService(methods:ReadonlyArray<ServiceMethodInfo>, method:String,
			payload:String):String {
		var target:Null<ServiceMethodInfo> = null;
		for (candidate in methods) {
			if (candidate.name == method) {
				target = candidate;
				break;
			}
		}
		if (target == null)
			throw Exception('unknown host service method "$method"');
		var input:JsonValue = if (payload.trim().isEmpty()) {
			JsonValue.Object(JsonObject.of([]));
		} else {
			switch Json.parse(payload) {
				case Ok(parsed): parsed;
				case Err(err): throw Exception('invalid JSON payload for "$method": $err');
			}
		};
		return switch target.invokeJson(input) {
			case Ok(value): Json.print(value);
			case Err(err): throw Exception(err.describe());
		};
	}

	static function dispatchRaw(token:String, method:String, payload:String):String {
		try {
			var bound = token.isEmpty() ? null : tokenHandlers.get(token);
			if (bound != null)
				return "ok:" + bound(method, payload);
			var fallback = fallbackHandler;
			if (fallback != null)
				return "ok:" + fallback(token, method, payload);
			if (!token.isEmpty())
				return "error:plugin host token is invalid or retired";
			return 'error:unhandled plugin host method "$method"';
		} catch (error:Exception) {
			return "error:" + error.message;
		}
	}
}
