import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.ir.IrValueId;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.codec.IrFunctionStateEquality;

/**
 * Row equality (`IrFunctionStateEquality`) agrees with the encoded state (`IrBodyCodec`): for every opcode, a row equals itself
 * and differs from the same row with its output, any operand, its auxiliary field or its position changed; and two functions
 * differ in their name, arguments, result, bindings, inline hint, retention and kind.
 */
class IrStateEqualityMain {
	static final v = new IrValue(0, "v", I32);
	static final w = new IrValue(1, "w", I32);
	static final changed = new IrValue(2, "changed", Bytes);

	static function at():IrPosition
		return IrPosition.ofSpan(new compiler.core.Source.SourceFile("test.hx", "x").span(0, 1));

	static function binding(value:IrValue, identity = "local", file = "test.hx"):IrDebugBinding
		return {
			identity: identity,
			name: value.name,
			value: value,
			anchor: compiler.core.SourceAnchor.file(file),
			scopeStart: 0,
			scopeEnd: 1
		};

	/**
	 * A function of one block: arguments `v` and `w` (or `w` and `v`), a binding of `v`, the rows `emit` writes, then a return of
	 * `v` unless they end the block.
	 */
	static function fn(emit:IrBodyBuilder->Void, ?kind:IrFunctionKind, ?name:String, ?result:IrType,
			?bindings:Array<IrDebugBinding>, inlineHint = false, retention:IrRetention = Reachable,
			swapped = false):IrFunction {
		var rows = new IrBodyBuilder();
		for (argument in (swapped ? [w, v] : [v, w]))
			rows.addArgument(IrValueId.of(rows.value(argument)));
		rows.beginBlock(0);
		emit(rows);
		if (!rows.terminated(0))
			rows.store(IrOpcode.Return, [v], 0, at());
		for (entry in (bindings == null ? [binding(v)] : bindings))
			rows.binding(entry);
		return IrFunction.ofOwnedBody(rows.finish(name == null ? "probe" : name, kind == null ? Ordinary : kind,
			result == null ? I32 : result, inlineHint, retention));
	}

	/** A row of `opcode` reading `operands`, defining `output` (none when null), with auxiliary field `aux`. */
	static function row(opcode:IrOpcode, output:Null<IrValue>, operands:Array<IrValue>, aux:Int,
			?where:IrPosition):IrBodyBuilder->Void
		return rows -> {
			for (operand in operands)
				rows.operand(operand);
			var out = output;
			var pos = where;
			rows.row(opcode, out == null ? -1 : rows.value(out), aux, pos == null ? at() : pos);
		};

	static var checks = 0;

	static function compare(a:IrFunction, b:IrFunction):Void {
		var encoded = IrBodyCodec.encode(a).compare(IrBodyCodec.encode(b)) == 0;
		var same = IrFunctionStateEquality.same(a, b);
		if (same != encoded || same != IrFunctionStateEquality.same(b, a))
			throw 'Structural and exact encoded IR state differ: ${IrFunctionStateEquality.difference(a, b)}';
		checks++;
	}

	/** `original` against itself and against each of `variants`, each a function of one row. */
	static function rowCase(original:IrBodyBuilder->Void, variants:Array<IrBodyBuilder->Void>):Void {
		compare(fn(original), fn(original));
		for (variant in variants)
			compare(fn(original), fn(variant));
	}

