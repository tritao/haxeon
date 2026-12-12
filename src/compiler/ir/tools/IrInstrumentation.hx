package compiler.ir.tools;

import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrBodyCursor;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPosition;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrValueId;

/**
 * The functions an instrumented build probes: glob patterns over qualified function names (`*` matches any run of
 * characters). A pattern also matches every member of the class or package it names, so `Math` covers `Math.sin` and
 * `haxe.ds` covers `haxe.ds.StringMap.get`. Generated closures match by the function that declares them.
 */
@:nullSafety(Strict)
class IrInstrumentationScope {
	public final include:Array<String>;
	public final exclude:Array<String>;

	final includePatterns:Array<EReg>;
	final excludePatterns:Array<EReg>;

	public function new(include:Array<String>, exclude:Array<String>) {
		this.include = include.length == 0 ? ["*"] : include;
		this.exclude = exclude;
		includePatterns = [for (pattern in this.include) compile(pattern)];
		excludePatterns = [for (pattern in exclude) compile(pattern)];
	}

	/** Parses the `haxeon-instrument-include` / `-exclude` define value: patterns separated by commas. */
	public static function patterns(value:Null<String>):Array<String> {
		if (value == null)
			return [];
		return [
			for (pattern in value.split(","))
				if (StringTools.trim(pattern) != "") StringTools.trim(pattern)
		];
	}

	public function key():String
		return include.join(",") + "|" + exclude.join(",");

	public function covers(functionName:String):Bool {
		var subject = declaringName(functionName);
		for (pattern in excludePatterns)
			if (pattern.match(subject))
				return false;
		for (pattern in includePatterns)
			if (pattern.match(subject))
				return true;
		return false;
	}

	/** `$lambda:pkg.Class.method:local#0` is matched as `pkg.Class.method`. */
	static function declaringName(name:String):String {
		if (!StringTools.startsWith(name, "$"))
			return name;
		var start = name.indexOf(":");
		if (start < 0)
			return name;
		var end = name.indexOf(":", start + 1);
		return end < 0 ? name.substr(start + 1) : name.substring(start + 1, end);
	}

	static function compile(pattern:String):EReg {
		var body = [for (part in pattern.split("*")) escape(part)].join(".*");
		return new EReg("^" + body + "(\\..*)?$", "");
	}

	static function escape(text:String):String {
		var out = new StringBuf();
		for (i in 0...text.length) {
			var c = text.charAt(i);
			if ("\\^$.|?*+()[]{}".indexOf(c) >= 0)
				out.add("\\");
			out.add(c);
		}
		return out.toString();
	}
}

/**
 * Adds profiler probes to a function after inlining, so only functions that remain calls are probed: an enter probe at
 * entry, an exit probe before every return, and, around every try, the instrumentation depth saved before the try and
 * restored in its catch, which closes the slices of the calls a throw skipped. Throws leave no exit probe; the catch
 * that stops them (or the runtime, for one that reaches C) unwinds instead. A function the scope leaves out still saves
 * and restores the depth around its tries, since a throw it catches may have skipped probed calls.
 *
 * Each backend lowers the probes: HashLink calls libhl natives (the x86-64 JIT inlines their recording check), and wasm drops them.
 */
@:nullSafety(Strict)
class IrInstrumentation {
	public static inline var Enter = "__prof_enter";
	public static inline var Exit = "__prof_exit";
	public static inline var Depth = "__prof_depth";
	public static inline var Unwind = "__prof_unwind";

	public static function natives():Array<IrNative>
		return [
			{
				name: Enter,
				library: "std",
				symbol: "prof_call_enter",
				arguments: [],
				result: Void
			},
			{
				name: Exit,
				library: "std",
				symbol: "prof_call_exit",
				arguments: [],
				result: Void
			},
			{
				name: Depth,
				library: "std",
				symbol: "prof_call_depth",
				arguments: [],
				result: I32
			},
			{
				name: Unwind,
				library: "std",
				symbol: "prof_call_unwind",
				arguments: [I32],
				result: Void
			}
		];

	public static function isProbe(name:String):Bool
		return name == Enter || name == Exit || name == Depth || name == Unwind;

	/**
	 * The program without probes, for a backend that does not record yet: probe calls go, and a saved depth becomes 0.
	 * Functions without probes are kept as they are.
	 */
	public static function strip(program:IrProgram):IrProgram {
		if (![for (native in program.natives) native.name].contains(Enter))
			return program;
		program.functions = [for (fn in program.functions) stripped(fn)];
		program.natives = [for (native in program.natives) if (!isProbe(native.name)) native];
		return program;
	}

	/** `fn` without probes, or `fn` when it has none. */
	static function stripped(fn:IrFunction):IrFunction {
		var source = fn.encodedBody();
		if (!probed(source))
			return fn;
		var body = source.thaw(), depth = IrSymbol.of(Depth).id;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				if (body.opcode(row) == IrOpcode.Call && isProbe(body.symbol(row).name)) {
					if (body.aux(row) == depth)
						body.setOperation(row, IrOpcode.ConstInt, 0);
					else
						body.removeRow(block, row);
				}
				row = next;
			}
		}
		return IrFunction.ofOwnedBody(body);
	}

	static function probed(body:IrBody):Bool {
		for (row in body.rows())
			if (body.opcode(row) == IrOpcode.Call && isProbe(body.symbol(row).name))
				return true;
		return false;
	}

	/** The function with probes, or the function itself when the scope leaves it out and it has no try. */
	public static function apply(fn:IrFunction, scope:IrInstrumentationScope):IrFunction {
		var source = fn.encodedBody();
		if (source.blockCount() == 0)
			return fn;
		var covered = scope.covers(fn.name);
		if (!covered && !hasTry(source))
			return fn;
		var body = source.thaw(), cursor = new IrBodyCursor(body), position = IrPosition.generated("profiler probe");
		function probe(block:Int, before:Int, name:String, type:IrType, operands:Array<IrValueId>):IrValueId {
			var output = cursor.value("$prof", type);
			cursor.atPosition(block, before, position);
			cursor.emit(IrOpcode.Call, output, IrSymbol.of(name).id, operands);
			return output;
		}

		// The depth each try saved, by its catch block's id.
		var savedDepth:Map<Int, IrValueId> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.BeginTry)
					savedDepth.set(body.auxInt(row, 0), probe(block, row, Depth, I32, []));
				row = body.nextRow(row);
			}
		}
		for (block in 0...body.blockCount()) {
			// A catch block starts with its Catch (after any phis); the unwind follows it.
			var row = body.firstRow(block);
			while (row >= 0 && body.opcode(row) != IrOpcode.Catch)
				row = body.nextRow(row);
			var depth = savedDepth.get(body.blockId(block));
			if (row >= 0 && depth != null)
				probe(block, body.nextRow(row), Unwind, Void, [depth]);
			var terminator = body.terminatorRow(block);
			if (covered && terminator >= 0 && body.opcode(terminator) == IrOpcode.Return)
				probe(block, terminator, Exit, Void, []);
		}
		if (covered) {
			var first = body.firstRow(0);
			while (first >= 0 && body.opcode(first) == IrOpcode.Phi)
				first = body.nextRow(first);
			probe(0, first, Enter, Void, []);
		}
		return IrFunction.ofBody(body.freeze(true));
	}

	static function hasTry(body:IrBody):Bool {
		for (row in body.rows())
			if (body.opcode(row) == IrOpcode.BeginTry)
				return true;
		return false;
	}
}
