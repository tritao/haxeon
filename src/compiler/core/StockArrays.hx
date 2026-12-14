package compiler.core;

#if !haxeon
/**
 * The array methods stock Haxe lacks, for its builds of the compiler and tools (`src/import.hx`) and its type check of the tests
 * (`tests/import.hx`, `tests/compiler/import.hx`); Haxeon's arrays have their own.
 */
@:nullSafety(Strict)
class StockArrays {
	/** Stock Haxe has no capacity hint. Like Wasm, it can ignore this without changing the array. */
	public static inline function reserve<T>(values:Array<T>, capacity:Int):Void {}

	/** `values.truncate(length)` (ADR 0030): keeps the first `length` elements, and never lengthens the array. */
	public static inline function truncate<T>(values:Array<T>, length:Int):Void
		if (length < values.length)
			values.resize(length);
}
#end
