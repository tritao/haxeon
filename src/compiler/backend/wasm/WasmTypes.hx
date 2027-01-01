package compiler.backend.wasm;

/** Value types supported by the self-hosted Wasm model. */
enum WasmValueType {
	I32;
	I64;
	F32;
	F64;
	Ref(type:WasmRefType);
}

/** A typed WebAssembly reference. */
typedef WasmRefType = {
	final nullable:Bool;
	final heap:WasmHeapType;
}

/** Abstract or module-defined heap type used by a reference. */
enum WasmHeapType {
	Any;
	Eq;
	I31;
	Struct;
	Array;
	Func;
	Extern;
	None;
	NoExtern;
	NoFunc;
	Exn;
	NoExn;
	Type(index:Int);
}

/** Storage used by a struct field or GC array element. */
enum WasmStorageType {
	Value(type:WasmValueType);
	I8;
	I16;
}

typedef WasmFieldType = {
	final type:WasmStorageType;
	final mutable:Bool;
}

enum WasmCompositeType {
	Func(type:WasmFunctionType);
	Struct(fields:Array<WasmFieldType>);
	Array(field:WasmFieldType);
}

/** A subtype declaration. Final types with no declared supertypes use the compact composite encoding. */
typedef WasmSubtype = {
	final finalType:Bool;
	final supertypes:Array<Int>;
	final composite:WasmCompositeType;
}

/** A type-section entry is either one subtype or an explicitly recursive group. */
enum WasmTypeGroup {
	Single(type:WasmSubtype);
	RecGroup(types:Array<WasmSubtype>);
}

typedef WasmFunctionType = {
	final parameters:Array<WasmValueType>;
	final results:Array<WasmValueType>;
}

/** Exception-table clauses branch to a surrounding label when their tag matches. */
enum WasmCatchClause {
	Tag(tag:Int, label:Int);
	CatchAll(label:Int);
}

/** Small, target-level instruction vocabulary. It deliberately knows no Haxeon IR. */
enum WasmInstruction {
	Unreachable;
	Nop;
	Block(result:Null<WasmValueType>);
	Loop(result:Null<WasmValueType>);
	Try(result:Null<WasmValueType>);
	TryTable(result:Null<WasmValueType>, catches:Array<WasmCatchClause>);
	If(result:Null<WasmValueType>);
	Else;
	Catch(tag:Int);
	End;
	Br(depth:Int);
	BrIf(depth:Int);
	BrTable(targets:Array<Int>, defaultDepth:Int);
	Return;
	Throw(tag:Int);
	Call(functionIndex:Int);
	CallIndirect(typeIndex:Int);
	MemoryCopy;
	MemoryInit(dataIndex:Int);
	DataDrop(dataIndex:Int);
	MemoryFill;
	MemorySize;
	MemoryGrow;
	Drop;
	LocalGet(index:Int);
	LocalSet(index:Int);
	LocalTee(index:Int);
	GlobalGet(index:Int);
	GlobalSet(index:Int);
	I32Load(offset:Int);
	I32Load8S(offset:Int);
	I32Load8U(offset:Int);
	I32Load16S(offset:Int);
	I32Load16U(offset:Int);
	I32Store(offset:Int);
	I32Store8(offset:Int);
	I32Store16(offset:Int);
	I64Load(offset:Int);
	I64Store(offset:Int);
	/**
	 * An `i32.store` or `i64.store` of a value that is never a heap reference, encoded as the plain store. The linear
	 * backend's write barrier dirties no card for one (WasmLinearWriteBarrier).
	 */
	I32ScalarStore(offset:Int);
	I64ScalarStore(offset:Int);
	F32Load(offset:Int);
	F32Store(offset:Int);
	F64Load(offset:Int);
	F64Store(offset:Int);
	I32Const(value:Int);
	I64Const(value:Int64);
	/** A Float32 constant: `value` rounded to 32 bits, as it is stored. */
	F32Const(value:Float);
	F64Const(value:Float);
	I32Add;
	I32Sub;
	I32Mul;
	I32DivS;
	I32RemS;
	I32DivU;
	I32RemU;
	I32And;
	I32Xor;
	I32Or;
	I32Shl;
	I32ShrS;
	I32ShrU;
	I32Eqz;
	I32Eq;
	I32LtS;
	I32LeS;
	I32LtU;
	I32LeU;
	I64Add;
	I64Sub;
	I64Mul;
	I64DivS;
	I64RemS;
	I64DivU;
	I64RemU;
	I64And;
	I64Xor;
	I64Or;
	I64Shl;
	I64ShrS;
	I64ShrU;
	I64Eqz;
	I64Eq;
	I64LtS;
	I64LtU;
	I64LeS;
	I64LeU;
	F32Abs;
	F32Ceil;
	F32Floor;
	F32Trunc;
	F32Nearest;
	F32Sqrt;
	F32Add;
	F32Sub;
	F32Mul;
	F32Div;
	F64Add;
	F64Sub;
	F64Mul;
	F64Div;
	F64Ceil;
	F64Floor;
	F64Trunc;
	F64Nearest;
	F64Sqrt;
	F64Abs;
	F64Min;
	F64Max;
	F32Eq;
	F32Lt;
	F32Le;
	F64Eq;
	F64Lt;
	F64Le;
	F64ConvertI32S;
	F64ConvertI64S;
	F64ConvertI32U;
	F64ConvertI64U;
	I64ExtendI32S;
	I64ExtendI32U;
	F64PromoteF32;
	F32DemoteF64;
	I32WrapI64;

