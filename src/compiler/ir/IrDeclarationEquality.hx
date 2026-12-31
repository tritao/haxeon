package compiler.ir;

import compiler.ir.Ir;

/**
 * Whether two declarations of one name read the same, part by part: what a memo that recorded a declaration as an answer
 * (verification's and lowering's facts, `IrVerifyAnswers`, `HlLoweringView`) and the pipeline's root (`PipelineSnapshot`)
 * compare it by: the parts the canonical encoding writes (`CanonicalIrCodec.encodeTables`). A declaration is never changed once
 * made, and the stages make new ones every build, so the same object is the fast case and the parts decide the rest.
 */
class IrDeclarationEquality {
	/** Every part of an `IrObject`. */
	public static function sameObject(a:IrObject, b:IrObject):Bool {
		if (a == b)
			return true;
		if (a.name != b.name || a.isValue != b.isValue || a.base != b.base
			|| !IrObjectTools.sameRole(a, b)
			|| !sameNativeLayout(a.nativeLayout, b.nativeLayout) || !sameNames(a.interfaces, b.interfaces)
			|| !IrObjectTools.sameOptionalFields(a.optionalFields, b.optionalFields)
			|| a.fields.length != b.fields.length || a.methods.length != b.methods.length)
			return false;
		for (index in 0...a.fields.length)
			if (!sameField(a.fields[index], b.fields[index]))
				return false;
		for (index in 0...a.methods.length) {
			var left = a.methods[index], right = b.methods[index];
			if (left.name != right.name || left.functionName != right.functionName)
				return false;
		}
		return true;
	}

	/** Every part of an object's field. */
	public static function sameField(left:compiler.ir.Ir.IrObjectField, right:compiler.ir.Ir.IrObjectField):Bool
		return left.name == right.name && IrTypeIdentity.same(left.type, right.type)
			&& (left.nonNull == true) == (right.nonNull == true)
			&& sameFieldLayout(left.nativeLayout, right.nativeLayout);

	/** Every part of an `IrInterface`. */
	public static function sameInterface(a:IrInterface, b:IrInterface):Bool {
		if (a == b)
			return true;
		if (a.name != b.name || !sameNames(a.bases, b.bases) || a.methods.length != b.methods.length)
			return false;
		for (index in 0...a.methods.length) {
			var left = a.methods[index], right = b.methods[index];
			if (left.name != right.name || !sameTypes(left.arguments, right.arguments)
				|| !IrTypeIdentity.same(left.result, right.result))
				return false;
		}
		return true;
	}

	/** Every part of an `IrEnum`. */
	public static function sameEnum(a:IrEnum, b:IrEnum):Bool {
		if (a == b)
			return true;
		if (a.name != b.name || (a.isRecursive == true) != (b.isRecursive == true) || a.inlineStorage != b.inlineStorage
			|| a.declaration != b.declaration || a.cases.length != b.cases.length)
			return false;
		for (index in 0...a.cases.length) {
			var left = a.cases[index], right = b.cases[index];
			if (left.name != right.name || !sameTypes(left.params, right.params))
				return false;
		}
		return true;
	}

	/** Every part of an `IrNative`. */
	public static function sameNative(a:IrNative, b:IrNative):Bool {
		if (a == b)
			return true;
		if (a.name != b.name || a.library != b.library || a.symbol != b.symbol || !sameTypes(a.arguments, b.arguments)
			|| !IrTypeIdentity.same(a.result, b.result))
			return false;
		var left = a.generatedFunctionDependencies ?? [], right = b.generatedFunctionDependencies ?? [];
		return sameNames(left, right);
	}

	/** Every part of an `IrCNative`. */
	public static function sameCNative(a:IrCNative, b:IrCNative):Bool {
		if (a == b)
			return true;
		if (a.name != b.name || a.library != b.library || a.symbol != b.symbol || a.signature != b.signature
			|| a.pointerOwnership != b.pointerOwnership || a.pointerRelease != b.pointerRelease
			|| a.pointerLength != b.pointerLength || a.pointerNullable != b.pointerNullable || a.blocking != b.blocking
			|| (a.pointerSize ?? 0) != (b.pointerSize ?? 0) || !sameFixedLayout(a.fixedResult, b.fixedResult)
			|| !sameTypes(a.arguments, b.arguments) || !IrTypeIdentity.same(a.result, b.result)
			|| a.argumentModes.length != b.argumentModes.length)
			return false;
		for (index in 0...a.argumentModes.length)
			if (!sameArgumentMode(a.argumentModes[index], b.argumentModes[index]))
				return false;
		return true;
	}

	/** Every part of an `IrStaticField`. */
	public static function sameStaticField(a:IrStaticField, b:IrStaticField):Bool
		return a == b || (a.name == b.name && (a.nonNull == true) == (b.nonNull == true)
			&& IrTypeIdentity.same(a.type, b.type));

	public static function sameTypes(a:Array<IrType>, b:Array<IrType>):Bool {
		if (a.length != b.length)
			return false;
		for (index in 0...a.length)
			if (!IrTypeIdentity.same(a[index], b[index]))
				return false;
		return true;
	}

	/** Whether two object tables have identical entries in order. */
	public static function sameObjects(a:Array<IrObject>, b:Array<IrObject>):Bool {
		if (a == b)
			return true;
		if (a.length != b.length)
			return false;
		// Most entries are the same object: those cost no call.
		var index = 0, count = a.length;
		while (index < count && a[index] == b[index])
			index++;
		while (index < count) {
			if (a[index] != b[index] && !sameObject(a[index], b[index]))
				return false;
			index++;
		}
		return true;
	}

