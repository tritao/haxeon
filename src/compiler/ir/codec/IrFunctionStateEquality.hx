package compiler.ir.codec;

import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrFunction.IrValueArraySlotOperation;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeIds;
import compiler.ir.IrValueId;
import compiler.ir.IrVerifier;

/**
 * Conservative, allocation-light equality of all state encoded by IrBodyCodec, positions included: they count from their
 * declarations (`IrPosition`), so a function only moved in its file is the same. It reads rows, never decoding a body.
 */
class IrFunctionStateEquality {
	public static function same(left:IrFunction, right:IrFunction):Bool
		return left == right
			|| (left.matchesDecodedHeader(right) && compareBodies(left.encodedBody(), right.encodedBody()));

	/** `same` on two bodies. */
	public static inline function sameBodies(left:IrBody, right:IrBody):Bool
		return compareBodies(left, right);

	static function compareBodies(left:IrBody, right:IrBody):Bool {
		if (left == right)
			return true;
		if (left.name != right.name
			|| !sameKind(left.kind, right.kind)
			|| left.inlineHint != right.inlineHint
			|| left.retention != right.retention
			|| left.nonNullMask != right.nonNullMask
			|| left.result != right.result
			|| left.argumentCount() != right.argumentCount()
			|| left.blockCount() != right.blockCount()
			|| left.bindingCount() != right.bindingCount())
			return false;
		for (i in 0...left.argumentCount())
			if (!bodyValue(left, left.argument(i), right, right.argument(i)))
				return false;
		for (i in 0...left.bindingCount())
			if (left.bindingIdentity(i) != right.bindingIdentity(i)
				|| left.bindingName(i) != right.bindingName(i)
				|| left.bindingAnchor(i) != right.bindingAnchor(i)
				|| left.bindingScopeStart(i) != right.bindingScopeStart(i)
				|| left.bindingScopeEnd(i) != right.bindingScopeEnd(i)
				|| !bodyValue(left, left.bindingValue(i), right, right.bindingValue(i)))
				return false;
		for (block in 0...left.blockCount()) {
			if (left.blockId(block) != right.blockId(block))
				return false;
			var x = left.firstRow(block), y = right.firstRow(block);
			while (x >= 0 || y >= 0) {
				if (x < 0 || y < 0 || !sameRow(left, x, right, y))
					return false;
				x = left.nextRow(x);
				y = right.nextRow(y);
			}
		}
		return true;
	}

	/** Two bodies' types are ids of one table (`IrTypeIds`), so equal types are equal ids. */
	static function bodyValue(left:IrBody, a:IrValueId, right:IrBody, b:IrValueId):Bool
		return (a:Int) == (b:Int) && left.valueName(a) == right.valueName(b)
			&& left.valueTypeId(a) == right.valueTypeId(b);

	/** Whether row `x` of `left` and row `y` of `right` are the same instruction or terminator, from the same place. */
	static function sameRow(left:IrBody, x:Int, right:IrBody, y:Int):Bool {
		var opcode = left.opcode(x);
		if (opcode != right.opcode(y) || left.position(x) != right.position(y))
			return false;
		var a = left.output(x), b = right.output(y);
		if (a.exists() != b.exists() || a.exists() && !bodyValue(left, a, right, b))
			return false;
		var count = left.operandCount(x);
		if (count != right.operandCount(y))
			return false;
		for (index in 0...count)
			if (!bodyValue(left, left.operand(x, index), right, right.operand(y, index)))
				return false;
		var ints = switch opcode {
			case IrOpcode.ConstFloat: return sameFloat(left.float(x), right.float(y));
			case IrOpcode.ConstString: return left.string(x) == right.string(y);
			case IrOpcode.Phi: count;
			case IrOpcode.StaticDataAddress: 1 + left.auxInt(x, 0);
			case IrOpcode.BeginTry: 3;
			case IrOpcode.ConstInt64: 2;
			case IrOpcode.EndTry, IrOpcode.MakeEnum, IrOpcode.EnumField, IrOpcode.Branch, IrOpcode.StructureGet,
				IrOpcode.StructureSet: 2;
			case IrOpcode.Switch: 2 + left.auxInt(x, 1);
			// A type operand (`typeOperand`) is a type id, so it is compared here too.
			default: return left.aux(x) == right.aux(y);
		};
		for (index in 0...ints)
			if (left.auxInt(x, index) != right.auxInt(y, index))
				return false;
		return true;
	}

