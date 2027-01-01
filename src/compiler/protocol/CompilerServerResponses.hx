package compiler.protocol;

import compiler.protocol.CompilerServerProtocol.CompilerServerResponse;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.io.Reader;

/** The responses a compile server writes on one connection, which this alone reads: it takes from `input` as much as has come. */
class CompilerServerResponses {
	static inline final CHUNK_BYTES = 8192;

	final input:Reader;
	final chunk = Bytes.alloc(CHUNK_BYTES);
	var start = 0;
	var end = 0;

	public function new(input:Reader)
		this.input = input;

	/** The next response, waiting for its whole line; throws when the connection fails, or the server closed it before the line. */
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
			end = switch input.read(chunk) {
				case Ok(0): throw Exception("The compile server closed the connection");
				case Ok(count): count;
				case Err(error): throw Exception('Could not read from the compile server: ${error.describe()}');
			}
		}
	}
}
