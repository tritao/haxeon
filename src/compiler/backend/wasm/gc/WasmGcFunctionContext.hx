package compiler.backend.wasm.gc;

import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrBody;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.ir.model.Ir.IrType;

/** State whose lifetime is limited to one native Wasm GC function lowering. */
class WasmGcFunctionContext {
	public final gc:WasmGcContext;
	// Generated runtime helpers can have a lowering context without a source body.
	public final body:Null<IrBody>;
	public final exceptionTag:Null<Int>;
	public final allocateLocal:WasmValueType->Int;

	public final arrayReferenceLocals:Map<String, Int> = [];
	public var requiredArrayLengthLocal:Null<Int>;
	public var arrayCapacityLocal:Null<Int>;
	public final functionStringConstants:Map<Int, String> = [];
	public final functionTypeConstants:Map<Int, IrType> = [];
	public final scalarResults:Map<Int, Array<Int>> = [];
	public final scalarLocals:compiler.backend.wasm.WasmScalarLocals;

	public function new(gc:WasmGcContext, body:Null<IrBody>, exceptionTag:Null<Int>,
			@:escaping allocateLocal:WasmValueType->Int) {
		this.gc = gc;
		this.body = body;
		this.exceptionTag = exceptionTag;
		this.allocateLocal = allocateLocal;
		scalarLocals = new compiler.backend.wasm.WasmScalarLocals(gc.plan.inlineValueFields ? body : null,
			gc.plan.values.isValue, gc.plan.physicalFields, gc.plan.valueType, allocateLocal);

		if (body != null)
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					switch body.opcode(row) {
						case IrOpcode.ConstString:
							functionStringConstants.set(body.output(row), body.string(row));
						case IrOpcode.TypeValue:
							functionTypeConstants.set(body.output(row), body.typeOperand(row));
						default:
					}
					row = body.nextRow(row);
				}
			}
	}
}
