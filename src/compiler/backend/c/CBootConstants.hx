package compiler.backend.c;

import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeTools;

/** The one value a static holds whenever a program reads it. */
enum CBootConstant {
	BootInt(value:Int);
	BootFloat(value:Float);
	BootBool(value:Bool);
}

/** The result of `CBootConstants.analyze` together with the functions it inspected, so an edit elsewhere can reuse it. */
typedef CBootResult = {
	final constants:Map<String, CBootConstant>;
	final keys:Map<String, String>;

	/** Every function name looked up while walking boot code (whether or not a Haxe body existed for it). */
	final visited:SymbolMap<Bool>;

	/** How many entries in `visited` matched a function present in `functions`. */
	final presentVisitedCount:Int;

	/** Every function in `functions` that contained at least one `GlobalSet`. */
	final globalSetFunctions:SymbolMap<Bool>;

	/** Count of entries in `globalSetFunctions`. */
	final globalSetCount:Int;
}

/**
 * The `Int`, `Float` and `Bool` statics that hold one constant for every read the program makes, so the C can name the constant
 * and the C compiler can use it: a division by it, say, becomes shifts and masks. A static qualifies when:
 * - the whole program has one store of it, and that store's value is a constant;
 * - the store comes before anything that could read the static. Initializers run in Haxe's order, so one that runs earlier and
 *   reads a later static sees 0 or false, which this must keep.
 *
 * The second is proven by following boot code from the entry in the order it runs, and stopping at the first step that could run
 * code this does not see into: a virtual or closure call, a native given a value it could call back through, or a branch. A call
 * made on the way is followed only when nothing it can reach does any of those (`runsOnlyShownCode`); the globals such a call
 * reads are read before the stores that come after it, so they do not qualify.
 */
class CBootConstants {
	/** The body of each function of the program, by name (populated when constructed from `IrBody`s). */
	final bodies:Map<String, IrBody> = [];

	/** The functions of the program, by symbol id (populated when constructed from `IrFunction`s, decoded lazily). */
	final functions:Null<SymbolMap<IrFunction>>;

	final decodedBodies:SymbolMap<IrBody> = new SymbolMap();
	final visited:SymbolMap<Bool> = new SymbolMap();
	var presentVisitedCount = 0;
	final globalSetFunctions:SymbolMap<Bool> = new SymbolMap();
	var globalSetCount = 0;

	final natives:Map<String, Array<IrType>> = [];

	/** How many stores of each global the program has. */
	final stores:Map<String, Int> = [];

	/** Globals something read before their store. */
	final early:Map<String, Bool> = [];

	final constants:Map<String, CBootConstant> = [];

	/** Functions already asked about: true also while one is being looked at, as recursion adds nothing it has not. */
	final shown:Map<String, Bool> = [];

	/** The boot functions walked, each of which runs once. */
	final walked:Map<String, Bool> = [];

	function new(program:IrProgram, ?functionBodies:Array<IrBody>, ?irFunctions:Array<IrFunction>) {
		if (irFunctions != null) {
			var map = new SymbolMap<IrFunction>();
			functions = map;
			for (fn in irFunctions) {
				var id = fn.symbol.symbolId();
				map.set(id, fn);
				if (!fn.mayContain(IrOpcode.GlobalSet))
					continue;
				var body = fn.encodedBody();
				decodedBodies.set(id, body);
				var hadStore = false;
				for (block in 0...body.blockCount()) {
					var row = body.firstRow(block);
					while (row >= 0) {
						if (body.opcode(row) == IrOpcode.GlobalSet) {
							var name = body.symbol(row).name;
							stores.set(name, (stores.get(name) ?? 0) + 1);
							hadStore = true;
						}
						row = body.nextRow(row);
					}
				}
				if (hadStore && !globalSetFunctions.exists(id)) {
					globalSetFunctions.set(id, true);
					globalSetCount++;
				}
			}
		} else {
			functions = null;
			if (functionBodies != null)
				for (body in functionBodies) {
					bodies.set(body.name, body);
					if (!body.mayContain(IrOpcode.GlobalSet))
						continue;
					for (block in 0...body.blockCount()) {
						var row = body.firstRow(block);
						while (row >= 0) {
							if (body.opcode(row) == IrOpcode.GlobalSet) {
								var name = body.symbol(row).name;
								stores.set(name, (stores.get(name) ?? 0) + 1);
							}
							row = body.nextRow(row);
						}
					}
				}
		}
		for (native in program.natives)
			natives.set(native.name, native.arguments);
		for (native in program.cNatives)
			natives.set(native.name, native.arguments);
	}

