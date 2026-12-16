package haxeon.credentials;

import haxeon.platform.BindingError;
import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import nativekit.ffi.NativeKitCredentials;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import std.bytes.Bytes;

/**
 * The current user's OS credential store (the Keychain, the Credential Manager, the Secret Service), synchronously.
 * Each call answers a `Result`: a machine without a store, or a store that refuses, is an `Err`.
 */
class Credentials {
	/** Stores `secret` for `service` and `account`, replacing what was there. */
	public static function set(service:String, account:String, secret:Bytes):Result<Void, NativeKitError> {
		if (secret == null || secret.length == 0)
			throw BindingError.invalidArgument("Credentials.set", "A credential secret must hold at least one byte");
		var status = NativeKitCredentials.nk_credentials_set(service, account, secret);
		return status == NativeResult.Ok ? Ok() : NativeKitStatus.result(status, "credentials.set",
			NativeKitCredentials.nk_credentials_last_error());
	}

	/**
	 * The secret for `service` and `account`, or null when there is none. The bytes are the caller's; clear them with
	 * `fill` when the secret is no longer needed.
	 *
	 * When `allowPrompt` is `false`, the OS never shows the user a prompt: an item it would ask for (on macOS, a
	 * keychain item whose access list does not name this program, or a locked keychain; on Linux, a locked Secret
	 * Service item) is a `PermissionDenied` error instead.
	 */
	public static function get(service:String, account:String,
			allowPrompt:Bool = true):Result<Null<Bytes>, NativeKitError> {
		var status:NativeResult;
		var secret:Null<Bytes>;
		if (allowPrompt) {
			var loaded = NativeKitCredentials.nk_credentials_get(service, account);
			status = loaded.status;
			secret = loaded.secret;
		} else {
			var loaded = NativeKitCredentials.nk_credentials_get_without_ui(service, account);
			status = loaded.status;
			secret = loaded.secret;
		}
		if (status == NativeResult.ErrorNotFound)
			return Ok(null);
		if (status == NativeResult.Ok)
			return Ok(secret);
		return NativeKitStatus.made(status, "credentials.get", NativeKitCredentials.nk_credentials_last_error(),
			() -> (secret:Null<Bytes>));
	}

	/**
	 * `get(service, account, false)`: reads without showing the user an OS prompt.
	 */
	public static inline function getWithoutAsking(service:String, account:String):Result<Null<Bytes>, NativeKitError>
		return get(service, account, false);

	/** Deletes the secret for `service` and `account`; `NotFound` when there is none. */
	public static function delete(service:String, account:String):Result<Void, NativeKitError> {
		var status = NativeKitCredentials.nk_credentials_delete(service, account);
		return status == NativeResult.Ok ? Ok() : NativeKitStatus.result(status, "credentials.delete",
			NativeKitCredentials.nk_credentials_last_error());
	}
}
