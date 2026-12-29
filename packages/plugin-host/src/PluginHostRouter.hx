package haxeon.plugins;

import std.Exception;
import std.collections.ReadonlyArray;
import std.json.Json;
import std.json.JsonObject;
import std.json.JsonValue;
import std.rpc.ServiceDispatch.ServiceMethodInfo;
import std.thread.Mutex;

/** Handler for calls routed to one registered plugin token: `(method, payload) -> result`. */
typedef TokenDispatchHandler = (String, String) -> String;

/** Fallback handler for calls with an unregistered or empty token: `(token, method, payload) -> result`. */
typedef FallbackDispatchHandler = (String, String, String) -> String;

/**
	Ref-counted, mutex-guarded, token-routed message-passing host router on top of `PluginBridge`.

	Handles:
	- Ref-counted `acquire()` / `release()` ownership of the native `PluginBridge`.
	- Standard `"ok:<value>"` / `"error:<message>"` wire framing with exception translation.
	- Token-bound per-plugin routes (`registerToken` / `updateToken` / `unregisterToken`) automatically bound into
	  `haxeon.PluginRpc` by `SourcePlugin` on load and structural reload.
	- Typed `ServiceDispatch` routing (`dispatchService`) so any `@:service` interface can be exposed to plugins over JSON.
 **/
class PluginHostRouter {
	/** Virtual source path for the shared plugin-side RPC helper module. */
	public static final RPC_CLIENT_PATH = "haxeon/PluginRpc.hx";

	/** Exported binding function invoked automatically by `SourcePlugin` when a `hostToken` is configured. */
	public static inline final BIND_FUNCTION = "haxeon.PluginRpc.bind";

	/** Virtual source injected into plugins so host SDKs can invoke `PluginRpc.invoke(method, payload)` using their bound token. */
	public static final RPC_CLIENT_SOURCE = [
		"package haxeon;",
		"import HaxeonPluginHost;",
		"import std.json.Json;",
		"import std.json.JsonValue;",
		"class PluginRpc {",
		"  static var boundToken:String = \"\";",
		"  public static function bind(token:String):Void { boundToken = token; }",
		"  public static function token():String return boundToken;",
		"  public static function call(token:String, method:String, payload:String = \"\"):String {",
		"    final effective = token.isEmpty() ? boundToken : token;",
		"    final res = HaxeonPluginHost.hostCall(effective, method, payload);",
		"    if (res.startsWith(\"ok:\")) return res.removePrefix(\"ok:\");",
		"    if (res.startsWith(\"error:\")) throw res.removePrefix(\"error:\");",
		"    throw \"invalid plugin host response\";",
		"  }",
		"  public static function invoke(method:String, payload:String = \"{}\"):String return call(boundToken, method, payload);",
		"  public static function invokeString(method:String, payload:String = \"{}\"):String {",
		"    final raw = call(boundToken, method, payload);",
		"    return switch Json.parse(raw) {",
		"      case Ok(Text(s)): s;",
		"      default: raw;",
		"    };",
		"  }",
		"  public static function invokeBool(method:String, payload:String = \"{}\"):Bool {",
		"    final raw = call(boundToken, method, payload);",
		"    return switch Json.parse(raw) {",
		"      case Ok(Bool(b)): b;",
		"      default: raw == \"true\" || raw == \"1\";",
		"    };",
		"  }",
		"  public static function invokeInt(method:String, payload:String = \"{}\"):Int {",
		"    final raw = call(boundToken, method, payload);",
		"    return switch Json.parse(raw) {",
		"      case Ok(Integer(v)): v.toInt();",
		"      case Ok(Number(v)): Math.round(v);",
		"      default: switch Int.parse(raw.trim()) { case Ok(v): v; case Err(_): 0; };",
		"    };",
		"  }",
		"  public static function invokeFloat(method:String, payload:String = \"{}\"):Float {",
		"    final raw = call(boundToken, method, payload);",
		"    return switch Json.parse(raw) {",
		"      case Ok(Number(v)): v;",
		"      case Ok(Integer(v)): v.toFloat();",
		"      default: switch Float.parse(raw.trim()) { case Ok(v): v; case Err(_): 0.0; };",
		"    };",
		"  }",
		"}",
	].join("\n") + "\n";

	static final routerMutex = Mutex();
	static var owners:Int = 0;
	static var nextTokenId:Int = 1;
	static var tokenHandlers:Map<String, TokenDispatchHandler> = Map();
	static var fallbackHandler:Null<FallbackDispatchHandler> = null;

	/** Acquires the shared `PluginBridge`, installing the router dispatcher on the first owner. */
	public static function acquire():Void {
		routerMutex.with(() -> {
			if (owners == 0)
				PluginBridge.install(dispatchRaw);
			owners++;
		});
	}

	/** Releases one owner, uninstalling `PluginBridge` and clearing routes when the last owner releases. */
	public static function release():Void {
		routerMutex.with(() -> {
			if (owners == 0)
				return;
			owners--;
			if (owners == 0) {
				PluginBridge.close();
				tokenHandlers = Map();
				fallbackHandler = null;
			}
		});
	}

	/** Registers `handler` under a fresh unique token and returns that token. */
	public static function registerToken(escaping handler:TokenDispatchHandler):String {
		return routerMutex.with(() -> {
			var token = '${nextTokenId++}';
			tokenHandlers.set(token, handler);
			return token;
		});
	}

	/** Replaces the handler registered under an existing `token` without changing the token identity. */
	public static function updateToken(token:String, escaping handler:TokenDispatchHandler):Void {
		routerMutex.with(() -> {
			tokenHandlers.set(token, handler);
		});
	}

	/** Retires `token` so subsequent calls using it are rejected as invalid/retired. */
	public static function unregisterToken(token:String):Void {
		routerMutex.with(() -> {
			tokenHandlers.remove(token);
		});
	}

	/** Sets an optional fallback handler for calls with an empty/unregistered token (e.g. legacy connect bootstrap). */
	public static function setFallback(escaping handler:Null<FallbackDispatchHandler>):Void {
		routerMutex.with(() -> {
			fallbackHandler = handler;
		});
	}

	/** Runs `body` with `handler` temporarily installed as the fallback dispatcher, restoring the prior one on exit. */
	public static function withFallback<T>(escaping handler:FallbackDispatchHandler, body:() -> T):T {
		var previous:Null<FallbackDispatchHandler> = routerMutex.with(() -> {
			var prev = fallbackHandler;
			fallbackHandler = handler;
			return prev;
		});
		defer routerMutex.with(() -> fallbackHandler = previous);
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
			var lookup = routerMutex.with(() -> {
				bound: token.isEmpty() ? null : tokenHandlers.get(token),
				fallback: fallbackHandler
			});
			if (lookup.bound != null)
				return "ok:" + lookup.bound(method, payload);
			if (!token.isEmpty())
				return "error:plugin host token is invalid or retired";
			if (lookup.fallback != null)
				return "ok:" + lookup.fallback(token, method, payload);
			return 'error:unhandled plugin host method "$method"';
		} catch (error:Exception) {
			return "error:" + error.message;
		}
	}
}
