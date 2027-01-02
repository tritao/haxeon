package compiler.backend.wasm.gc;

import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyCursor;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import compiler.ir.passes.arrays.IrValueArrayLayout;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;

/** Facts already fixed by a typed array place, before target-specific field flattening. */
typedef WasmGcValueArrayScalarAccess = {
	final wordBits:Int;
	final strideBits:Int;
	final offsetBits:Int;
	final widthBits:Int;
	final signed:Bool;
	final hasValidity:Bool;
}

/** Specialize scalar runtime calls using their typed array and constant field operands. */
class WasmGcValueArrayAccessors {
	public final accesses:Map<String, WasmGcValueArrayScalarAccess> = [];
	public final program:IrProgram;
	final natives:Map<String, IrNative>;
	final objects:IrObjectTable;
	final enums:Array<IrEnum>;
	final layouts:Map<String, IrValueArrayLayout> = [];
	final added:Array<IrNative> = [];
	final builder = new IrBodyBuilder();

	public function new(source:IrProgram) {
		enums = source.enums;
		natives = [for (native in source.natives) if (isScalar(native.symbol)) native.name => native];
		objects = IrObjectTable.of([for (object in source.objects) object.name => object]);
		program = new IrProgram(source.entryPoint);
		program.functions = [for (fn in source.functions) rewrite(fn)];
		program.natives = source.natives.concat(added);
		program.cNatives = source.cNatives;
		program.objects = source.objects;
		program.interfaces = source.interfaces;
		program.enums = source.enums;
		program.staticFields = source.staticFields;
		program.keepFacts(source);
	}

	public static function isScalar(symbol:String):Bool return switch symbol {
		case "__value_array_read_i32", "__value_array_read_i64", "__value_array_read_bool", "__value_array_read_f32",
			"__value_array_read_f64",
			"__value_array_write_i32", "__value_array_write_i64", "__value_array_write_bool", "__value_array_write_f32",
			"__value_array_write_f64",
			"__value_array_read_ptr", "__value_array_write_ptr", "__value_array_read_type", "__value_array_write_type",
			"__value_array_read_callback", "__value_array_write_callback", "__value_array_clear_scalar": true;
		default: false;
	};