	function lookupBody(name:String):Null<IrBody> {
		var fnMap = functions;
		if (fnMap == null)
			return bodies.get(name);
		var id = SymbolTable.intern(name);
		var fn = fnMap.get(id);
		if (!visited.exists(id)) {
			visited.set(id, true);
			if (fn != null)
				presentVisitedCount++;
		}
		if (fn == null)
			return null;
		var known = decodedBodies.get(id);
		if (known == null) {
			known = fn.encodedBody();
			decodedBodies.set(id, known);
		}
		return known;
	}

	/** The constant statics of `program`, whose functions' bodies are `functionBodies`, by global name. */
	public static function of(program:IrProgram, functionBodies:Array<IrBody>):Map<String, CBootConstant> {
		var analysis = new CBootConstants(program, functionBodies, null);
		var entry = analysis.lookupBody(program.entryPoint);
		if (entry != null)
			analysis.walk(entry);
		return analysis.constants;
	}

	/**
	 * Analyzes `program` from `functions`, decoding only bodies that may contain `GlobalSet` or are reached during boot
	 * walking, and recording the inspected function sets so subsequent warm builds can skip re-analysis when none changed.
	 */
	public static function analyze(program:IrProgram, functions:Array<IrFunction>):CBootResult {
		var analysis = new CBootConstants(program, null, functions);
		var entry = analysis.lookupBody(program.entryPoint);
		if (entry != null)
			analysis.walk(entry);
		var keys:Map<String, String> = [for (name => value in analysis.constants) name => key(value)];
		return {
			constants: analysis.constants,
			keys: keys,
			visited: analysis.visited,
			presentVisitedCount: analysis.presentVisitedCount,
			globalSetFunctions: analysis.globalSetFunctions,
			globalSetCount: analysis.globalSetCount
		};
	}

	/** A text that differs whenever the C a read of `constant` becomes does, for the unit cache; "" for no constant. */
	public static function key(constant:Null<CBootConstant>):String
		return switch constant {
			case null: "";
			case BootInt(value): 'i$value';
			case BootFloat(value):
				var bits = runtime.FloatBits.toInt64(value);
				'f${bits.high}:${bits.low}';
			case BootBool(value): 'b$value';
		}

	/**
	 * Follows `body`'s first block in order. False when it stopped: what runs after that point may read any static, so no later
	 * store counts, while the stores already met were made before it.
	 */
	function walk(body:IrBody):Bool {
		if (body.blockCount() == 0)
			return false;
		var row = body.firstRow(0), terminator = body.terminatorRow(0);
		while (row >= 0 && row != terminator) {
			switch body.opcode(row) {
				case IrOpcode.GlobalSet:
					var name = body.symbol(row).name;
					var value = constantOf(body, row);
					if (value != null && stores.get(name) == 1 && !early.exists(name))
						constants.set(name, value);
				case IrOpcode.Call if (body.symbol(row).hasFlag(IrSymbol.FLAG_BOOT_INIT)):
					var name = body.symbol(row).name;
					var callee = lookupBody(name);
					if (callee == null || walked.exists(name))
						return false;
					walked.set(name, true);
					if (!walk(callee))
						return false;
				default:
					if (!shownRow(body, row))
						return false;
			}
			row = body.nextRow(row);
		}
		// Only a straight line is followed: past a branch, the order of what runs is not this one.
		return terminator >= 0 && body.opcode(terminator) == IrOpcode.Return;
	}

