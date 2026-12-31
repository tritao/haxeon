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

/**
	Capability policy enforced by `PluginHostRouter.dispatchServiceChecked` for one plugin instance.
	Combines declarative `PluginManifest.capabilities` with per-method capability requirements and
	optional `@:readOnly` enforcement at the single host RPC boundary.
 **/
struct PluginCapabilityPolicy {
	/** Capability identifiers granted to this plugin (for example from `manifest.capabilities`, or `"*"` for all). */
	public final granted:ReadonlyArray<String>;

	/** Optional mapping from RPC method name to required capability identifier (for example `"selectObject" => "scene.write"`). */
	public final methodCapabilities:Map<String, String>;

	/** When `true`, non-`@:readOnly` methods without a mapped capability require `"write"` (or `"*"`). */
	public final enforceReadOnly:Bool = false;

	/** Optional method prefixes (e.g. "cad.") mapped to capabilities. The longest matching prefix wins. */
	public final prefixCapabilities:Null<Map<String, String>> = null;

	/**
		Optional suffix appended to the `<domain>` prefix of dotted methods (`"<domain>.<action>"`) when neither
		`methodCapabilities` nor `prefixCapabilities` matched (for example `".service"` maps `"arch.check"` to
		`"arch.service"` automatically without maintaining a hardcoded domain list).
	 **/
	public final domainCapabilitySuffix:Null<String> = null;

	/** Looks up an exact method requirement first, then any prefix requirement, then any dotted domain suffix. */
	public function requiredCapability(method:String):Null<String> {
		var required = methodCapabilities.get(method);
		if (required != null)
			return required;
		var prefixes = prefixCapabilities;
		if (prefixes != null) {
			var longest = 0;
			for (prefix => capability in prefixes) {
				if (prefix.byteLength() > longest && method.startsWith(prefix)) {
					longest = prefix.byteLength();
					required = capability;
				}
			}
			if (required != null)
				return required;
		}
		var suffix = domainCapabilitySuffix?.trim();
		if (suffix != null && !suffix.isEmpty()) {
			var parts = method.split(".");
			if (parts.length > 1 && !parts[0].isEmpty())
				return parts[0] + suffix;
		}
		return null;
	}

	/** Checks whether `target` is permitted under this policy. */
	public function check(target:ServiceMethodInfo):Result<Bool, String> {
		if (hasCapability("*"))
			return Ok(true);
		var required = requiredCapability(target.name);
		if (required != null && !required.trim().isEmpty()) {
			if (!hasCapability(required))
				return Err('Plugin lacks required capability "$required" for host method "${target.name}"');
			return Ok(true);
		}
		if (enforceReadOnly && !target.readOnly && !hasCapability("write"))
			return Err('Plugin lacks required capability "write" for mutating host method "${target.name}"');
		return Ok(true);
	}

	/** Returns whether `capability` (or wildcard `"*"`) is granted by this policy. */
	public function hasCapability(capability:String):Bool {
		var wanted = capability.trim();
		if (wanted.isEmpty())
			return true;
		for (item in granted) {
			var normalized = item.trim();
			if (normalized == "*" || normalized == wanted)
				return true;
		}
		return false;
	}
}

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

	/**
		Dispatches `(method, payload)` against a typed `ServiceDispatch` method table (`ReadonlyArray<ServiceMethodInfo>`).
		Empty `payload` defaults to `{}`. Returns compact JSON on success, or throws `Exception` on unknown method / error.
	 **/
	public static function dispatchService(methods:ReadonlyArray<ServiceMethodInfo>, method:String,
			payload:String):String {
		return dispatchServiceInternal(methods, method, payload, null);
	}

	/**
		Dispatches `(method, payload)` against `methods` after enforcing `policy` (`manifest.capabilities` + `@:readOnly`).
		Throws `Exception` if the plugin lacks the required capability or if the service call fails.
	 **/
	public static function dispatchServiceChecked(methods:ReadonlyArray<ServiceMethodInfo>, method:String,
			payload:String, policy:PluginCapabilityPolicy):String {
		return dispatchServiceInternal(methods, method, payload, policy);
	}

	static function dispatchServiceInternal(methods:ReadonlyArray<ServiceMethodInfo>, method:String,
			payload:String, policy:Null<PluginCapabilityPolicy>):String {
		var target:Null<ServiceMethodInfo> = null;
		for (candidate in methods) {
			if (candidate.name == method) {
				target = candidate;
				break;
			}
		}
		if (target == null)
			throw Exception('unknown host service method "$method"');
		if (policy != null) {
			if (policy.check(target) is Err(denied))
				throw Exception(denied);
		}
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
			var bound = routerMutex.with(() -> token.isEmpty() ? null : tokenHandlers.get(token));
			if (bound != null)
				return "ok:" + bound(method, payload);
			return "error:plugin host token is invalid or retired";
		} catch (error:Exception) {
			return "error:" + error.message;
		}
	}
}
