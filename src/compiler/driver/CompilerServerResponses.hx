package compiler.driver;

import compiler.driver.CompilerServerProtocol.CompilerServerResponse;
import haxe.io.Input;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;

/** The responses a compile server writes on one connection, which this alone reads: it takes from `input` as much as has come. */
class CompilerServerResponses {
	static inline final CHUNK_BYTES = 8192;

	final input:Input;
	final chunk = Bytes.alloc(CHUNK_BYTES);
	var start = 0;
	var end = 0;

	public function new(input:Input)
		this.input = input;

	/** The next response, waiting for its whole line; throws `haxe.io.Eof` when the server closed the connection before it. */
	public function next():CompilerServerResponse {
		var line = new BytesBuffer();
		while (true) {
			var stop = start;
			while (stop < end && chunk.get(stop) != "\n".code)
				stop++;
			line.addBytes(chunk, start, stop - start);
			if (stop < end) {
				start = stop + 1;
				return CompilerServerProtocol.parseResponse(line.getBytes().toString());
			}
			start = 0;
			end = 0;
			end = input.readBytes(chunk, 0, chunk.length);
		}
	}
}