	/** The base row of `opcode` and its variants: one changed field each, as its auxiliary field is laid out (`IrOpcode.aux`). */
	static function opcodeCase(opcode:IrOpcode):Void {
		var elsewhere = IrPosition.generated("elsewhere");
		switch opcode.aux() {
			case Plain if (opcode == IrOpcode.Unreachable):
				rowCase(row(opcode, null, [], 0), [row(opcode, null, [], 0, elsewhere)]);
			case Plain if (opcode == IrOpcode.Jump):
				rowCase(row(opcode, null, [], 0), [row(opcode, null, [], 1), row(opcode, null, [], 0, elsewhere)]);
			case Plain if (opcode.isTerminator()):
				rowCase(row(opcode, null, [v], 0), [
					row(opcode, null, [changed], 0),
					row(opcode, null, [v], 0, elsewhere)
				]);
			case Plain:
				rowCase(row(opcode, v, [v, w], 0), [
					row(opcode, changed, [v, w], 0),
					row(opcode, null, [v, w], 0),
					row(opcode, v, [changed, w], 0),
					row(opcode, v, [v, changed], 0),
					row(opcode, v, [v], 0),
					row(opcode, v, [v, w], 1),
					row(opcode, v, [v, w], 0, elsewhere)
				]);
			case TypeId:
				var first = IrTypeIds.id(Enum(SymbolTable.intern("First")));
				rowCase(row(opcode, v, [w], first), [
					row(opcode, changed, [w], first),
					row(opcode, v, [changed], first),
					row(opcode, v, [w], IrTypeIds.id(Enum(SymbolTable.intern("Second")))),
					row(opcode, v, [w], IrTypeIds.id(Function([Nullable(I64), Obj(SymbolTable.intern("Box"))], Dyn))),
					row(opcode, v, [w], first, elsewhere)
				]);
			case SymbolId:
				var name = IrSymbol.of("name").id;
				rowCase(row(opcode, v, [v, w], name), [
					row(opcode, changed, [v, w], name),
					row(opcode, v, [changed, w], name),
					row(opcode, v, [v, changed], name),
					row(opcode, v, [v], name),
					row(opcode, v, [v, w], IrSymbol.of("changed").id),
					row(opcode, v, [v, w], name, elsewhere)
				]);
			case SymbolFlag:
				rowCase(rows -> rows.methodCall(v, v, "name", [w], false, at()), [
					rows -> rows.methodCall(changed, v, "name", [w], false, at()),
					rows -> rows.methodCall(v, changed, "name", [w], false, at()),
					rows -> rows.methodCall(v, v, "name", [changed], false, at()),
					rows -> rows.methodCall(v, v, "name", [], false, at()),
					rows -> rows.methodCall(v, v, "changed", [w], false, at()),
					rows -> rows.methodCall(v, v, "name", [w], true, at()),
					rows -> rows.methodCall(v, v, "name", [w], false, elsewhere)
				]);
			case SymbolRun:
				rowCase(rows -> rows.makeEnum(v, "name", 0, [v, w], at()), [
					rows -> rows.makeEnum(changed, "name", 0, [v, w], at()),
					rows -> rows.makeEnum(v, "changed", 0, [v, w], at()),
					rows -> rows.makeEnum(v, "name", 1, [v, w], at()),
					rows -> rows.makeEnum(v, "name", 0, [w, v], at()),
					rows -> rows.makeEnum(v, "name", 0, [v, w], elsewhere)
				]);
			case SymbolPair:
				rowCase(rows -> rows.store(opcode, [v, w], rows.symbolPair(IrSymbol.of("a"), IrSymbol.of("b")), at()), [
					rows -> rows.store(opcode, [changed, w], rows.symbolPair(IrSymbol.of("a"), IrSymbol.of("b")), at()),
					rows -> rows.store(opcode, [v, w], rows.symbolPair(IrSymbol.of("x"), IrSymbol.of("b")), at()),
					rows -> rows.store(opcode, [v, w], rows.symbolPair(IrSymbol.of("a"), IrSymbol.of("y")), at()),
					rows -> rows.store(opcode, [v, w], rows.symbolPair(IrSymbol.of("a"), IrSymbol.of("b")), elsewhere)
				]);
			case FloatIndex:
				rowCase(rows -> rows.constFloat(v, 1.5, at()), [
					rows -> rows.constFloat(changed, 1.5, at()),
					rows -> rows.constFloat(v, -0.0, at()),
					rows -> rows.constFloat(v, 1.5, elsewhere)
				]);
			case StringIndex:
				rowCase(rows -> rows.constString(v, "name", at()), [
					rows -> rows.constString(changed, "name", at()),
					rows -> rows.constString(v, "changed", at()),
					rows -> rows.constString(v, "name", elsewhere)
				]);
			case IntRun:
				switch opcode {
					case IrOpcode.Phi:
						rowCase(rows -> rows.phi(v, [{block: 0, value: v}], at()), [
							rows -> rows.phi(changed, [{block: 0, value: v}], at()),
							rows -> rows.phi(v, [{block: 1, value: v}], at()),
							rows -> rows.phi(v, [{block: 0, value: w}], at()),
							rows -> rows.phi(v, [{block: 0, value: v}, {block: 1, value: w}], at()),
							rows -> rows.phi(v, [{block: 0, value: v}], elsewhere)
						]);
					case IrOpcode.StaticDataAddress:
						rowCase(rows -> rows.staticDataAddress(v, [0, 255], at()), [
							rows -> rows.staticDataAddress(changed, [0, 255], at()),
							rows -> rows.staticDataAddress(v, [0, 254], at()),
							rows -> rows.staticDataAddress(v, [0], at()),
							rows -> rows.staticDataAddress(v, [0, 255], elsewhere)
						]);
					case IrOpcode.ConstInt64:
						rowCase(rows -> rows.constInt64(v, 1, 2, at()), [
							rows -> rows.constInt64(changed, 1, 2, at()),
							rows -> rows.constInt64(v, 3, 2, at()),
							rows -> rows.constInt64(v, 1, 3, at()),
							rows -> rows.constInt64(v, 1, 2, elsewhere)
						]);
					case IrOpcode.BeginTry:
						rowCase(rows -> rows.beginTry(0, 1, true, at()), [
							rows -> rows.beginTry(1, 1, true, at()),
							rows -> rows.beginTry(0, 2, true, at()),
							rows -> rows.beginTry(0, 1, false, at()),
							rows -> rows.beginTry(0, 1, true, elsewhere)
						]);
					case IrOpcode.EndTry:
						rowCase(rows -> rows.endTry(0, true, at()), [
							rows -> rows.endTry(1, true, at()),
							rows -> rows.endTry(0, false, at()),
							rows -> rows.endTry(0, true, elsewhere)
						]);
					case IrOpcode.EnumField:
						rowCase(rows -> rows.enumField(v, v, 0, 0, at()), [
							rows -> rows.enumField(changed, v, 0, 0, at()),
							rows -> rows.enumField(v, changed, 0, 0, at()),
							rows -> rows.enumField(v, v, 1, 0, at()),
							rows -> rows.enumField(v, v, 0, 1, at()),
							rows -> rows.enumField(v, v, 0, 0, elsewhere)
						]);
					case IrOpcode.Branch:
						rowCase(rows -> rows.branch(v, 0, 1, at()), [
							rows -> rows.branch(changed, 0, 1, at()),
							rows -> rows.branch(v, 1, 1, at()),
							rows -> rows.branch(v, 0, 0, at()),
							rows -> rows.branch(v, 0, 1, elsewhere)
						]);
					case IrOpcode.Switch:
						rowCase(rows -> rows.switchOn(v, [0, 1], 2, at()), [
							rows -> rows.switchOn(changed, [0, 1], 2, at()),
							rows -> rows.switchOn(v, [1, 0], 2, at()),
							rows -> rows.switchOn(v, [0], 2, at()),
							rows -> rows.switchOn(v, [0, 1], 0, at()),
							rows -> rows.switchOn(v, [0, 1], 2, elsewhere)
						]);
					default:
						throw 'No case for the integer run of ${opcode.name()}';
				}
		}
	}