	function constantOf(body:IrBody, row:Int):Null<CBootConstant> {
		var value = body.operand(row, 0);
		var made = body.definingRow(value);
		if (made < 0)
			return null;
		var type = IrTypeTools.valueType(body.valueType(value));
		return switch body.opcode(made) {
			case IrOpcode.ConstInt if (type == I32): BootInt(body.aux(made));
			case IrOpcode.ConstFloat if (type == F64): BootFloat(body.float(made));
			case IrOpcode.ConstBool if (type == Bool): BootBool(body.aux(made) == 1);
			default: null;
		}
	}

	/** Whether the row runs no code but what the program shows, noting the globals it reads before their store. */
	function shownRow(body:IrBody, row:Int):Bool {
		return switch body.opcode(row) {
			case IrOpcode.GlobalGet:
				var name = body.symbol(row).name;
				if (!constants.exists(name))
					early.set(name, true);
				true;
			case IrOpcode.Call: runsOnlyShownCode(body.symbol(row).name);
			case IrOpcode.CNativeCall: cannotCallBack(body.symbol(row).name);
			// Whatever takes the value can run no more than the function's body, which counts as run from here on.
			case IrOpcode.StaticClosure: runsOnlyShownCode(body.symbol(row).name);
			case IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
				IrOpcode.ConstString, IrOpcode.ConstBool, IrOpcode.ConstNull, IrOpcode.TypeValue, IrOpcode.ToDyn,
				IrOpcode.IntToFloat, IrOpcode.IntToInt64, IrOpcode.Int64ToInt, IrOpcode.Int64ToFloat,
				IrOpcode.FloatToInt,
				IrOpcode.FloatToFloat, IrOpcode.GlobalSet, IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div,
				IrOpcode.Mod, IrOpcode.BitAnd, IrOpcode.BitXor, IrOpcode.BitOr, IrOpcode.ShiftLeft, IrOpcode.ShiftRight,
				IrOpcode.UnsignedShiftRight, IrOpcode.Less, IrOpcode.LessEqual, IrOpcode.Equal, IrOpcode.UnsignedLess,
				IrOpcode.UnsignedLessEqual, IrOpcode.UnsignedDiv, IrOpcode.UnsignedMod, IrOpcode.UnsignedToFloat,
				IrOpcode.Upcast, IrOpcode.ExactCast, IrOpcode.ClassId, IrOpcode.ExactTypeTest, IrOpcode.NullCheck,
				IrOpcode.NewObject, IrOpcode.NewArray, IrOpcode.Select, IrOpcode.FloatUnary, IrOpcode.RefEqual,
				IrOpcode.BitCast, IrOpcode.StringLength, IrOpcode.StringByteAt,
				IrOpcode.ArrayGet, IrOpcode.ArraySet, IrOpcode.ArraySize, IrOpcode.MakeEnum, IrOpcode.EnumIndex,
				IrOpcode.EnumField, IrOpcode.Jump, IrOpcode.Branch, IrOpcode.Switch, IrOpcode.Return,
				IrOpcode.Unreachable: true;
			// Without a handler in anything shown, a throw ends the program.
			case IrOpcode.Throw, IrOpcode.Rethrow: true;
			// A field of an object with a class is a load or a store; through anything else it goes by name.
			case IrOpcode.FieldGet, IrOpcode.FieldSet: switch body.valueType(body.operand(row, 0)) {
					case Obj(_): true;
					default: false;
				};
			default: false;
		}
	}

	/** Whether everything a call of `name` can run is code this sees: no call that is dispatched, made through a value or back. */
	function runsOnlyShownCode(name:String):Bool {
		var known = shown.get(name);
		if (known != null)
			return known;
		var body = lookupBody(name);
		if (body == null)
			return cannotCallBack(name);
		shown.set(name, true);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (!shownRow(body, row)) {
					shown.set(name, false);
					return false;
				}
				row = body.nextRow(row);
			}
		}
		return true;
	}

	/** Whether `name` is a native given only values it cannot reach Haxe code through. */
	function cannotCallBack(name:String):Bool {
		var arguments = natives.get(name);
		if (arguments == null)
			return false;
		for (argument in arguments)
			switch argument {
				case I32, I64, F64, Bool, Bytes:
				// A function value is a static function's, checked where it was made (`shownRow`).
				case Function(_, _):
				case Obj(owner) if (owner.name() == "String"):
				default:
					return false;
			}
		return true;
	}
}
