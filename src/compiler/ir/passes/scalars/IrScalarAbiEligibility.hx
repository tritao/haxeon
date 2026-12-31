package compiler.ir.passes.scalars;

import compiler.core.Provides.ProviderOperation;
import compiler.ir.IrFunction.IrFunctionKind;
import compiler.ir.IrProviders;
import compiler.ir.passes.arrays.IrValueArrayElements;

/**
 * Which declared kinds of function may use each target's scalar calling convention: the one predicate. A `$`-named function that is not
 * listed is a boundary helper whose signature the ABI must not change; functions not named `$` always take part and callers test that.
 */
class IrScalarAbiEligibility {
	public static function permits(kind:IrFunctionKind, wasm:Bool):Bool
		return switch kind {
			case Ordinary, GenericSpecialization(_), SourceLambda, IterationAdapter, DefaultArgumentsEntry,
				OptionalScalar(_, _),
				ClosureAdapter(_, _), ClosureCast(_), ClosureVarargs(_): true;
			case Provider(_, operation):
				switch IrProviders.base(operation) {
					case ProviderOperation.Equals, ProviderOperation.ReflectEquals, ProviderOperation.Hash,
						ProviderOperation.EnumText,
						ProviderOperation.InlineEnumHelper,
						ProviderOperation.TypedDispatchEntry, ProviderOperation.InterfaceUnbox,
						ProviderOperation.MethodReference,
						ProviderOperation.KeyPath, ProviderOperation.KeyPathLiteral, ProviderOperation.OptionalBox,
						ProviderOperation.OptionalUnbox,
						ProviderOperation.DynamicDispatch, ProviderOperation.OptionalCopy,
						// An interface's or a class's method entry: its arms call the implementations directly, so values cross it
						// by lanes.
						ProviderOperation.InterfaceCall, ProviderOperation.ClassCall,
						// An enum's own method: a direct call takes its receiver's lanes; the table keeps the original.
						ProviderOperation.CustomMethod,
						// A struct's method specialized for an array's element (`IrValueArrayPlaceMethods`): the array and the index are
						// its receiver, and the values it takes and returns are its caller's.
						ProviderOperation.ValueArrayMethod: true;
					// A value array's element boundaries; its constructors and bridge keep their signatures.
					case other: IrValueArrayElements.isBoundary(other);
				}
			// An inline enum's case helper, which the lowering calls where it does not inline it.
			case EnumEquality(_), InlineEnumCase(_, _): true;
			// On Wasm its split result is a pair (`IrNullableScalarFlow.ValuePair`), which only lanes return without an object, also
			// where its arguments are scalars already (`IrScalarArguments`).
			case NullableScalarArguments(_): wasm;
			case WasmClosureRestore: wasm;
			// Reached by direct calls alone, so its signature is Wasm's to change. Without the ABI a clone of a split nullable
			// scalar's specialization allocates the result's pair on every call. HashLink has run its ABI pass for these already.
			case FreshArguments(_): wasm;
			case GeneratedHelper, ScalarArguments(_, _), ValueArraySlot(_, _, _),
				EnumDynamicUnbox(_),
				OptionalField(_, _, _, _), NullableScalar(_, _),
				EnumDynamicBox(_, _), EnumDynamicTest(_, _), EnumDynamicEquality(_),
				EnumTagAdapter(_, _), ScalarClosure(_, _), ValueLaneRuntime(_): false;
		};
}
