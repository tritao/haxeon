// Stock Haxe builds the compiler and its tools too (common.hxml), and its Array lacks `truncate` and `reserve`. This supplies both
// for every module under src/. Haxeon reads no import.hx file, and its arrays have their own.
#if !haxeon
using compiler.core.StockArrays;
#end
