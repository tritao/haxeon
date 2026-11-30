package haxe.crypto;

import haxe.io.Bytes;

/** Haxe's Base64, over `std.encoding.Base64`: a decode that fails throws, as Haxe's does. */
class Base64 {
	/** The 64 characters of the standard alphabet, in the order of the values they stand for. */
	public static inline var CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

	/** The 64 characters of the URL-safe alphabet, in the order of the values they stand for. */
	public static inline var URL_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

	/** `bytes` in Base64, padded with `=` to a multiple of four characters unless `complement` is false. */
	public static function encode(bytes:Bytes, complement:Bool = true):String
		return std.encoding.Base64.encode(bytes, Standard, complement);

	/** The bytes the Base64 text `str` stands for; throws when it is not Base64. */
	public static function decode(str:String, complement:Bool = true):Bytes
		return decoded(std.encoding.Base64.decode(str, Standard));

	/** `bytes` in URL-safe Base64, padded with `=` unless `complement` is false. */
	public static function urlEncode(bytes:Bytes, complement:Bool = false):String
		return std.encoding.Base64.encode(bytes, UrlSafe, complement);

	/** The bytes the URL-safe Base64 text `str` stands for; throws when it is not Base64. */
	public static function urlDecode(str:String, complement:Bool = false):Bytes
		return decoded(std.encoding.Base64.decode(str, UrlSafe));

	static function decoded(result:Result<Bytes, std.encoding.DecodeError>):Bytes
		return switch result {
			case Ok(bytes): bytes;
			case Err(Invalid(position)): throw 'Invalid Base64 character at $position';
			case Err(_): throw "Truncated Base64 text";
		};
}
