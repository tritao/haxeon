package editor.lsp;

import compiler.core.Source.SourceFile;

/**
 * An offset in UTF-8 bytes into a document's text, as the compiler's spans count. LSP positions count UTF-16 units and a Haxe
 * `String`'s length counts whatever the target does, so this converts from neither: a raw `Int` becomes one only through `of`,
 * where the caller says it holds bytes, and leaves only through `toInt`.
 */
@:nullSafety(Strict)
abstract ByteOffset(Int) {
	/** The start of a text. */
	public static final ZERO:ByteOffset = new ByteOffset(0);

	inline function new(bytes:Int)
		this = bytes;

	/** `bytes`, which must count UTF-8 bytes (a compiler span's bound, `SourceFile.byteOffsetAt`). */
	public static inline function of(bytes:Int):ByteOffset
		return new ByteOffset(bytes);

	/** The end of `source`'s text. */
	public static inline function endOf(source:SourceFile):ByteOffset
		return new ByteOffset(source.byteLength);

	public static inline function min(a:ByteOffset, b:ByteOffset):ByteOffset
		return a.toInt() <= b.toInt() ? a : b;

	public static inline function max(a:ByteOffset, b:ByteOffset):ByteOffset
		return a.toInt() >= b.toInt() ? a : b;

	public inline function toInt():Int
		return this;

	/** This offset within `0` to `max`. */
	public inline function clamp(max:ByteOffset):ByteOffset
		return new ByteOffset(this < 0 ? 0 : this > max.toInt() ? max.toInt() : this);

	@:op(A == B)
	static inline function equals(a:ByteOffset, b:ByteOffset):Bool
		return a.toInt() == b.toInt();

	@:op(A != B)
	static inline function notEquals(a:ByteOffset, b:ByteOffset):Bool
		return a.toInt() != b.toInt();

	@:op(A < B)
	static inline function less(a:ByteOffset, b:ByteOffset):Bool
		return a.toInt() < b.toInt();

	@:op(A <= B)
	static inline function lessOrEqual(a:ByteOffset, b:ByteOffset):Bool
		return a.toInt() <= b.toInt();

	@:op(A > B)
	static inline function greater(a:ByteOffset, b:ByteOffset):Bool
		return a.toInt() > b.toInt();

	@:op(A >= B)
	static inline function greaterOrEqual(a:ByteOffset, b:ByteOffset):Bool
		return a.toInt() >= b.toInt();
}
