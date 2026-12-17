package compiler.ir;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;

/** Rules about IR types that more than one stage needs. */
class IrTypeTools {
	/** Pre-interned well-known native/runtime abstract symbols. */
	public static final NATIVE_CALLBACK:SymbolId = SymbolTable.intern("native_callback");
	public static final NATIVE_POINTER:SymbolId = SymbolTable.intern("native_pointer");
	public static final REALTIME_BYTES:SymbolId = SymbolTable.intern("realtime_bytes");
	public static final REALTIME_ITERATOR:SymbolId = SymbolTable.intern("realtime_iterator");

	/** The nominal class of a verified value initializer. */
	public static function valueObjectName(type:IrType):String
		return switch type {
			case Obj(symbol): symbol.name();
			default: throw new InternalError('Value initializer requires an object type');
		};
	/** Whether values currently use a boxed dynamic representation: `Dyn` or a nullable. */
	/**
	 * The type a value of `type` has at run time: a structure is any object, held as a dynamic value is (decision 2 of
	 * docs/design/STRUCTURE_VALUES.md), so it and every type built of it are the types built of `Dyn` at run time, as on HashLink,
	 * where a structure is `dyn`: an array of structures has dynamic storage, as the runtime type ids, array storage checks and the
	 * interpreter see it. A shared reference is a `Dyn` at run time too: an array of them has dynamic storage, as an
	 * `Array<Dynamic>` the class made for itself would.
	 */
	public static function runtimeType(type:IrType):IrType
		return switch type {
			case Structure(_), SharedRef: Dyn;
			case Nullable(inner): Nullable(runtimeType(inner));
			case Array(inner): Array(runtimeType(inner));
			case Iterator(inner): Iterator(runtimeType(inner));
			case Function(arguments, result): Function([for (argument in arguments) runtimeType(argument)],
				runtimeType(result));
			default: type;
		};

	/** A closed anonymous record keeps typed array storage (ADR 0040). An open structure
	 * can view those records without changing the array's element type or its write checks. */
	public static function isRecordStorage(element:IrType):Bool
		return switch element {
			case Obj(symbol): compiler.semantic.SemanticSignature.isAnonymousName(symbol.name());
			default: false;
		};

	/** Whether values of `type` are held as a Dynamic is: `Dyn`, a nullable or a shared reference. */
	public static function isDynamic(type:IrType):Bool
		return switch type {
			case Dyn, Nullable(_), SharedRef: true;
			default: false;
		};

	/**
	 * Whether an array of `type` may be a view of an array of another element type: its elements are Dynamic or nullable. An
	 * array of shared references holds references whatever its storage's element type, so it is none: only a target whose
	 * storage is typed by its reference element dispatches on it (`TargetProfile.uniformReferenceStorage`). Only a store into one
	 * of those records that it writes its function's own new storage (`IrBody.OWN_STORAGE`).
	 */
	public static function mayViewOtherStorage(type:IrType):Bool
		return switch type {
			case Array(Dyn | Nullable(_) | Structure(_)): true;
			default: false;
		};

	/** The value a `Nullable` holds, or null for any other type. */
	public static function nullableElement(type:IrType):Null<IrType>
		return switch type {
			case Nullable(element): element;
			default: null;
		};

	/**
	 * The type a value of `type` is held in: a storage type's compute type (`I64` for `U64`, `I32` for the other integer
	 * storage types), any other type itself.
	 */
	public static function valueType(type:IrType):IrType
		return switch type {
			case I8, U8, I16, U16, U32: I32;
			case U64: I64;
			case Nullable(inner) if (isIntegerStorage(inner)): Nullable(valueType(inner));
			default: type;
		};

	/** Whether `type` is an integer storage type or a `Null` of one: a declaration's type, never a value's. */
	public static function declaresWidth(type:IrType):Bool
		return switch type {
			case Nullable(inner): isIntegerStorage(inner);
			default: isIntegerStorage(type);
		};

	/** Whether `type` is an integer storage type, which only an array's element is. */
	public static function isIntegerStorage(type:IrType):Bool
		return switch type {
			case I8, U8, I16, U16, U32, U64: true;
			default: false;
		};