	/** Signed truncation with the x86-64 integer-indefinite result. */
	I32FromF64;
	I64FromF64;

	I32ReinterpretF32;
	F32ReinterpretI32;
	I64ReinterpretF64;
	F64ReinterpretI64;
	Select;
	SelectTyped(type:WasmValueType);
	RefNull(heapType:WasmHeapType);
	RefIsNull;
	RefEq;
	RefTest(type:WasmRefType);
	RefCast(type:WasmRefType);
	StructNew(typeIndex:Int);
	StructNewDefault(typeIndex:Int);
	StructGet(typeIndex:Int, fieldIndex:Int);
	StructGetSigned(typeIndex:Int, fieldIndex:Int);
	StructGetUnsigned(typeIndex:Int, fieldIndex:Int);
	StructSet(typeIndex:Int, fieldIndex:Int);
	ArrayNew(typeIndex:Int);
	ArrayNewDefault(typeIndex:Int);

	/** Create an array of numeric elements from a byte range of a passive data segment. */
	ArrayNewData(typeIndex:Int, dataIndex:Int);

	ArrayGet(typeIndex:Int);
	ArrayGetSigned(typeIndex:Int);
	ArrayGetUnsigned(typeIndex:Int);
	ArraySet(typeIndex:Int);
	ArrayLen;
	ArrayFill(typeIndex:Int);
	ArrayCopy(destinationTypeIndex:Int, sourceTypeIndex:Int);
}

/** Exact equality of value and heap types, which carry payloads and so are compared structurally. */
class WasmTypeEquality {
	public static function valueTypes(left:WasmValueType, right:WasmValueType):Bool
		return switch [left, right] {
			case [I32, I32], [I64, I64], [F32, F32], [F64, F64]: true;
			case [Ref(leftType), Ref(rightType)]: leftType.nullable == rightType.nullable
				&& heapTypes(leftType.heap, rightType.heap);
			default: false;
		};

	public static function heapTypes(left:WasmHeapType, right:WasmHeapType):Bool
		return switch [left, right] {
			case [Any, Any], [Eq, Eq], [I31, I31], [Struct, Struct], [Array, Array], [Func, Func], [Extern, Extern],
				[None, None], [NoExtern, NoExtern], [NoFunc, NoFunc], [Exn, Exn], [NoExn, NoExn]:
				true;
			case [Type(leftIndex), Type(rightIndex)]: leftIndex == rightIndex;
			default: false;
		};
}
