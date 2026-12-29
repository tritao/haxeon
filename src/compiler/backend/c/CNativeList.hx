package compiler.backend.c;

import compiler.backend.hl.HlCode;
import compiler.backend.hl.lower.HlLoweringDecisions;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrCNative;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrBody;
import compiler.ir.IrOpcode;

/**
 * `natives.txt` of a C build: what the program needs of native libraries, which its link reads to leave out the rest
 * (`haxeon_add_c_executable`, docs/design/AOT_BACKEND.md, "What a release executable links"). One fact a line, sorted:
 *
 *     hashlink LIBRARY      it loads the HashLink library LIBRARY, which finds the VM's functions in the executable
 *     open                  it opens libraries, and finds their functions, by names it has at run time (`std.ffi`)
 *     c LIBRARY FUNCTION    it may call FUNCTION of the plain C library LIBRARY (`@library`)
 */
class CNativeList {
	/** The native that opens a library by a name the program gives it. */
	static inline final OPEN = "native_open";

	/** The native that is given the names of a library and its functions as Strings, to release an out-pointer's value. */
	static inline final OWNED_FROM_SLOT = "native_pointer_owned_from_slot";

	final code:HlCode;
	final program:IrProgram;
	final bodies:Array<IrBody>;
	final usedSlots:Map<Int, Bool>;

	/** `usedSlots` are the slots of the natives the C text names; `bodies`, every function's. */
	public function new(code:HlCode, program:IrProgram, bodies:Array<IrBody>, usedSlots:Map<Int, Bool>) {
		this.code = code;
		this.program = program;
		this.bodies = bodies;
		this.usedSlots = usedSlots;
	}

	public function write():String {
		var lines:Map<String, Bool> = [], libraries:Map<String, Bool> = [], namesFunctions = false;
		function called(library:String, name:String):Void {
			libraries.set(library, true);
			lines.set('c $library $name', true);
		}
		for (native in dispatched()) {
			called(native.library, native.symbol);
			var release = native.pointerRelease;
			if (release != null && release != "")
				called(native.library, release);
		}
		for (entry in code.natives) {
			var library = code.strings[entry.library], name = code.strings[entry.name];
			if (StringTools.startsWith(library, HlLoweringDecisions.PLAIN_C_LIBRARY)) {
				// Every C function the program declares is in the table, called or not.
				if (usedSlots.exists(entry.functionIndex))
					called(library.removePrefix(HlLoweringDecisions.PLAIN_C_LIBRARY), name);
			} else if (CModule.nativeSymbol(library, name) == null)
				lines.set('hashlink $library', true);
			else if (library == "haxeon_runtime" && name == OPEN)
				lines.set("open", true);
			else if (library == "haxeon_runtime" && name == OWNED_FROM_SLOT)
				namesFunctions = true;
		}
		// The names are String constants of the bindings: any that could be a C function may be one of any of the libraries.
		if (namesFunctions)
			for (text in code.strings)
				if (isIdentifier(text))
					for (library in libraries.keys())
						lines.set('c $library $text', true);
		for (library in libraries.keys())
			if (StringTools.endsWith(library, ".hdll"))
				lines.set('hashlink $library', true);
		var sorted = [for (line in lines.keys()) line];
		sorted.sort(Reflect.compare);
		return [for (line in sorted) line + "\n"].join("");
	}

	/** The C functions the program calls through the runtime's dispatch, which finds them by name (`HlLoweringDecisions.directCNative`). */
	function dispatched():Array<IrCNative> {
		var candidates = new SymbolMap<IrCNative>(), any = false;
		for (native in program.cNatives)
			if (HlLoweringDecisions.directCNative(native) == null) {
				candidates.set(SymbolTable.intern(native.name), native);
				any = true;
			}
		if (!any)
			return [];
		var found = new SymbolMap<IrCNative>();
		for (body in bodies)
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.CNativeCall) {
						var symbol = body.symbol(row).symbolId(), native = candidates.get(symbol);
						if (native != null)
							found.set(symbol, native);
					}
					row = body.nextRow(row);
				}
			}
		return [for (native in found) native];
	}

	static function isIdentifier(text:String):Bool {
		if (text == "" || CModule.identifier(text) != text)
			return false;
		var first = text.codePointAt(text.startIndex());
		return !(first >= "0".code && first <= "9".code);
	}
}