	/** The bytes an integer storage type keeps, and whether a read sign-extends it. */
	public static function storageBytes(type:IrType):Int
		return switch type {
			case I8, U8: 1;
			case I16, U16: 2;
			case U32: 4;
			case U64: 8;
			default: throw new InternalError('$type is not an integer storage type');
		};

	/** The integer storage type of `bytes` bytes and the given sign, or null when an Int or Int64 is that storage. */
	public static function integerStorage(bytes:Int, signed:Bool):Null<IrType>
		return switch [bytes, signed] {
			case [1, true]: I8;
			case [1, false]: U8;
			case [2, true]: I16;
			case [2, false]: U16;
			case [4, false]: U32;
			case [8, false]: U64;
			default: null;
		};

	public static function storageSigned(type:IrType):Bool
		return switch type {
			case I8, I16: true;
			default: false;
		};

	/**
	 * The type with every `Nullable` and `SharedRef` replaced by `Dyn`, which is what backends without a representation of their
	 * own for them use.
	 */
	public static function erase(type:IrType):IrType
		return switch type {
			case Nullable(_), SharedRef: Dyn;
			case Array(element): changed(type, Array(erase(element)), element);
			case Iterator(element): changed(type, Iterator(erase(element)), element);
			case Function(arguments, result):
				var erasedArguments = [for (argument in arguments) erase(argument)],
					erasedResult = erase(result);
				var same = IrTypeIdentity.same(erasedResult, result);
				for (index in 0...arguments.length)
					if (!IrTypeIdentity.same(erasedArguments[index], arguments[index]))
						same = false;
				same ? type : Function(erasedArguments, erasedResult);
			default: type;
		};

	/** Whether `erase` changes the type: it mentions `Nullable` or `SharedRef` anywhere. */
	public static function erases(type:IrType):Bool
		return switch type {
			case Nullable(_), SharedRef: true;
			case Array(element), Iterator(element): erases(element);
			case Function(arguments, result):
				var found = erases(result);
				for (argument in arguments)
					if (erases(argument))
						found = true;
				found;
			default: false;
		};

	/**
	 * Whether a value of type `actual` may stand where `expected` is required without an operation. Equal types may, and a
	 * nullable or a shared reference may stand where a `Dyn` is required. The reverse needs a `SafeCast`, which also converts a
	 * box of another kind, so that a value typed as `Null<Int>` really is an Int box (or null).
	 */
	public static function compatible(expected:IrType, actual:IrType):Bool
		return IrTypeIdentity.same(expected, actual) || expected.match(Dyn) && actual.match(Nullable(_) | SharedRef);

	static function changed(original:IrType, replacement:IrType, element:IrType):IrType
		return IrTypeIdentity.same(erase(element), element) ? original : replacement;

	/**
	 * Whether every value of the number type `from` is one of `to` (ADR 0024 decision 2): an integer type holds each integer type
	 * whose range it covers, Float each integer an Int holds and Float32, and Float32 only itself. As the HashLink
	 * runtime's `realtime_number_widens`; a box's type test passes every type its own widens to (ADR 0024 decision 5).
	 */
	public static function widens(from:IrType, to:IrType):Bool {
		var source = numberRange(from), target = numberRange(to);
		if (target != null)
			return source != null && (target.signed ? source.bits < target.bits
				|| (source.signed && source.bits == target.bits) : !source.signed && source.bits <= target.bits);
		return switch to {
			case F64: from.match(F64 | F32) || (source != null && widens(from, I32));
			case F32: from.match(F32);
			default: false;
		};
	}

	static function numberRange(type:IrType):Null<{bits:Int, signed:Bool}>
		return switch type {
			case I8: {bits: 8, signed: true};
			case U8: {bits: 8, signed: false};
			case I16: {bits: 16, signed: true};
			case U16: {bits: 16, signed: false};
			case I32: {bits: 32, signed: true};
			case U32: {bits: 32, signed: false};
			case I64: {bits: 64, signed: true};
			case U64: {bits: 64, signed: false};
			default: null;
		};
}
