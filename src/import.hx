// Haxeon builds the compiler, and reads no import.hx file. This is for the one program stock Haxe still builds from modules of src/:
// the VS Code debug adapter, which is JavaScript (extensions/vscode/scripts/build-adapter.cjs) and links module sections with
// compiler.backend.hl.HlStaticLink. Stock Haxe's Array lacks `truncate` and `reserve`, which this supplies.
#if !haxeon
using compiler.core.StockArrays;
#end
