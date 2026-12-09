package std.code;

import haxe.io.BytesInput;
import haxe.io.BytesOutput;
import std.bytes.Bytes;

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
		var payloadBytes = Bytes.ofString(payload), output = new BytesOutput();
		output.bigEndian = false;
		output.writeString("RST");
		output.writeByte(VERSION);
		output.writeInt32(payloadBytes.length);
		output.write(payloadBytes);
		return output.getBytes();
	}

	/** The state `encode` wrote into `bytes`; throws for bytes it did not write. */
	public static function decode(bytes:Bytes):PluginState {
		var input = new BytesInput(bytes);
		input.bigEndian = false;
		try {
			if (input.readString(3) != "RST" || input.readByte() != VERSION)
				throw new Exception("not plugin state of this version");
			var length = input.readInt32();
			if (length < 0 || length > bytes.length - input.position)
				throw new Exception("plugin state with an invalid payload length");
			var result = new PluginState(input.readString(length));
			if (input.position != bytes.length)
				throw new Exception("plugin state with trailing bytes");
			return result;
		} catch (_:haxe.io.Eof) {
			throw new Exception("truncated plugin state");
		}
	}
}
