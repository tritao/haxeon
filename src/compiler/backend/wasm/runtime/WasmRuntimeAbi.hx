package compiler.backend.wasm.runtime;

import compiler.ir.model.Ir.IrProgram;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrOpcode;

/** Semantic operations shared by linear-memory and future Wasm-GC runtimes. */
enum WasmRuntimeOperation {
	AllocateObject;
	GetField;
	SetField;
	AllocateArray;
	MapOperation;
	GetArray;
	SetArray;
	ArraySize;
	IteratorOperation;
	MakeClosure;
	CallClosure;
	MethodDispatch;
	DynamicConversion;
	TypeCheck;
	EnumConstruction;
	EnumAccess;
	StringOperation;
	NativeCall;
	Throw;
	Catch;
	Allocate;
}

class WasmRuntimeAbi {
	public static inline final VERSION:Int = 2;

	public static function operations(program:IrProgram):Array<WasmRuntimeOperation> {
		var seen:Map<String, Bool> = [],
			result:Array<WasmRuntimeOperation> = [];
		for (fn in program.functions) {
			var body = fn.encodedBody();
			for (row in body.rows()) {
				var operation = operationOf(body, row);
				if (operation != null && !seen.exists(Std.string(operation))) {
					seen.set(Std.string(operation), true);
					result.push(operation);
				}
			}
		}
		result.sort((left, right) -> Reflect.compare(Std.string(left), Std.string(right)));
		return result;
	}

	/** The runtime operation row `row` of `body` needs, or null. */
	static function operationOf(body:IrBody, row:Int):Null<WasmRuntimeOperation>
		return switch body.opcode(row) {
			case IrOpcode.NewObject: AllocateObject;
			case IrOpcode.FieldGet: GetField;
			case IrOpcode.FieldSet: SetField;
			case IrOpcode.ArrayGet: GetArray;
			case IrOpcode.ArraySet: SetArray;
			case IrOpcode.ArraySize: ArraySize;
			case IrOpcode.IteratorNew | IrOpcode.IteratorHasNext | IrOpcode.IteratorNext: IteratorOperation;
			case IrOpcode.StaticClosure | IrOpcode.InstanceClosure: MakeClosure;
			case IrOpcode.CallClosure: CallClosure;
			case IrOpcode.MethodCall | IrOpcode.ToVirtual: MethodDispatch;
			case IrOpcode.ToDyn | IrOpcode.SafeCast: DynamicConversion;
			case IrOpcode.TypeValue: TypeCheck;
			case IrOpcode.MakeEnum: EnumConstruction;
			case IrOpcode.EnumIndex | IrOpcode.EnumField: EnumAccess;
			case IrOpcode.ConstString: StringOperation;
			case IrOpcode.CNativeCall: NativeCall;
			case IrOpcode.BeginTry | IrOpcode.EndTry: Catch;
			case IrOpcode.Call: callOperation(body.symbol(row).name);
			default: null;
		};

	static function callOperation(name:String):Null<WasmRuntimeOperation>
		return if (StringTools.startsWith(name, "__array_alloc_")) AllocateArray;
	else if (StringTools.startsWith(name,
		"__array_") || name == "__haxeon_alloc") Allocate;
	else if (StringTools.startsWith(name,
		"__map_")) MapOperation;
	else if (StringTools.startsWith(name, "__string_")) StringOperation;
	else null;
}