	/** Where two functions first differ, as `same` compares them, or null when they are the same; for error messages. */
	public static function difference(left:IrFunction, right:IrFunction):Null<String> {
		if (same(left, right))
			return null;
		var a = left.encodedBody(), b = right.encodedBody();
		if (a.name != b.name)
			return 'name ${a.name} / ${b.name}';
		if (!sameKind(a.kind, b.kind))
			return 'kind ${a.kind} / ${b.kind}';
		if (a.inlineHint != b.inlineHint || a.retention != b.retention || a.nonNullMask != b.nonNullMask)
			return "inline hint, retention or nonNullMask";
		if (a.result != b.result)
			return 'result ${IrTypeIds.type(a.result)} / ${IrTypeIds.type(b.result)}';
		if (a.argumentCount() != b.argumentCount())
			return 'argument count ${a.argumentCount()} / ${b.argumentCount()}';
		for (i in 0...a.argumentCount())
			if (!bodyValue(a, a.argument(i), b, b.argument(i)))
				return 'argument $i: ${describe(a, a.argument(i))} / ${describe(b, b.argument(i))}';
		if (a.bindingCount() != b.bindingCount())
			return 'debug binding count ${a.bindingCount()} / ${b.bindingCount()}';
		for (i in 0...a.bindingCount())
			if (a.bindingIdentity(i) != b.bindingIdentity(i) || a.bindingName(i) != b.bindingName(i)
				|| a.bindingAnchor(i) != b.bindingAnchor(i) || a.bindingScopeStart(i) != b.bindingScopeStart(i)
				|| a.bindingScopeEnd(i) != b.bindingScopeEnd(i)
				|| !bodyValue(a, a.bindingValue(i), b, b.bindingValue(i)))
				return 'debug binding $i: ${a.bindingName(i)} ${describe(a, a.bindingValue(i))} / ${b.bindingName(i)} ${describe(b, b.bindingValue(i))}';
		if (a.blockCount() != b.blockCount())
			return 'block count ${a.blockCount()} / ${b.blockCount()}';
		for (block in 0...a.blockCount()) {
			var id = a.blockId(block);
			if (id != b.blockId(block))
				return 'block $block id $id / ${b.blockId(block)}';
			var x = a.firstRow(block), y = b.firstRow(block), index = 0;
			while (x >= 0 || y >= 0) {
				if (x < 0 || y < 0)
					return 'block $id row count';
				if (a.opcode(x) != b.opcode(y))
					return 'block $id row $index: ${a.opcode(x).name()} / ${b.opcode(y).name()}';
				if (a.position(x) != b.position(y))
					return 'block $id row $index provenance';
				if (!sameRow(a, x, b, y))
					return 'block $id row $index (${a.opcode(x).name()}): values or auxiliary fields';
				x = a.nextRow(x);
				y = b.nextRow(y);
				index++;
			}
		}
		return "unlocated";
	}

	static function describe(body:IrBody, value:IrValueId):String
		return 'value $value "${body.valueName(value)}" ${body.valueType(value)}';

