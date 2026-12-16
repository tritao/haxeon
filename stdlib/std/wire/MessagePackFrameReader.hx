package std.wire;

import std.bytes.Bytes;

/**
 * Frames (`MessagePackFrame`) assembled from a byte stream as it arrives. `feed` takes what it can and says how much; 0 is
 * backpressure, and the caller keeps the rest and drains `take` before feeding again. Memory is bounded by
 * `maxQueuedBytes` and the ten-byte header.
 */
class MessagePackFrameReader {
	final maxPayload:Int;
	final maxQueuedBytes:Int;
	final maxMessages:Int;
	final header:Bytes = Bytes.alloc(MessagePackFrame.HEADER_BYTES);
	final queued:Array<Bytes> = [];
	var queueHead:Int = 0;
	var headerUsed:Int = 0;
	var payload:Null<Bytes>;
	var payloadUsed:Int = 0;
	var reservedBytes:Int = 0;
	var failed:Bool = false;

	/**
	 * A reader taking payloads up to `maxPayload` bytes, queueing up to `maxMessages` of them and `maxQueuedBytes`
	 * bytes until `take`.
	 */
	public function new(maxPayload:Int = 4 * 1024 * 1024, maxQueuedBytes:Int = 8 * 1024 * 1024, maxMessages:Int = 32) {
		if (maxPayload < 0
			|| maxQueuedBytes < maxPayload
			|| maxQueuedBytes > 0x7fffffff - MessagePackFrame.HEADER_BYTES
			|| maxMessages < 1)
			throw new Exception("Invalid frame reader limits");
		this.maxPayload = maxPayload;
		this.maxQueuedBytes = maxQueuedBytes;
		this.maxMessages = maxMessages;
	}

	/** How many bytes the reader holds: queued payloads and the frame being assembled. */
	public function bufferedBytes():Int
		return reservedBytes + headerUsed;

	/** How many payloads wait to be taken. */
	public function bufferedMessages():Int
		return queued.length - queueHead;

	/**
	 * Takes up to `budget` of the `length` bytes at `offset`, and gives how many it took. A malformed frame is its error, after
	 * which the reader takes nothing more: the stream must be started again.
	 */
	public function feed(bytes:Bytes, offset:Int, length:Int, budget:Int = 65536):Result<Int, WireError> {
		if (failed)
			throw new Exception("Frame reader failed; start a fresh connection");
		if (bytes == null || offset < 0 || length < 0 || offset > bytes.length || length > bytes.length - offset
			|| budget < 0)
			throw new Exception("Invalid frame input range");
		var limit = length.min(budget);
		var consumed = 0;
		while (consumed < limit) {
			if (queued.length - queueHead >= maxMessages)
				break;
			if (headerUsed < header.length) {
				var count = (header.length - headerUsed).min(limit - consumed);
				header.blit(headerUsed, bytes, offset + consumed, count);
				headerUsed += count;
				consumed += count;
				if (headerUsed < header.length)
					break;
			}
			var current = payload;
			if (current == null) {
				var size = switch MessagePackFrame.payloadLength(header, maxPayload) {
					case Ok(size): size;
					case Err(error):
						failed = true;
						return Err(error);
				};
				if (size > maxQueuedBytes - reservedBytes)
					break;
				current = Bytes.alloc(size);
				payload = current;
				reservedBytes += size;
				payloadUsed = 0;
			}
			var count = (current.length - payloadUsed).min(limit - consumed);
			current.blit(payloadUsed, bytes, offset + consumed, count);
			payloadUsed += count;
			consumed += count;
			if (payloadUsed == current.length) {
				queued.push(current);
				payload = null;
				headerUsed = 0;
			}
		}
		return Ok(consumed);
	}

	/** Transfers an assembled payload without a second framing copy. */
	public function take():Null<Bytes> {
		if (queueHead >= queued.length)
			return null;
		var value = queued[queueHead];
		queueHead++;
		if (queueHead == queued.length) {
			queued.truncate(0);
			queueHead = 0;
		} else if (queueHead >= 16 && queueHead * 2 >= queued.length) {
			var remaining = queued.length - queueHead;
			for (i in 0...remaining)
				queued[i] = queued[queueHead + i];
			queued.truncate(remaining);
			queueHead = 0;
		}
		reservedBytes -= value.length;
		return value;
	}
}