	/** Whether two interface tables have identical entries in order. */
	public static function sameInterfaces(a:Array<IrInterface>, b:Array<IrInterface>):Bool {
		if (a == b)
			return true;
		if (a.length != b.length)
			return false;
		// Most entries are the same object: those cost no call.
		var index = 0, count = a.length;
		while (index < count && a[index] == b[index])
			index++;
		while (index < count) {
			if (a[index] != b[index] && !sameInterface(a[index], b[index]))
				return false;
			index++;
		}
		return true;
	}

	/** Whether two enum tables have identical entries in order. */
	public static function sameEnums(a:Array<IrEnum>, b:Array<IrEnum>):Bool {
		if (a == b)
			return true;
		if (a.length != b.length)
			return false;
		// Most entries are the same object: those cost no call.
		var index = 0, count = a.length;
		while (index < count && a[index] == b[index])
			index++;
		while (index < count) {
			if (a[index] != b[index] && !sameEnum(a[index], b[index]))
				return false;
			index++;
		}
		return true;
	}

	/** Whether two native tables have identical entries in order. */
	public static function sameNatives(a:Array<IrNative>, b:Array<IrNative>):Bool {
		if (a == b)
			return true;
		if (a.length != b.length)
			return false;
		for (index in 0...a.length)
			if (!sameNative(a[index], b[index]))
				return false;
		return true;
	}

	/** Whether two C native tables have identical entries in order. */
	public static function sameCNatives(a:Array<IrCNative>, b:Array<IrCNative>):Bool {
		if (a == b)
			return true;
		if (a.length != b.length)
			return false;
		for (index in 0...a.length)
			if (!sameCNative(a[index], b[index]))
				return false;
		return true;
	}

	/** Whether two static field tables have identical entries in order. */
	public static function sameStaticFields(a:Array<IrStaticField>, b:Array<IrStaticField>):Bool {
		if (a == b)
			return true;
		if (a.length != b.length)
			return false;
		for (index in 0...a.length)
			if (!sameStaticField(a[index], b[index]))
				return false;
		return true;
	}

	/** Whether two string arrays contain the exact same strings in order. */
	public static function sameStringArrays(a:Null<Array<String>>, b:Null<Array<String>>):Bool {
		if (a == b)
			return true;
		if (a == null || b == null)
			return false;
		return sameNames(a, b);
	}

	/** Whether two boolean name sets contain the exact same mappings. */
	public static function sameNameSet(a:Null<Map<String, Bool>>, b:Null<Map<String, Bool>>):Bool {
		if (a == b)
			return true;
		if (a == null || b == null)
			return false;
		var count = 0;
		for (key => value in a) {
			if (b.get(key) != value)
				return false;
			count++;
		}
		for (_ in b.keys())
			count--;
		return count == 0;
	}

	public static function sameSymbolSet(a:Null<compiler.core.Symbol.SymbolMap<Bool>>,
			b:Null<compiler.core.Symbol.SymbolMap<Bool>>):Bool {
		if (a == b)
			return true;
		if (a == null || b == null)
			return false;
		var count = 0;
		for (key => value in a) {
			if (b.get(key) != value)
				return false;
			count++;
		}
		for (_ in b.keys())
			count--;
		return count == 0;
	}

	static function sameNames(a:Array<String>, b:Array<String>):Bool {
		if (a.length != b.length)
			return false;
		for (index in 0...a.length)
			if (a[index] != b[index])
				return false;
		return true;
	}

	static function sameFixedLayout(a:Null<IrCNativeFixedLayout>, b:Null<IrCNativeFixedLayout>):Bool
		return a == null ? b == null : b != null && a.size == b.size && a.alignment == b.alignment
			&& a.pointerFree == b.pointerFree;

	static function sameArgumentMode(a:IrCNativeArgumentMode, b:IrCNativeArgumentMode):Bool
		return switch [a, b] {
			case [Value, Value], [BytesSize, BytesSize], [Output, Output], [InputOutput, InputOutput]: true;
			case [BytesInput(left), BytesInput(right)], [BytesOutput(left), BytesOutput(right)],
				[BytesInputOutput(left), BytesInputOutput(right)]:
				left == right;
			case [FixedInput(size, alignment, free), FixedInput(otherSize, otherAlignment, otherFree)],
				[FixedValue(size, alignment, free), FixedValue(otherSize, otherAlignment, otherFree)],
				[FixedOutput(size, alignment, free), FixedOutput(otherSize, otherAlignment, otherFree)],
				[FixedInputOutput(size, alignment, free), FixedInputOutput(otherSize, otherAlignment, otherFree)]:
				size == otherSize && alignment == otherAlignment && free == otherFree;
			default: false;
		};

	static function sameNativeLayout(a:Null<IrObjectNativeLayout>, b:Null<IrObjectNativeLayout>):Bool
		return a == null ? b == null : b != null && a.target == b.target && a.size == b.size
			&& a.alignment == b.alignment;

	static function sameFieldLayout(a:Null<IrObjectFieldNativeLayout>, b:Null<IrObjectFieldNativeLayout>):Bool
		return a == null ? b == null : b != null && a.offset == b.offset && a.size == b.size
			&& a.alignment == b.alignment
			&& a.signed == b.signed && a.inlineRecord == b.inlineRecord;
}
