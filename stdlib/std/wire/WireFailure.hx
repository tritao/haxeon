package std.wire;

/**
 * How a reader, or a codec given to `decodeWith`, fails a decode: it throws one, and the decode returns `error` as its
 * `Err`. Code outside a decode never sees one, since the entry points return a `Result`.
 */
class WireFailure extends Exception {
	/** Why the input could not be decoded. */
	public final error:WireError;

	/** A failure for `error`, whose message describes it. */
	public function new(error:WireError) {
		super(switch error {
			case Truncated: "Wire input is truncated";
			case TrailingData: "Wire input has trailing data";
			case Malformed(reason), LimitExceeded(reason), IncompatibleSchema(reason): reason;
		});
		this.error = error;
	}

	/** What a generated decoder throws where the input does not fit the decoded type: a missing field, an unknown case. */
	@:allow(std.wire)
	static function malformed(reason:String):WireFailure
		return new WireFailure(Malformed(reason));

	/** What `decode` gives for `input`, or the error it fails with: the entry points' and the generated decoders' `Result`. */
	/** `decode` as a function that returns its `Result` (`settle`): what an RPC method's generated decoder is. */
	@:allow(std.wire)
	@:allow(haxeon.rpc)
	static function decoding<I, T>(@:escaping decode:I->T):I->Result<T, WireError>
		return input -> settle(decode, input);

	@:allow(std.wire)
	static function settle<I, T>(decode:I->T, input:I):Result<T, WireError> {
		try {
			return Ok(decode(input));
		} catch (failure:WireFailure) {
			return Err(failure.error);
		}
	}
}