	public static function sameKind(a:compiler.ir.IrFunction.IrFunctionKind,
			b:compiler.ir.IrFunction.IrFunctionKind):Bool
		return switch [a, b] {
			case [Ordinary, Ordinary]: true;
			case [GenericSpecialization(aGeneric), GenericSpecialization(bGeneric)]: aGeneric == bGeneric;
			case [SourceLambda, SourceLambda]: true;
			case [IterationAdapter, IterationAdapter]: true;
			case [DefaultArgumentsEntry, DefaultArgumentsEntry]: true;
			case [GeneratedHelper, GeneratedHelper]: true;
			case [Provider(aSubject, aOperation), Provider(bSubject, bOperation)]:
				aOperation == bOperation && IrTypeIdentity.same(aSubject, bSubject);
			case [OptionalScalar(aOriginal, aDeclaration), OptionalScalar(bOriginal, bDeclaration)],
				[ScalarArguments(aOriginal, aDeclaration), ScalarArguments(bOriginal, bDeclaration)]:
				aOriginal == bOriginal && sameKind(aDeclaration, bDeclaration);
			case [FreshArguments(aOriginal), FreshArguments(bOriginal)]: aOriginal == bOriginal;
			case [NullableScalarArguments(a), NullableScalarArguments(b)]: a == b;
			case [EnumEquality(aReflective), EnumEquality(bReflective)]: aReflective == bReflective;
			case [EnumDynamicUnbox(a), EnumDynamicUnbox(b)]: IrVerifier.sameType(a, b);
			case [EnumTagAdapter(a, ab), EnumTagAdapter(b, bb)]: ab == bb && IrVerifier.sameType(a, b);
			case [
				ValueArraySlot(aNamespace, aElement, aOperation),
				ValueArraySlot(bNamespace, bElement, bOperation)
			]: aNamespace == bNamespace && IrVerifier.sameType(aElement, bElement)
				&& sameSlotOperation(aOperation, bOperation);
			case [WasmClosureRestore, WasmClosureRestore]: true;
			case [ClosureAdapter(aSource, aTarget), ClosureAdapter(bSource, bTarget)]: IrVerifier.sameType(aSource,
				bSource) && IrVerifier.sameType(aTarget, bTarget);
			case [ClosureCast(aTarget), ClosureCast(bTarget)]: IrVerifier.sameType(aTarget, bTarget);
			case [ClosureVarargs(aTarget), ClosureVarargs(bTarget)]: IrVerifier.sameType(aTarget, bTarget);
			case [ScalarClosure(aType, aRole), ScalarClosure(bType, bRole)]: aRole == bRole
				&& IrVerifier.sameType(aType, bType);
			case [ValueLaneRuntime(aRole), ValueLaneRuntime(bRole)]: aRole == bRole;
			case [EnumDynamicBox(a, aView), EnumDynamicBox(b, bView)]: aView == bView && IrVerifier.sameType(a, b);
			case [EnumDynamicTest(a, aExact), EnumDynamicTest(b, bExact)]: aExact == bExact
				&& IrVerifier.sameType(a, b);
			case [EnumDynamicEquality(a), EnumDynamicEquality(b)]: a == b;
			case [InlineEnumCase(a, aRole), InlineEnumCase(b, bRole)]: IrFunction.inlineEnumCaseDetail(aRole)
				== IrFunction.inlineEnumCaseDetail(bRole) && IrVerifier.sameType(a, b);
			case [OptionalField(a, aField, aPath, aRole), OptionalField(b, bField, bPath, bRole)]:
				IrFunction.optionalFieldDetail(aField, aPath, aRole) == IrFunction.optionalFieldDetail(bField, bPath,
					bRole)
					&& IrVerifier.sameType(a, b);
			case [NullableScalar(a, aRole), NullableScalar(b, bRole)]: IrFunction.nullableScalarDetail(aRole)
				== IrFunction.nullableScalarDetail(bRole) && IrVerifier.sameType(a, b);
			default: false;
		};

	static function sameSlotPath(a:Array<String>, b:Array<String>):Bool {
		if (a.length != b.length)
			return false;
		for (i in 0...a.length)
			if (a[i] != b[i])
				return false;
		return true;
	}

	static function sameSlotOperation(a:IrValueArraySlotOperation, b:IrValueArraySlotOperation):Bool
		return switch [a, b] {
			case [Read(ai, ap, ac), Read(bi, bp, bc)],
				[Write(ai, ap, ac), Write(bi, bp, bc)]: ai == bi && ac == bc && sameSlotPath(ap, bp);
			case [Check(ap, ai), Check(bp, bi)]: ai == bi && sameSlotPath(ap, bp);
			case [OptionalWrite(ap, at), OptionalWrite(bp, bt)]: sameSlotPath(ap, bp) && IrVerifier.sameType(at, bt);
			case [RequireScalar(at), RequireScalar(bt)]: IrVerifier.sameType(at, bt);
			default: false;
		};

	static function sameFloat(a:Float, b:Float):Bool {
		// IEEE equality equates -0 with +0 and cannot distinguish NaN payloads; the state codec preserves their bits.
		#if haxeon
		return runtime.FloatBits.toInt64(a) == runtime.FloatBits.toInt64(b);
		#else
		var x = haxe.io.FPHelper.doubleToI64(a),
			y = haxe.io.FPHelper.doubleToI64(b);
		return x.high == y.high && x.low == y.low;
		#end
	}
}
