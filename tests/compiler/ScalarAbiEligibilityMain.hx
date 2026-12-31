import compiler.Frontend;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrFunction.IrFunctionKind;
import compiler.ir.IrFunction.IrNullableScalarRole;
import compiler.ir.IrFunction.IrOptionalFieldRole;
import compiler.ir.passes.scalars.IrScalarAbiEligibility;
import platform.HostFiles;

/** Scalar ABI selection is a declared role, not a property of a linkage name. */
class ScalarAbiEligibilityMain {
	static function check(kind:IrFunctionKind, shared:Bool, wasm:Bool):Void {
		if (IrScalarAbiEligibility.permits(kind, false) != shared || IrScalarAbiEligibility.permits(kind, true) != wasm)
			throw 'Wrong scalar ABI eligibility for $kind';
	}

	static function main():Void {
		for (kind in [
			Ordinary,
			GenericSpecialization("Main.generic"),
			SourceLambda,
			Provider(I32, compiler.core.Provides.ProviderOperation.Equals),
			Provider(I32, compiler.core.Provides.ProviderOperation.Hash),
			Provider(I32, compiler.core.Provides.ProviderOperation.KeyPath),
			IterationAdapter,
			DefaultArgumentsEntry,
			Provider(I32, compiler.core.Provides.ProviderOperation.InlineEnumHelper),
			Provider(I32, compiler.core.Provides.ProviderOperation.TypedDispatchEntry),
			Provider(I32, compiler.core.Provides.ProviderOperation.InterfaceCall),
			Provider(I32, compiler.core.Provides.ProviderOperation.ClassCall),
			Provider(I32, compiler.core.Provides.ProviderOperation.InterfaceUnbox),
			Provider(I32, compiler.core.Provides.ProviderOperation.MethodReference),
			OptionalScalar("original", Ordinary),
			OptionalScalar("original", Provider(I32, compiler.core.Provides.ProviderOperation.TypedDispatchEntry)),
			Provider(I32, compiler.core.Provides.ProviderOperation.OptionalBox),
			Provider(I32, compiler.core.Provides.ProviderOperation.ValueArrayGet),
			Provider(I32, compiler.core.Provides.ProviderOperation.ValueArrayMethod)
		]) check(kind, true, true);
		for (kind in [
			NullableScalarArguments(false),
			NullableScalarArguments(true),
			WasmClosureRestore,
			FreshArguments("original")
		])
			check(kind, false, true);
		for (kind in [
			GeneratedHelper,
			ScalarArguments("original", Ordinary),
			ScalarArguments("original", OptionalScalar("source", Ordinary)),
			OptionalField(Obj(SymbolTable.intern("Owner")), "field", [], IrOptionalFieldRole.FieldRead),
			NullableScalar(I32, IrNullableScalarRole.Require)
		]) check(kind, false, false);
		var source:IrType = Function([I32], I32), target:IrType = Function([Dyn], Dyn);
		for (kind in [ClosureAdapter(source, target), ClosureCast(target), ClosureVarargs(target)]) check(kind, true,
			true);
		var program = Frontend.compile(HostFiles.readText("tests/programs/generic-struct-functions.hx")),
			user = false,
			generic = false;
		for (fn in program.functions) switch fn.kind {
			case Ordinary: user = true;
			case GenericSpecialization(_): generic = true;
			default:
		}
		if (!user || !generic) throw "Source and specialized functions must retain their declared roles";
		println("PASS: scalar ABI eligibility follows declared function roles");
	}
}
