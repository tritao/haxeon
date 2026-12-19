package std.crypto;

import std.RuntimeError;
import std.RuntimeErrorKind;
import std.bytes.Bytes;

/*
 * BLAKE3-256 cryptographic hash, called as `Blake3.digest(bytes)` or incrementally via `new Hasher()` after
 * `import std.crypto.Blake3;`. Hexadecimal is the digest's `toHex()`.
 */

internal inline final STATE_SIZE = 2048;
internal inline final DIGEST_SIZE = 32;

#if !wasm
@:hlNative("haxeon_runtime", "__blake3")
internal extern function nativeDigest(input:Bytes):Bytes;

@:hlNative("haxeon_runtime", "__blake3_init")
internal extern function nativeInit(state:Bytes):Void;

@:hlNative("haxeon_runtime", "__blake3_update")
internal extern function nativeUpdate(state:Bytes, input:Bytes, offset:Int, length:Int):Void;

@:hlNative("haxeon_runtime", "__blake3_finalize")
internal extern function nativeFinalize(state:Bytes):Bytes;
#end

/** The BLAKE3-256 digest of `input`: 32 bytes. */
function digest(input:Bytes):Bytes {
	#if wasm
	var output = Bytes.alloc(DIGEST_SIZE);
	var scratch = Bytes.alloc(STATE_SIZE);
	runtime.wasm.HaxeonBlake3.digest(input, output, scratch);
	return output;
	#else
	return nativeDigest(input);
	#end
}

/**
 * An incremental BLAKE3-256 hasher. Feed bytes with `update` or `updateSlice`, read the 32-byte digest with
 * `finalize` without disturbing the hasher's state, fork with `clone`, or clear with `reset`.
 */
class Hasher {
	final state:Bytes;

	/** A new hasher initialized to the empty input. */
	public function new() {
		state = Bytes.alloc(STATE_SIZE);
		reset();
	}

	/** Feeds all bytes of `input` into the hasher. */
	public function update(input:Bytes):Void
		updateSlice(input, 0, input.length);

	/** Feeds `length` bytes of `input` starting at `offset` into the hasher. */
	public function updateSlice(input:Bytes, offset:Int, length:Int):Void {
		if (length < 0)
			throw new RuntimeError(RuntimeErrorKind.InvalidLength,
				'BLAKE3 slice length $length is negative');
		if (offset < 0 || offset > input.length || length > input.length - offset)
			throw new RuntimeError(RuntimeErrorKind.IndexOutOfBounds,
				'BLAKE3 slice ($offset, $length) is outside ${input.length} bytes');
		if (length == 0)
			return;
		#if wasm
		var slice = offset == 0 && length == input.length ? input : input.sub(offset, length);
		runtime.wasm.HaxeonBlake3.update(state, slice);
		#else
		nativeUpdate(state, input, offset, length);
		#end
	}

	/** The 32-byte BLAKE3-256 digest of all bytes fed so far. Does not modify the hasher's state. */
	public function finalize():Bytes {
		#if wasm
		var output = Bytes.alloc(DIGEST_SIZE);
		runtime.wasm.HaxeonBlake3.finalize(state, output);
		return output;
		#else
		return nativeFinalize(state);
		#end
	}

	/** An independent copy of this hasher at its current state. */
	public function clone():Hasher {
		var copy = new Hasher();
		copy.state.blit(0, state, 0, STATE_SIZE);
		return copy;
	}

	/** Resets the hasher back to the empty input. */
	public function reset():Void {
		#if wasm
		runtime.wasm.HaxeonBlake3.init(state);
		#else
		nativeInit(state);
		#end
	}
}