	/**
	 * `fn` with each scalar value-array call whose array type and field operands are known calling its specialized native, on a
	 * copy; `fn` itself when there is none.
	 */
	function rewrite(fn:IrFunction):IrFunction {
		var source = fn.encodedBody(), constants:Null<Map<Int, Int>> = null, specializes = false;
		for (row in source.rows())
			if (source.opcode(row) == IrOpcode.Call && natives.exists(source.symbol(row).name)) {
				if (constants == null)
					constants = constantsOf(source);
				if (specialized(source, row, constants) != null) {
					specializes = true;
					break;
				}
			}
		if (!specializes || constants == null)
			return fn;
		var known:Map<Int, Int> = constants;
		// A copy keeps value ids but not row numbers, so the rewrite walks the copy.
		var edit = IrBodyEdit.openCopy(source, builder),
			body = edit.acquire(builder),
			cursor = new IrBodyCursor(body);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				if (body.opcode(row) == IrOpcode.Call)
					replaceCall(body, block, row, known, cursor);
				row = next;
			}
		}
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take());
	}

	/**
	 * Replaces the call `row` of `body` with a call of its specialized native, when it has one. The array and the index stay, and
	 * a write's value: the field operands are in the specialized native's name.
	 */
	function replaceCall(body:IrBody, block:Int, row:Int, constants:Map<Int, Int>, cursor:IrBodyCursor):Void {
		var native = natives.get(body.symbol(row).name);
		if (native == null)
			return;
		var target = specialize(native, body, [for (index in 0...body.operandCount(row)) body.operand(row, index)],
			constants);
		if (target == null)
			return;
		var operands = [body.operand(row, 0), body.operand(row, 1)];
		if (native.symbol.startsWith("__value_array_write_"))
			operands.push(body.operand(row, body.operandCount(row) - 1));
		cursor.replace(block, row, IrOpcode.Call, IrSymbol.of(target).id, operands);
	}

	/** The constant each integer or boolean constant value of `body` holds. */
	static function constantsOf(body:IrBody):Map<Int, Int> {
		var constants:Map<Int, Int> = [];
		for (row in body.rows())
			switch body.opcode(row) {
				case IrOpcode.ConstInt:
					constants.set(body.output(row), body.aux(row));
				case IrOpcode.ConstBool:
					constants.set(body.output(row), body.aux(row) != 0 ? 1 : 0);
				default:
			}
		return constants;
	}

	/** The specialized native the call `row` of `body` goes to, or null when it keeps its own. */
	function specialized(body:IrBody, row:Int, constants:Map<Int, Int>):Null<String> {
		var native = natives.get(body.symbol(row).name);
		return native == null ? null : specialize(native, body, [
			for (index in 0...body.operandCount(row))
				body.operand(row, index)
		], constants);
	}

	function specialize(native:IrNative, body:IrBody, arguments:Array<IrValueId>,
			constants:Map<Int, Int>):Null<String> {
		if (arguments.length < 3) return null;
		var offset = constants.get(arguments[2]);
		if (offset == null) return null;
		var element = switch body.valueType(arguments[0]) {
			case Array(element): element;
			default: return null;
		};
		switch element {
			case Obj(nameSym), Nullable(Obj(nameSym)): var name = nameSym.name();
				var object = objects.get(name);
				if (object == null || !object.isValue) return null;
			case Enum(nameSym), Nullable(Enum(nameSym)): var name = nameSym.name();
				if (compiler.ir.passes.enums.IrInlineEnumStorage.resolve(enums, objects, name) == null) return null;
			case Nullable(I32 | I64 | F32 | F64 | Bool):
			default: return null;
		}
		var key = std.encoding.Base64.encode(compiler.ir.codec.IrTypeCodec.encode(element)), layout = layouts.get(key);
		if (layout == null) {
			layout = new IrValueArrayLayout(objects, element, 32, WasmGc, enums);
			layouts.set(key, layout);
		}
		var symbol = native.symbol,
			clear = symbol == "__value_array_clear_scalar",
			write = clear || symbol.startsWith("__value_array_write_"),
			suffix = clear
				? "clear" : symbol.removePrefix(write ? "__value_array_write_" : "__value_array_read_"),
			integer = suffix == "i32" || suffix == "i64",
			variableWidth = integer || suffix == "ptr" || suffix == "type" || clear;
		var width = suffix == "bool" ? 8 : suffix == "f32" || suffix == "callback" ? 32 : 64, signed = false;
		if (variableWidth) {
			if (arguments.length < 4) return null;
			var value = constants.get(arguments[3]);
			if (value == null) return null;
			width = value;
		}
		if (!write && integer) {
			if (arguments.length < 5) return null;
			var value = constants.get(arguments[4]);
			if (value == null) return null;
			signed = value != 0;
		}
		var shape = layout.lanes;
		// Untyped native accesses retain their runtime validation, including deliberately invalid operands.
		if (offset < 0 || (offset & 7) != 0 || (width != 8 && width != 16 && width != 32 && width != 64)
			|| width > shape.scalarWordBits || offset * 1.0 + width > shape.scalarStrideBits
			|| (suffix == "i32" && width > 32) || ((suffix == "ptr" || suffix == "type") && width != 32)) return null;
		var specialized =
			'$$value-array:scalar:$symbol:${shape.scalarWordBits}:${shape.scalarStrideBits}:$offset:$width:$signed:${layout.hasValidity}';
		var offsetBits:Int = offset;
		if (!accesses.exists(specialized)) {
			accesses.set(specialized, {
				wordBits: shape.scalarWordBits,
				strideBits: shape.scalarStrideBits,
				offsetBits: offsetBits,
				widthBits: width,
				signed: signed,
				hasValidity: layout.hasValidity
			});
			var types = native.arguments.slice(0, 2);
			if (write && !clear) types.push(native.arguments[native.arguments.length - 1]);
			added.push({
				name: specialized,
				library: native.library,
				symbol: symbol,
				arguments: types,
				result: native.result
			});
		}
		return specialized;
	}
}
