// Stock Haxe builds the compiler and its tools too (common.hxml), and its Array has no `truncate` (ADR 0030): this gives it one
// for every module under src/. Haxeon reads no import.hx file, and its arrays have their own.
#if !haxeon
using compiler.core.StockArrays;
#end
