package compiler.runtime;

import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrValueId;
import compiler.ir.passes.values.IrValueLaneRuntime;
import std.text.StringBuilder;

/**
 * Emit the lane policy SSA as native C, without maintaining another implementation of that policy.
 * This deliberately accepts only the instruction subset used by IrValueLaneRuntime; adding a new
 * instruction there requires an explicit, checked native lowering here.
 */
class ValueLaneNativeSource {
	public static function generate(roundSmallCapacity:Bool = true):String {
		var program = IrValueLaneRuntime.program(roundSmallCapacity),
			out = new StringBuilder(),
			names:Map<String, String> = [];
		// The C name of each callee, by what it declares: a policy function its role, a primitive its runtime symbol.
		for (fn in program.functions)
			names.set(fn.name, switch fn.kind {
				case ValueLaneRuntime(role): "hx_lane_" + cName(IrValueLaneRuntime.roleName(role));
				default: throw new InternalError('Unexpected lane runtime function: ${fn.name}');
			});
		for (native in program.natives) {
			var operation = IrValueLaneRuntime.storageOperation(native);
			if (operation == null)
				throw new InternalError('Unexpected lane runtime native: ${native.name}');
			names.set(native.name, "hx_lane_storage_" + cName(IrValueLaneRuntime.storageText(operation)));
		}
		out.append("/* Generated from compiler.ir.passes.values.IrValueLaneRuntime. Do not edit. */\n");
		for (fn in program.functions) out.append(signature(fn, names) + ";\n");
		for (fn in program.functions) emitFunction(out, fn, names);
		return out.toString();
	}

	static function cName(text:String):String
		return text.split("-").join("_");

	/** The C name of `value`, a lane runtime function or primitive, among `names`. */
	static function name(names:Map<String, String>, value:String):String {
		var found = names.get(value);
		if (found == null)
			throw new InternalError('Unexpected lane runtime callee: $value');
		return found;
	}

	static function type(value:IrType):String return switch value {
		case Void: "void";
		case I32: "int32_t";
		case Bool: "bool";
		case Array(Dyn): "varray *";
		case Dyn: "vdynamic *";
		default: throw new InternalError('Unexpected lane runtime type: $value');
	};
	static function variable(value:IrValue):String return 'v${value.id}';
	static function declaration(value:IrValue):String return type(value.type) + " " + variable(value);
	static function signature(fn:IrFunction, names:Map<String, String>):String
		return 'static ${type(fn.result)} ${name(names, fn.name)}('
			+ (fn.arguments.length == 0 ? "void" : [for (arg in fn.arguments) declaration(arg)].join(", ")) + ")";

	static function emitFunction(out:StringBuilder, fn:IrFunction, names:Map<String, String>):Void {
		out.append("\n" + signature(fn, names) + " {\n");
		var body = fn.encodedBody();
		inline function variableOf(value:IrValueId):String
			return 'v$value';
		for (row in body.rows()) {
			var value = body.output(row);
			if (value.exists() && body.valueType(value) != Void) {
				var valueType = type(body.valueType(value));
				out.append('\t$valueType ${variableOf(value)};\n');
				if (body.opcode(row) == IrOpcode.Phi)
					out.append('\t$valueType p$value;\n');
			}
		}
		function edge(from:Int, target:Int):String {
			var reads:Array<String> = [], writes:Array<String> = [], targetBlock = body.blockIndex(target);
			if (targetBlock < 0)
				throw new InternalError('Missing lane runtime block $target');
			var row = body.firstRow(targetBlock);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Phi) {
					var value = body.output(row), input:Null<IrValueId> = null;
					for (index in 0...body.operandCount(row))
						if (body.auxInt(row, index) == from)
							input = body.operand(row, index);
					if (input == null)
						throw new InternalError('Missing lane runtime phi edge $from -> $target');
					reads.push('p$value = ${variableOf(input)};');
					writes.push('${variableOf(value)} = p$value;');
				}
				row = body.nextRow(row);
			}
			return reads.concat(writes).concat(['goto block_$target;']).join(" ");
		}
		out.append('\tgoto block_${body.blockId(0)};\n');
		for (block in 0...body.blockCount()) {
			var id = body.blockId(block), terminator = body.terminatorRow(block), row = body.firstRow(block);
			out.append('block_$id:\n');
			while (row >= 0 && row != terminator) {
				inline function operand(index:Int):String
					return variableOf(body.operand(row, index));
				var value = body.output(row), expression:Null<String> = switch body.opcode(row) {
					case IrOpcode.Phi, IrOpcode.ConstVoid: null;
					case IrOpcode.ConstInt: Std.string(body.aux(row));
					case IrOpcode.ConstBool: body.aux(row) != 0 ? "true" : "false";
					case IrOpcode.ConstNull: "NULL";
					case IrOpcode.Add: '(int32_t)((uint32_t)${operand(0)} + (uint32_t)${operand(1)})';
					case IrOpcode.Sub: '(int32_t)((uint32_t)${operand(0)} - (uint32_t)${operand(1)})';
					case IrOpcode.Mul: '(int32_t)((uint32_t)${operand(0)} * (uint32_t)${operand(1)})';
					case IrOpcode.Div: '${operand(0)} / ${operand(1)}';
					case IrOpcode.Less: '${operand(0)} < ${operand(1)}';
					case IrOpcode.LessEqual: '${operand(0)} <= ${operand(1)}';
					case IrOpcode.Equal: '${operand(0)} == ${operand(1)}';
					case IrOpcode.Call:
						name(names, body.symbol(row).name) + "("
							+ [for (index in 0...body.operandCount(row)) operand(index)].join(", ") + ")";
					default: throw new InternalError('Unsupported lane runtime C instruction: ${body.opcode(row).name()}');
				};
				if (expression != null)
					out.append("\t" + (!value.exists() || body.valueType(value) == Void ?"":variableOf(value) + " = ")
						+ expression + ";\n");
				row = body.nextRow(row);
			}
			if (terminator < 0)
				throw new InternalError('Unterminated lane runtime block $id');
			out.append("\t" + (switch body.opcode(terminator) {
				case IrOpcode.Jump: edge(id, body.aux(terminator));
				case IrOpcode.Branch:
					'if (${variableOf(body.operand(terminator, 0))}) { ${edge(id, body.auxInt(terminator, 0))} } else { ${edge(id, body.auxInt(terminator, 1))} }';
				case IrOpcode.Switch:
					'switch (${variableOf(body.operand(terminator, 0))}) { '
						+ [for (index in 0...body.auxInt(terminator, 1))
						'case $index: { ${edge(id, body.auxInt(terminator, 2 + index))} } ']
						.join("")
						+ 'default: { ${edge(id, body.auxInt(terminator, 0))} } }';
				case IrOpcode.Return:
					var value = body.operand(terminator, 0);
					body.valueType(value) == Void ?"return;":'return ${variableOf(value)};';
				case IrOpcode.Throw: 'hl_throw(${variableOf(body.operand(terminator, 0))}); abort();';
				// After a call that does not return (a lane failure), as the IR verifier requires.
				case IrOpcode.Unreachable: "abort();";
				default: throw new InternalError('Unsupported lane runtime C terminator: ${body.opcode(terminator).name()}');
			}) + "\n");
		}
		out.append("}\n");
	}
}
