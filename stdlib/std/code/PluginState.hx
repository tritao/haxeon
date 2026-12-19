package std.code;

import std.bytes.Bytes;
import std.bytes.BytesBuffer;

/** The state a plugin generation hands the next one across a reload (`ReloadablePlugin`), versioned and owned by the host. */
class PluginState {
	/** The version of the encoding `encode` writes. */
	public static inline final VERSION = 1;

	/** The state as the plugin saved it. */
	public final payload:String;

	/** State holding `payload`. */
	public function new(payload:String)
		this.payload = payload;

	/** The state as the bytes a plugin's `saveState` answers. */
	public function encode():Bytes {
		var payloadBytes = Bytes.ofString(payload);
		var output = new BytesBuffer(8 + payloadBytes.length);
		output.addString("RST");
		output.addByte(VERSION);
		output.addInt32(payloadBytes.length);
		output.add(payloadBytes);
		return output.getBytes();
	}

	/** The state `encode` wrote into `bytes`; throws for bytes it did not write. */
	public static function decode(bytes:Bytes):PluginState {
		if (bytes.length < 3)
			throw new Exception("truncated plugin state");
		if (bytes.getString(0, 3) != "RST")
			throw new Exception("not plugin state of this version");
		if (bytes.length < 4)
			throw new Exception("truncated plugin state");
		if (bytes.get(3) != VERSION)
			throw new Exception("not plugin state of this version");
		if (bytes.length < 8)
			throw new Exception("truncated plugin state");
		var length = bytes.getInt32(4);
		if (length < 0 || length > bytes.length - 8)
			throw new Exception("plugin state with an invalid payload length");
		if (length != bytes.length - 8)
			throw new Exception("plugin state with trailing bytes");
		return new PluginState(bytes.getString(8, length));
	}
}