	static function main():Void {
		for (opcode in 0...IrOpcode.COUNT)
			opcodeCase(opcode);

		// Every role a function can have survives the codec; slot operations differ by their paths, not their linkage ids.
		var body = fn(row(IrOpcode.ConstInt, v, [], 1));
		for (kind in [
			ClosureAdapter(Function([I32], I32), Function([Dyn], Dyn)),
			ClosureAdapter(Function([I64], I32), Function([Dyn], Dyn)),
			ClosureCast(Function([Dyn], Dyn)),
			GenericSpecialization("Main.generic"),
			SourceLambda,
			Provider(I32, compiler.core.Provides.ProviderOperation.Equals),
			Provider(I32, compiler.core.Provides.ProviderOperation.Hash),
			Provider(I32, compiler.core.Provides.ProviderOperation.KeyPath),
			IterationAdapter,
			GeneratedHelper,
			ScalarArguments("owner.method", Ordinary),
			ScalarArguments("$optional-scalar:owner.method", OptionalScalar("owner.method",
				Provider(Obj(SymbolTable.intern("Owner")), compiler.core.Provides.ProviderOperations
				.detailed(compiler.core.Provides.ProviderOperation.TypedDispatchEntry, "$typed-dispatch:1:I:m")))),
			FreshArguments("owner.method"),
			Provider(I32, compiler.core.Provides.ProviderOperation.InlineEnumHelper),
			Provider(I32, compiler.core.Provides.ProviderOperation.TypedDispatchEntry),
			Provider(I32, compiler.core.Provides.ProviderOperation.InterfaceUnbox),
			Provider(I32, compiler.core.Provides.ProviderOperation.MethodReference),
			OptionalScalar("owner.method", Ordinary),
			OptionalScalar("owner.method", GenericSpecialization("Main.generic")),
			Provider(I32, compiler.core.Provides.ProviderOperation.OptionalBox),
			NullableScalarArguments(false),
			NullableScalarArguments(true),
			Provider(I32, compiler.core.Provides.ProviderOperation.ValueArrayGet),
			WasmClosureRestore,
			EnumEquality(true),
			EnumEquality(false),
			EnumDynamicUnbox(Enum(SymbolTable.intern("Example"))),
			EnumTagAdapter(EnumTag(SymbolTable.intern("Example")), true),
			EnumTagAdapter(EnumTag(SymbolTable.intern("Example")), false),
			EnumDynamicBox(Enum(SymbolTable.intern("Example")), false),
			EnumDynamicBox(Enum(SymbolTable.intern("Example")), true),
			EnumDynamicTest(Enum(SymbolTable.intern("Example")), false),
			EnumDynamicTest(Enum(SymbolTable.intern("Example")), true),
			EnumDynamicEquality(false),
			EnumDynamicEquality(true),
			InlineEnumCase(Enum(SymbolTable.intern("Example")), Construct(1)),
			InlineEnumCase(Enum(SymbolTable.intern("Example")), Field(1, 2)),
			InlineEnumCase(Enum(SymbolTable.intern("Example")), NullValue),
			InlineEnumCase(Enum(SymbolTable.intern("Example")), Index),
			InlineEnumCase(Enum(SymbolTable.intern("Example")), IsNull),
			OptionalField(Obj(SymbolTable.intern("Owner")), "field", [], IrOptionalFieldRole.FieldRead),
			OptionalField(Obj(SymbolTable.intern("Owner")), "field", [], IrOptionalFieldRole.FieldWrite),
			OptionalField(Obj(SymbolTable.intern("Owner")), "field", [], IrOptionalFieldRole.PlaceRead(true)),
			OptionalField(Obj(SymbolTable.intern("Owner")), "field", ["a", "b"], IrOptionalFieldRole.PlaceRead(false)),
			OptionalField(Obj(SymbolTable.intern("Owner")), "field", ["a"], IrOptionalFieldRole.PlaceWrite),
			OptionalField(Obj(SymbolTable.intern("Owner")), "field", ["a"],
				IrOptionalFieldRole.PlaceMethod("Value.method")),
			NullableScalar(I32, IrNullableScalarRole.Require),
			NullableScalar(F64, IrNullableScalarRole.Equal),
			NullableScalar(Bool, IrNullableScalarRole.Make),
			NullableScalar(I64, IrNullableScalarRole.Payload),
			NullableScalar(I32, IrNullableScalarRole.Normalize(1, true)),
			ValueLaneRuntime(IrValueLaneRole.CapacityFor),
			ValueLaneRuntime(IrValueLaneRole.Reverse)
		]) {
			var withKind = body.copyAs(body.name, kind);
			if (!IrFunctionStateEquality.same(withKind, IrBodyCodec.decode(IrBodyCodec.encode(withKind))))
				throw 'Function role failed to round-trip: $kind';
			compare(body, withKind);
		}
		for (operation in [
			Read(2, ["a", "b"], true),
			Write(3, ["a"], false),
			Check(["a"], true),
			OptionalWrite(["b"], I32),
			RequireScalar(F64)
		]) {
			var slot = body.copyAs(body.name, ValueArraySlot(3, Obj(SymbolTable.intern("Element")), operation));
			if (!IrFunctionStateEquality.same(slot, IrBodyCodec.decode(IrBodyCodec.encode(slot))))
				throw 'Value-array slot operation failed to round-trip: $operation';
		}
		var slotA = body.copyAs(body.name, ValueArraySlot(3, Obj(SymbolTable.intern("Element")), Read(2, ["a"], true))),
			slotB = body.copyAs(body.name, ValueArraySlot(3, Obj(SymbolTable.intern("Element")), Read(2, ["b"], true)));
		if (IrFunctionStateEquality.same(slotA, slotB))
			throw "Distinct slot paths must differ";
		compare(slotA, slotB);
		var placeA = body.copyAs(body.name,
			OptionalField(Obj(SymbolTable.intern("Owner")), "field", ["a"], IrOptionalFieldRole.PlaceWrite)),
			placeB = body.copyAs(body.name,
				OptionalField(Obj(SymbolTable.intern("Owner")), "field", ["b"], IrOptionalFieldRole.PlaceWrite));
		if (IrFunctionStateEquality.same(placeA, placeB))
			throw "Distinct optional field paths must differ";
		// A copy in another ABI is what its original is declared: copies of differently declared originals differ.
		var copyA = body.copyAs(body.name, ScalarArguments("f", Ordinary)),
			copyB = body.copyAs(body.name, ScalarArguments("f", OptionalScalar("f", Ordinary)));
		if (IrFunctionStateEquality.same(copyA, copyB))
			throw "Copies of differently declared originals must differ";
		compare(copyA, copyB);
		var renamedSlot = body.copyAs(body.name,
			ValueArraySlot(4, Obj(SymbolTable.intern("Element")), Read(2, ["a"], true)));
		if (IrBodyCodec.codeFingerprint(slotA) != IrBodyCodec.codeFingerprint(renamedSlot))
			throw "Slot linkage IDs must not change code fingerprints";

		// Floats compare by their bits: signed zeros and NaN payloads are distinct.
		for (a in [
			0.0,
			-0.0,
			1.5,
			Math.POSITIVE_INFINITY,
			Math.NEGATIVE_INFINITY,
			Math.NaN,
			runtime.FloatBits.fromInt64(std.Int64.make(0x7ff80000, 1)),
			runtime.FloatBits.fromInt64(std.Int64.make(0x7ff80000, 2))
		])
			for (b in [0.0, -0.0, 1.5, Math.NaN, runtime.FloatBits.fromInt64(std.Int64.make(0x7ff80000, 2))])
				compare(fn(rows -> rows.constFloat(v, a, at())), fn(rows -> rows.constFloat(v, b, at())));

		// A position counts from its declaration: the same text at another column or with a comment after it is another position.
		for (text in ["x", " x", "x // comment"]) {
			var span = new compiler.core.Source.SourceFile("test.hx", text).span(text == " x" ? 1 : 0,
				text == " x" ? 2 : 1);
			compare(fn(row(IrOpcode.ConstInt, v, [], 42)),
				fn(row(IrOpcode.ConstInt, v, [], 42, IrPosition.ofSpan(span))));
		}

		// What a function declares besides its rows.
		var constant = row(IrOpcode.ConstInt, v, [], 42), original = fn(constant);
		for (other in [
			fn(constant, null, "renamed"),
			fn(constant, null, null, null, null, false, Reachable, true),
			fn(constant, null, null, I64),
			fn(constant, null, null, null, [binding(w, "other", "other.hx")]),
			fn(constant, null, null, null, null, true),
			fn(constant, null, null, null, null, false, Keep),
			fn(row(IrOpcode.ConstInt, v, [], 42, IrPosition.generated("first"))),
			fn(row(IrOpcode.ConstInt, v, [], 42, IrPosition.generated("second")))
		])
			compare(original, other);
		println('PASS: $checks exact-state checks across every IR opcode and IEEE float provenance edge cases');
	}
}
