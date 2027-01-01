import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBody.IrBodyTrial;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch.IrValueMarks;
import compiler.ir.IrPosition;
import compiler.ir.IrSsaVariables.IrBuilderScratch;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.ir.IrValueId;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.codec.IrIdentities.IrIdentityReader;
import compiler.ir.codec.IrIdentities.IrIdentityWriter;
import compiler.ir.passes.enums.IrEnumRuntimeSpecializations;
import compiler.ir.passes.objects.IrStructureAccess;
import compiler.types.TypedAst.TypedLocal;

/** A row written into a body's selected block at a position. */
typedef RowWriter = (rows:IrBodyBuilder, at:IrPosition) -> Void;

/**
 * A row of every opcode is written to an `IrBody`, whose layout is sound, whose accessors read what was written and which
 * survives the codec. Edits keep the layout sound, and the passes over bodies edit soundly.
 */
class IrBodyMain {
	static var nextId = 0;

	static function value(name:String, type:IrType):IrValue
		return new IrValue(nextId++, name, type);

	static inline function symbol(name:String):Int
		return IrSymbol.of(name).id;

	static function checkSignatures():Void {
		var a = new IrValue(0, "a", I32), b = new IrValue(1, "b", I32);
		var fn = built("sig", [a, b], Void, []);
		var body = fn.body;
		expect(IrFunction.ofOwnedBody(body, fn).arguments == fn.arguments, "unchanged signature reused");
		body.setArguments([IrValueId.of(1), IrValueId.of(0)]);
		var reordered = IrFunction.ofOwnedBody(body, fn);
		expect(reordered.arguments[0].id == 1 && fn.arguments[0].id == 0, "argument order snapshots");
		body.setValueType(IrValueId.of(1), IrTypeIds.id(F64));
		var changed = IrFunction.ofOwnedBody(body, reordered);
		expect(IrTypeIds.id(changed.arguments[0].type) == IrTypeIds.id(F64)
			&& IrTypeIds.id(reordered.arguments[0].type) == IrTypeIds.id(I32),
			"argument type snapshots");
		var renamed = built("sig", [new IrValue(0, "other", I32), b], Void, []);
		expect(IrFunction.ofOwnedBody(renamed.body, fn).arguments[0].name == "other", "argument name changes");
		body.setArguments([]);
		expect(IrFunction.ofOwnedBody(body, changed).arguments.length == 0, "dropped arguments");
	}

	static function checkTemporaryNames():Void {
		var fn = built("temporaryNames", [new IrValue(0, "input", I32), new IrValue(1, "", I32)], Void, []);
		var frozen = fn.body.freeze(true), copy = frozen.thaw(), type = IrTypeIds.id(I32);
		var temporary = copy.newValue("", type);
		copy.beginTrial(new IrBodyTrial());
		var trial = copy.newValue("trial", type);
		copy.rollback();
		var replacement = copy.newValue("", type);
		expect(replacement == trial && copy.valueName(replacement) == "", "rolled-back name was reused");
		var last = copy.newValue("last", type), trailing = copy.newValue("", type);
		for (body in [copy, IrBodyBuilder.compact(copy), IrBodyBuilder.copy(copy)]) {
			expect(body.valueName(IrValueId.of(0)) == "input" && body.valueName(temporary) == ""
				&& body.valueName(replacement) == "" && body.value(last).name == "last"
				&& body.valueName(trailing) == "", "value names across gaps and trailing temporaries");
			check(IrFunction.ofOwnedBody(body));
		}
		expect(frozen.valueLimit() == 2 && frozen.valueName(IrValueId.of(1)) == "", "thaw changed frozen names");
	}

	static function checkScratchBindings():Void {
		var scratch = new IrBuilderScratch(), builder = new IrBuilder(scratch);
		var local = new TypedLocal("$l0:x", "x"),
			file = new compiler.core.Source.SourceFile("locals.hx", "x");
		builder.debugLocal(local, file.span(0, 1), 1);
		var yes = builder.createBlock(),
			no = builder.createBlock(),
			join = builder.createBlock();
		builder.branch(builder.constBool(true), yes, no);
		builder.select(yes);
		builder.store(local, builder.constInt(1));
		builder.jump(join);
		builder.select(no);
		builder.store(local, builder.constInt(2));
		builder.jump(join);
		builder.select(join);
		var merged = builder.load(local, I32);
		builder.returnValue(merged);
		var body = builder.finish("branch", I32, Ordinary).body;
		expect(body.bindingCount() == 3 && body.bindingValue(2) == IrValueId.of(merged.id), "phi follows stores");
		var next = new IrBuilder(scratch);
		next.returnVoid();
		expect(next.finish("empty", Void, Ordinary).body.bindingCount() == 0, "bindings cleared for next function");
		expect(body.bindingCount() == 3 && body.bindingName(0) == "x" && body.bindingIdentity(2) == local.text,
			"bindings survive scratch reuse");
	}

	/**
	 * Verifies SoA debug locals (crossing the linear -> hash-table threshold with first-wins dedup), flat linked predecessor
	 * edge ordering on multi-predecessor joins, and `trimIfOversized()` recovery after an outlier function.
	 */
	static function checkSoaScratchAndTrim():Void {
		var scratch = new IrBuilderScratch();
		var file = new compiler.core.Source.SourceFile("soa.hx", "var x = 0;");
		// 1. Debug locals past LINEAR_LIMIT (16) with duplicate declarations and generated locals filtered out.
		var builder = new IrBuilder(scratch);
		var locals = [for (i in 0...24) new TypedLocal('$' + 'l$i:v$i', 'v$i')];
		var generated = new TypedLocal("$tmp:0");
		builder.debugLocalCoords(generated, file, 0, 1, 5);
		for (i in 0...locals.length) {
			builder.debugLocalCoords(locals[i], file, i, i + 1, i + 10);
			// Duplicate registration with different coords must keep the first-wins range.
			builder.debugLocalCoords(locals[i], file, 99, 100, 200);
			builder.store(locals[i], builder.constInt(i));
		}
		builder.store(generated, builder.constInt(999));
		builder.returnVoid();
		var body = builder.finish("manyLocals", Void, Ordinary).body;
		expect(body.bindingCount() == locals.length, "all 24 source locals bound, generated local filtered");
		for (i in 0...locals.length) {
			expect(body.bindingIdentity(i) == locals[i].text && body.bindingName(i) == 'v$i',
				'debug local $i identity and name preserved');
			expect(body.bindingScopeStart(i) == i && body.bindingScopeEnd(i) == i + 10,
				'debug local $i first-wins scope preserved');
		}

		// 2. Multi-predecessor join via flat edge pool preserves exact insertion order.
		builder = new IrBuilder(scratch);
		var joined = new TypedLocal("$l0:joined", "joined");
		builder.debugLocal(joined, file.span(0, 3), 10);
		var arms = [for (_ in 0...8) builder.createBlock()];
		var join = builder.createBlock();
		builder.switchOn(builder.constInt(0), arms.slice(0, 7), arms[7]);
		for (i in 0...arms.length) {
			builder.select(arms[i]);
			builder.store(joined, builder.constInt(100 + i));
			builder.jump(join);
		}
		builder.select(join);
		var phiVal = builder.load(joined, I32);
		builder.returnValue(phiVal);
		body = builder.finish("multiPred", I32, Ordinary).body;
		var phiRow = body.definingRow(IrValueId.of(phiVal.id));
		expect(body.opcode(phiRow) == IrOpcode.Phi && body.operandCount(phiRow) == arms.length,
			"8-way join phi has 8 inputs");
		for (i in 0...arms.length)
			expect(body.auxInt(phiRow, i) == arms[i].id, '8-way join predecessor $i keeps insertion order');

		// 3. Outlier function followed by `trimIfOversized()` drops oversized backing arrays and stays reusable.
		builder = new IrBuilder(scratch);
		var acc = new TypedLocal("acc");
		builder.store(acc, builder.constInt(0));
		var prev = builder.currentBlock();
		for (i in 0...1100) {
			var next = builder.createBlock();
			builder.jump(next);
			builder.select(next);
			prev = next;
		}
		builder.returnValue(builder.load(acc, I32));
		builder.finish("outlier", I32, Ordinary);
		expect(scratch.isOversized(), "1100-block outlier marks scratch oversized");
		scratch.trimIfOversized();
		expect(!scratch.isOversized(), "trimIfOversized restores scratch within steady-state bounds");
		builder = new IrBuilder(scratch);
		var afterTrim = new TypedLocal("$l0:after", "after");
		builder.debugLocal(afterTrim, file.span(0, 1), 2);
		builder.store(afterTrim, builder.constInt(7));
		builder.returnValue(builder.load(afterTrim, I32));
		var afterBody = builder.finish("afterTrim", I32, Ordinary).body;
		expect(afterBody.bindingCount() == 1 && afterBody.bindingName(0) == "after",
			"scratch remains fully usable after trimIfOversized");
	}

	/** Reading the last predecessor completes an inner join while the outer phi already has an input. */
	static function checkPhiInputs():Void {
		var scratch = new IrBuilderScratch();
		for (count in [140, 2]) {
			var builder = new IrBuilder(scratch),
				direct = builder.createBlock(),
				left = builder.createBlock(),
				right = builder.createBlock(),
				dead = builder.createBlock(),
				inner = builder.createBlock(),
				outer = builder.createOpenBlock();
			var locals = [for (id in 0...count) new TypedLocal("v" + id)];
			builder.switchOn(builder.constInt(0), [direct, left], right);
			for (block in [direct, dead, left, right]) {
				builder.select(block);
				for (id in 0...count)
					builder.store(locals[id], builder.constInt(block.id * count + id));
				builder.jump(block.id == direct.id || block.id == dead.id ? outer : inner);
			}
			builder.select(inner);
			builder.jump(outer);
			builder.select(outer);
			var outputs = [for (local in locals) builder.load(local, I32)];
			builder.seal(outer);
			builder.returnValue(outputs[0]);
			var body = builder.finish("nested", I32, Ordinary).body;
			for (output in outputs) {
				var row = body.definingRow(IrValueId.of(output.id));
				expect(body.opcode(row) == IrOpcode.Phi && body.operandCount(row) == 2
					&& body.auxInt(row, 0) == direct.id && body.auxInt(row, 1) == inner.id,
					"outer phi drops dead edge");
				var nested = body.definingRow(body.operand(row, 1));
				expect(body.opcode(nested) == IrOpcode.Phi && body.operandCount(nested) == 2
					&& body.auxInt(nested, 0) == left.id && body.auxInt(nested, 1) == right.id
					&& body.valueName(body.operand(row, 1)) == output.name, "nested phi keeps its own inputs");
			}
		}
	}

	static function checkTrivialPhis():Void {
		var scratch = new IrBuilderScratch();
		var builder = new IrBuilder(scratch), local = new TypedLocal("unchanged"), original = builder.constInt(42);
		builder.store(local, original);
		var header = builder.createOpenBlock(), loop = builder.createBlock(), done = builder.createBlock();
		builder.jump(header);
		builder.select(header);
		var placeholder = builder.load(local, I32);
		builder.branch(builder.constBool(false), loop, done);
		builder.select(loop);
		builder.jump(header);
		builder.seal(header);
		builder.select(done);
		builder.returnValue(placeholder);
		var body = builder.finish("unchanged", I32, Ordinary).body;
		expect(placeholder.id != original.id && scratch.phis.inputValues.length == 0,
			"self edge needs a placeholder but no saved inputs");
		expect(body.operand(body.terminatorRow(done.id), 0) == IrValueId.of(original.id),
			"loop returns original value");

		// The join sees two distinct placeholders until its predecessors are sealed.
		builder = new IrBuilder(scratch);
		local = new TypedLocal("shared");
		original = builder.constInt(7);
		builder.store(local, original);
		var left = builder.createOpenBlock(), right = builder.createOpenBlock(), join = builder.createBlock();
		builder.branch(builder.constBool(true), left, right);
		builder.select(left);
		builder.jump(join);
		builder.select(right);
		builder.jump(join);
		builder.select(join);
		builder.returnValue(builder.load(local, I32));
		expect(scratch.phis.inputValues.length == 2, "unresolved join keeps both inputs");
		body = builder.finish("shared", I32, Ordinary).body;
		expect(body.firstRow(join.id) == body.terminatorRow(join.id)
			&& body.operand(body.terminatorRow(join.id), 0) == IrValueId.of(original.id),
			"join collapses after sealing");
	}

	static function checkEnumMentions():Void {
		var marks = new IrValueMarks();
		function signature(types:Array<IrType>):IrFunction
			return built("mentions", [for (i in 0...types.length) new IrValue(i, "arg" + i, types[i])], Void, []);
		var both = signature([
			Enum(SymbolTable.intern("A")),
			Enum(SymbolTable.intern("A")),
			Enum(SymbolTable.intern("B"))
		]),
			nested = signature([Function([Array(Enum(SymbolTable.intern("A")))], EnumTag(SymbolTable.intern("B")))]),
			reversed = signature([Enum(SymbolTable.intern("B")), Enum(SymbolTable.intern("A"))]),
			onlyA = signature([Enum(SymbolTable.intern("A"))]),
			onlyB = signature([Enum(SymbolTable.intern("B"))]),
			empty = signature([I32]);
		inline function same(left:IrFunction, right:IrFunction):Bool
			return IrEnumRuntimeSpecializations.sameFunctionMentions(left, right, marks);
		expect(same(both, nested) && same(nested, both), "nested and repeated enum mentions");
		expect(!same(both, reversed) && !same(onlyA, onlyB), "enum mention order and identity");
		expect(!same(onlyB, empty) && same(onlyA, onlyA) && same(both, nested), "independent enum comparisons");
	}

	static function main():Void {
		var names = IrIdentityWriter.shared();
		var texts = ["", "café", "🐝", "ascii", "café", "終"];
		var indices = [for (text in texts) names.string(text)];
		var decoded = IrIdentityReader.of(names.toBytes());
		for (i in 0...texts.length)
			expect(decoded.text(indices[i]) == texts[i], "identity UTF-8 byte offsets");

		checkEnumMentions();
		checkSignatures();
		checkTemporaryNames();
		checkScratchBindings();
		checkSoaScratchAndTrim();
		checkPhiInputs();
		checkTrivialPhis();
		var file = new compiler.core.Source.SourceFile("test.hx", "first\nsecond");
		var user = IrPosition.ofSpan(file.span(0, 5)),
			other = IrPosition.ofSpan(file.span(6, 12)),
			generated = IrPosition.generated("test");
		var a = value("a", I32),
			b = value("b", I32),
			f = value("f", F64),
			long = value("toLong", I64),
			o = value("o", Obj(SymbolTable.intern("Point"))),
			d = value("d", Dyn),
			p = value("p", RawPtr),
			arr = value("arr", Array(I32)),
			e = value("e", Enum(SymbolTable.intern("Shape"))),
			closure = value("closure", Function([I32], I32)),
			structure = value("structure", Structure(SymbolTable.intern("Point")));
		var instructions:Array<RowWriter> = [
			(rows, at) -> rows.plain(IrOpcode.ConstVoid, value("void", Void), 0, at),
			(rows, at) -> rows.plain(IrOpcode.ConstInt, value("int", I32), -7, at),
			(rows, at) -> rows.constInt64(value("long", I64), 0x7FFFFFFF, -1, at),
			(rows, at) -> rows.constFloat(value("float", F64), 1.5, at),
			(rows, at) -> rows.constFloat(value("negativeZero", F64), -0.0, at),
			(rows, at) -> rows.constFloat(value("nan", F64), Math.NaN, at),
			(rows, at) -> rows.constString(value("string", Bytes), "text", at),
			(rows, at) -> rows.staticDataAddress(value("data", RawPtr), [0, 255, 7], at),
			(rows, at) -> rows.staticDataAddress(value("empty", RawPtr), [], at),
			(rows, at) -> rows.binary(IrOpcode.PointerOffset, value("offset", RawPtr), p, a, at),
			(rows, at) -> rows.unaryAux(IrOpcode.MemoryLoad, value("load", I32), p, 4 << 1 | 1, at),
			(rows, at) -> rows.unaryAux(IrOpcode.MemoryLoad, value("unsigned", I32), p, 2 << 1, at),
			(rows, at) -> rows.operation(IrOpcode.SpanGet, value("element", I32), [o, a], 4 << 1 | 1, at),
			(rows, at) -> rows.store(IrOpcode.MemoryStore, [p, a], 8, at),
			(rows, at) -> rows.plain(IrOpcode.ConstBool, value("yes", Bool), 1, at),
			(rows, at) -> rows.plain(IrOpcode.ConstBool, value("no", Bool), 0, at),
			(rows, at) -> rows.plain(IrOpcode.ConstNull, value("null", Dyn), 0, at),
			(rows, at) -> rows.plain(IrOpcode.TypeValue, value("type", TypeRef),
				IrTypeIds.id(Nullable(Array(Obj(SymbolTable.intern("Point"))))), at),
			(rows, at) -> rows.unary(IrOpcode.ToDyn, value("toDyn", Dyn), a, at),
			(rows, at) -> rows.unary(IrOpcode.IntToFloat, value("toFloat", F64), a, at),
			(rows, at) -> rows.unary(IrOpcode.IntToInt64, long, a, at),
			(rows, at) -> rows.unary(IrOpcode.Int64ToInt, value("lowWord", I32), long, at),
			(rows, at) -> rows.unary(IrOpcode.Int64ToFloat, value("longToFloat", F64), long, at),
			(rows, at) -> rows.unary(IrOpcode.FloatToInt, value("toInt", I32), f, at),
			(rows, at) -> rows.unary(IrOpcode.FloatToFloat, value("toSingle", F32), f, at),
			(rows, at) -> rows.unary(IrOpcode.SafeCast, value("cast", Obj(SymbolTable.intern("Point"))), d, at),
			(rows, at) -> rows.beginTry(2, 3, true, at),
			(rows, at) -> rows.endTry(2, false, at),
			(rows, at) -> rows.plain(IrOpcode.Catch, value("caught", Dyn), 0, at),
			(rows, at) -> rows.plain(IrOpcode.GlobalGet, value("global", I32), symbol("Main.counter"), at),
			(rows, at) -> rows.plain(IrOpcode.TypeDescriptor,
				value("descriptor", Obj(SymbolTable.intern("runtime.TypeDescriptor"))),
				symbol("Main"), at),
			(rows, at) -> rows.store(IrOpcode.GlobalSet, [a], symbol("Main.counter"), at),
			(rows, at) -> rows.binary(IrOpcode.Add, value("add", I32), a, b, at),
			(rows, at) -> rows.binary(IrOpcode.Sub, value("sub", I32), a, b, at),
			(rows, at) -> rows.binary(IrOpcode.Mul, value("mul", I32), a, b, at),
			(rows, at) -> rows.binary(IrOpcode.Div, value("div", F64), f, f, at),
			(rows, at) -> rows.binary(IrOpcode.Mod, value("mod", I32), a, b, at),
			(rows, at) -> rows.binary(IrOpcode.BitAnd, value("and", I32), a, b, at),
			(rows, at) -> rows.binary(IrOpcode.BitXor, value("xor", I32), a, b, at),
			(rows, at) -> rows.binary(IrOpcode.BitOr, value("or", I32), a, b, at),
			(rows, at) -> rows.binary(IrOpcode.ShiftLeft, value("shl", I32), a, b, at),
			(rows, at) -> rows.binary(IrOpcode.ShiftRight, value("shr", I32), a, b, at),
			(rows, at) -> rows.binary(IrOpcode.UnsignedShiftRight, value("ushr", I32), a, b, at),
			(rows, at) -> rows.binary(IrOpcode.Less, value("less", Bool), a, b, at),
			(rows, at) -> rows.binary(IrOpcode.LessEqual, value("lessEqual", Bool), a, b, at),
			(rows, at) -> rows.binary(IrOpcode.Equal, value("equal", Bool), a, b, at),
			(rows, at) -> rows.binary(IrOpcode.UnsignedLess, value("unsignedLess", Bool), a, b, at),
			(rows, at) -> rows.binary(IrOpcode.UnsignedLessEqual, value("unsignedLessEqual", Bool), a, b, at),
			(rows, at) -> rows.binary(IrOpcode.UnsignedDiv, value("unsignedDiv", I32), a, b, at),
			(rows, at) -> rows.binary(IrOpcode.UnsignedMod, value("unsignedMod", I32), a, b, at),
			(rows, at) -> rows.unary(IrOpcode.UnsignedToFloat, value("unsignedToFloat", F64), long, at),
			(rows, at) -> rows.call(IrOpcode.Call, value("call", I32), null, [a, b], symbol("Main.f"), at),
			(rows, at) -> rows.call(IrOpcode.Call, value("noArguments", Void), null, [], symbol("Main.g"), at),
			(rows, at) -> rows.call(IrOpcode.CNativeCall, value("native", I32), null, [a, b], symbol("c_add"), at),
			(rows, at) -> rows.plain(IrOpcode.StaticClosure, value("static", Function([I32], I32)), symbol("Main.f"),
				at),
			(rows, at) -> rows.unaryAux(IrOpcode.InstanceClosure, value("bound", Function([], I32)), o,
				symbol("Point.get"), at),
			(rows, at) -> rows.call(IrOpcode.CallClosure, value("called", I32), closure, [a], 0, at),
			(rows, at) -> rows.unary(IrOpcode.ToVirtual, value("virtual", Virtual(SymbolTable.intern("V"))), o, at),
			(rows, at) -> rows.unary(IrOpcode.Upcast, value("upcast", Obj(SymbolTable.intern("Base"))), o, at),
			(rows, at) -> rows.unary(IrOpcode.ClassId, value("classId", I32), o, at),
			(rows, at) -> rows.binary(IrOpcode.ExactTypeTest, value("exactType", Bool), o, value("pointType", TypeRef),
				at),
			(rows, at) -> rows.unary(IrOpcode.ExactCast, value("exactCast", Obj(SymbolTable.intern("Base"))), o, at),
			(rows, at) -> rows.methodCall(value("method", I32), o, "get", [a], false, at),
			(rows, at) -> rows.methodCall(value("terminal", I32), o, "take", [], true, at),
			(rows, at) -> rows.plain(IrOpcode.NewObject, value("object", Obj(SymbolTable.intern("Point"))),
				symbol("Point"), at),
			(rows, at) -> rows.plain(IrOpcode.ValueInit, value("init", Obj(SymbolTable.intern("Point"))), 0, at),
			(rows, at) -> rows.unaryAux(IrOpcode.FieldGet, value("field", I32), o, symbol("x"), at),
			(rows, at) -> rows.store(IrOpcode.FieldSet, [o, a], symbol("x"), at),
			(rows, at) -> rows.unaryAux(IrOpcode.StructureGet, value("structureField", I32), structure,
				rows.symbolPair(IrSymbol.of("x"), IrSymbol.of(IrStructureAccess.helperName(false, I32))), at),
			(rows, at) -> rows.store(IrOpcode.StructureSet, [structure, a],
				rows.symbolPair(IrSymbol.of("x"), IrSymbol.of(IrStructureAccess.helperName(true, I32))), at),
			(rows, at) -> rows.binary(IrOpcode.ArrayGet, value("element", I32), arr, a, at),
			(rows, at) -> rows.store(IrOpcode.ArraySet, [arr, a, b], 0, at),
			(rows, at) -> rows.unary(IrOpcode.ArraySize, value("size", I32), arr, at),
			(rows, at) -> rows.unary(IrOpcode.IteratorNew, value("iterator", Iterator(I32)), arr, at),
			(rows, at) -> rows.unary(IrOpcode.IteratorHasNext, value("hasNext", Bool), value("it", Iterator(I32)), at),
			(rows, at) -> rows.unary(IrOpcode.IteratorNext, value("next", I32), value("it2", Iterator(I32)), at),
			(rows, at) -> rows.makeEnum(value("circle", Enum(SymbolTable.intern("Shape"))), "Shape", 1, [f], at),
			(rows, at) -> rows.makeEnum(value("none", Enum(SymbolTable.intern("Shape"))), "Shape", 0, [], at),
			(rows, at) -> rows.unary(IrOpcode.EnumIndex, value("index", I32), e, at),
			(rows, at) -> rows.enumField(value("radius", F64), e, 1, 0, at),
			(rows, at) -> rows.store(IrOpcode.NullCheck, [o], 0, at),
			(rows, at) -> rows.unary(IrOpcode.NewArray, value("arrNew", Array(I32)), a, at),
			(rows, at) -> rows.operation(IrOpcode.Select, value("sel", I32), [b, a, a], 0, at),
			(rows, at) -> rows.unaryAux(IrOpcode.FloatUnary, value("sq", F64), f, (IrOpcode.IrFloatUnaryOp.Sqrt:Int),
				at),
			(rows, at) -> rows.binary(IrOpcode.RefEqual, value("refEq", Bool), o, o, at),
			(rows, at) -> rows.unary(IrOpcode.BitCast, value("bc", I64), f, at),
			(rows, at) -> rows.unary(IrOpcode.StringLength, value("strLen", I32), value("strOp", Bytes), at),
			(rows, at) -> rows.binary(IrOpcode.StringByteAt, value("strByte", I32), value("strOp2", Bytes), a, at),
		];
		var terminators:Array<RowWriter> = [
			(rows, at) -> rows.row(IrOpcode.Unreachable, -1, 0, at),
			(rows, at) -> rows.store(IrOpcode.Return, [a], 0, at),
			(rows, at) -> rows.store(IrOpcode.Throw, [d], 0, at),
			(rows, at) -> rows.store(IrOpcode.Rethrow, [d], 0, at),
			(rows, at) -> rows.jump(0, at),
			(rows, at) -> rows.switchOn(a, [3, 4, 5], 6, at)
		];
		var phi = value("phi", I32), rows = new IrBodyBuilder();
		for (argument in [a, b, f, o, d, p, arr, e, closure])
			rows.addArgument(IrValueId.of(rows.value(argument)));
		rows.beginBlock(0);
		rows.phi(phi, [{block: 1, value: a}, {block: 2, value: b}], user);
		for (index in 0...instructions.length)
			instructions[index](rows, index % 3 == 0 ? user : index % 3 == 1 ? other : generated);
		rows.branch(value("condition", Bool), 1, 2, user);
		for (index in 0...terminators.length) {
			rows.beginBlock(1 + index);
			terminators[index](rows, generated);
		}
		// A block left open and one with no rows.
		rows.beginBlock(7);
		rows.plain(IrOpcode.ConstInt, value("pending", I32), 1, user);
		rows.beginBlock(8);
		for (entry in [
			{identity: "local:a", value: a, start: 0, end: 5},
			{identity: "local:phi", value: phi, start: 6, end: 12}
		])
			rows.binding({
				identity: entry.identity,
				name: entry.value.name,
				value: entry.value,
				anchor: compiler.core.SourceAnchor.file("test.hx"),
				scopeStart: entry.start,
				scopeEnd: entry.end
			});
		var fn = IrFunction.ofOwnedBody(rows.finish("Main.probe",
			ClosureAdapter(Function([I32], I32), Function([Dyn], Dyn)), I32,
			true, Keep));
		check(fn);
		var opcodes:Map<Int, Bool> = [], body = fn.body, blockTotal = 9;
		for (row in 0...body.rowLimit())
			opcodes.set(body.opcode(row), true);
		for (opcode in 0...IrOpcode.COUNT)
			if (!opcodes.exists(opcode))
				throw 'The test covers no row with opcode $opcode';
		// A 64-bit constant is a run of its two halves, high first.
		for (row in 0...body.rowLimit())
			if (body.opcode(row) == IrOpcode.ConstInt64)
				expect(body.runLength(row) == 2 && body.auxInt(row, 0) == 0x7FFFFFFF && body.auxInt(row, 1) == -1,
					"64-bit constant halves");
		expect(body.blockCount() == blockTotal, "block count");
		expect(body.blockId(1) == 1 && body.terminatorRow(blockTotal - 2) == -1 && body.firstRow(blockTotal - 1) == -1
			&& body.terminatorRow(blockTotal - 1) == -1, "blocks without terminators");
		var branch = body.terminatorRow(0);
		expect(body.opcode(branch) == IrOpcode.Branch && body.successorCount(branch) == 2
			&& body.successor(branch, 0) == 1
			&& body.successor(branch, 1) == 2, "branch successors");
		var switchRow = body.terminatorRow(6);
		expect(body.opcode(switchRow) == IrOpcode.Switch && body.successorCount(switchRow) == 4
			&& body.successor(switchRow, 2) == 5 && body.successor(switchRow, 3) == 6, "switch successors");
		expect(body.definingRow(IrValueId.of(phi.id)) == 0 && body.definingRow(IrValueId.of(a.id)) == -1,
			"defining rows");
		expect(body.valueName(IrValueId.of(phi.id)) == "phi"
			&& body.valueTypeId(IrValueId.of(a.id)) == body.valueTypeId(IrValueId.of(b.id)), "value columns");
		expect(body.operandCount(0) == 2 && body.operand(0, 1) == IrValueId.of(b.id) && body.auxInt(0, 1) == 2,
			"phi inputs");
		var methodRow = -1, row = body.firstRow(0);
		while (row >= 0 && methodRow < 0) {
			if (body.opcode(row) == IrOpcode.MethodCall)
				methodRow = row;
			row = body.nextRow(row);
		}
		expect(body.symbol(methodRow).name == "get" && body.operand(methodRow, 0) == IrValueId.of(o.id), "method call");
		wideOperands(body);
		edits(body);
		// A function with no blocks and no arguments survives the codec too.
		var empty = IrFunction.ofOwnedBody(new IrBodyBuilder().finish("Main.empty", Ordinary, Void, false, Reachable));
		check(empty);
		sharedTable([fn, empty, fn]);
		#if hl
		compressedBatches(fn, empty);
		#end
		// One value column cannot hold two types: a builder given a value id with a second type refuses it.
		var clash = new IrBodyBuilder(), refused = false;
		clash.value(new IrValue(0, "x", I32));
		try
			clash.value(new IrValue(0, "x", I64))
		catch (_:compiler.core.InternalError)
			refused = true;
		expect(refused, "a value id with two types is refused");
		// The pipeline's body check is its own option, off by default, and implies verification.
		var options = compiler.CompileOptions.fromArguments(["--no-verify-ir", "--check-ir-body"]);
		expect(!new compiler.CompileOptions().checkIrBody, "the body check is off by default");
		bodyPasses();
		expect(options.checkIrBody && options.verifyIr && options.arguments().join(" ") == "--check-ir-body",
			"the body check as a flag");
	}

	// Rows of the functions the passes are tried on.

	static function constInt(out:IrValue, number:Int):RowWriter
		return (rows, at) -> rows.plain(IrOpcode.ConstInt, out, number, at);

	static function constBool(out:IrValue, flag:Bool):RowWriter
		return (rows, at) -> rows.plain(IrOpcode.ConstBool, out, flag ? 1 : 0, at);

	static function constFloat(out:IrValue, number:Float):RowWriter
		return (rows, at) -> rows.constFloat(out, number, at);

	static function binary(opcode:IrOpcode, out:IrValue, left:IrValue, right:IrValue):RowWriter
		return (rows, at) -> rows.binary(opcode, out, left, right, at);

	static function call(out:IrValue, name:String, arguments:Array<IrValue>):RowWriter
		return (rows, at) -> rows.call(IrOpcode.Call, out, null, arguments, symbol(name), at);

	static function nullCheck(receiver:IrValue):RowWriter
		return (rows, at) -> rows.store(IrOpcode.NullCheck, [receiver], 0, at);

	static function fieldGet(out:IrValue, object:IrValue, field:String):RowWriter
		return (rows, at) -> rows.unaryAux(IrOpcode.FieldGet, out, object, symbol(field), at);

	static function fieldSet(object:IrValue, field:String, stored:IrValue):RowWriter
		return (rows, at) -> rows.store(IrOpcode.FieldSet, [object, stored], symbol(field), at);

	static function valueInit(out:IrValue):RowWriter
		return (rows, at) -> rows.plain(IrOpcode.ValueInit, out, 0, at);

	static function phi(out:IrValue, inputs:Array<IrPhiInput>):RowWriter
		return (rows, at) -> rows.phi(out, inputs, at);

	static function returns(result:IrValue):RowWriter
		return (rows, at) -> rows.store(IrOpcode.Return, [result], 0, at);

	static function jump(target:Int):RowWriter
		return (rows, at) -> rows.jump(target, at);

	static function branch(condition:IrValue, whenTrue:Int, whenFalse:Int):RowWriter
		return (rows, at) -> rows.branch(condition, whenTrue, whenFalse, at);

	/** A row written at another position than the others. */
	static function from(reason:String, @:escaping write:RowWriter):RowWriter
		return (rows, _) -> write(rows, IrPosition.generated(reason));

	/** The function `name` of `arguments` and `blocks`, each an id and its rows in order, the compiler generated for a test. */
	static function built(name:String, arguments:Array<IrValue>, result:IrType, blocks:Array<{
		id:Int,
		rows:Array<RowWriter>
	}>):IrFunction {
		var rows = new IrBodyBuilder(), where = IrPosition.generated("body-pass-test");
		for (argument in arguments)
			rows.addArgument(IrValueId.of(rows.value(argument)));
		for (block in blocks) {
			rows.beginBlock(block.id);
			for (write in block.rows)
				write(rows, where);
		}
		return IrFunction.ofOwnedBody(rows.finish(name, Ordinary, result, false, Reachable));
	}

	/**
	 * Runs a pass on a copy of `fn`'s body, which it must change. The edited body keeps a sound layout, and freezes to a compacted
	 * copy with the same rows.
	 */
	static function editsSoundly(what:String, fn:IrFunction,
			bodyPass:(IrBody, compiler.ir.IrPassScratch) -> Bool):IrFunction {
		var scratch = new compiler.ir.IrPassScratch(), body = fn.body.thaw();
		if (!bodyPass(body, scratch))
			throw 'IrBody: the $what test function must change';
		var layout = body.layoutDifference();
		if (layout != null)
			throw 'IrBody: $what left a broken layout: $layout';
		var frozen = body.freeze(true, scratch.bodyBuilder);
		if (frozen == body || !frozen.frozen || frozen.layoutDifference() != null
			|| !IrFunctionStateEquality.sameBodies(body, frozen))
			throw 'IrBody: $what: the frozen body must be a compacted copy equal to the edited one';
		return IrFunction.ofBody(frozen);
	}

	/** A thaw of a frozen body shares its columns until its first edit, which leaves the frozen body as it was. */
	static function sharedThaw(fn:IrFunction):Void {
		var before = IrBodyCodec.encode(fn), frozen = fn.body.freeze(false);
		var copy = frozen.thaw(), untouched = frozen.thaw();
		inline function same(body:IrBody):Bool
			return IrBodyCodec.encode(IrFunction.ofOwnedBody(body)).compare(before) == 0;
		if (copy.edited || !same(untouched))
			throw 'IrBody: a thaw must read as the body it was thawed from';
		copy.removeRow(0, copy.firstRow(0));
		if (!same(frozen) || !same(untouched))
			throw 'IrBody: an edit of a thaw changed the frozen body or another thaw of it';
		if (same(copy))
			throw 'IrBody: the edit of a thaw must change it';
		// Planning an insertion before an overwrite must detach once without recording a semantic edit.
		var planned = frozen.thaw(), first = planned.firstRow(0);
		planned.prepareForAppend();
		var storage = @:privateAccess planned.base;
		expect(!planned.edited && planned.edits == 0 && same(planned), "append preparation preserves the body");
		planned.setAux(first, planned.aux(first));
		planned.prepareForAppend();
		var addedValue = planned.newValue("", planned.typeId(I32));
		planned.beginRow();
		var made = planned.endRow(IrOpcode.ConstInt, addedValue, 42, planned.position(first));
		planned.linkBefore(0, first, made);
		var after = @:privateAccess planned.base;
		expect(storage == after && planned.layoutDifference() == null && same(frozen),
			"overwrite and append share one copy");
		planned.release();
		// Grow through several row and value capacities, including a partial final opcode word.
		var expanded = frozen.thaw(), firstRow = expanded.firstRow(0), where = expanded.position(firstRow);
		for (index in 0...128) {
			var output = expanded.newValue("", expanded.typeId(I32));
			expanded.beginRow();
			var added = expanded.endRow(IrOpcode.ConstInt, output, index, where);
			expanded.linkBefore(0, firstRow, added);
			var words = @:privateAccess expanded.capacity(IrBody.ROW_DATA);
			var codes = @:privateAccess expanded.capacity(IrBody.OPCODES);
			var stride = @:privateAccess IrBody.ROW_STRIDE;
			expect(words % stride == 0 && codes * stride >= words, "each reserved row has an opcode slot");
		}
		expect(expanded.freeze(false).layoutDifference() == null, "packing after repeated row growth");
		// Hold several growing thaws at once, then recycle their blocks while keeping the packed copies.
		var kept:Array<IrBody> = [];
		for (round in 0...3) {
			var growing:Array<IrBody> = [];
			for (index in 0...6) {
				var body = frozen.thaw();
				for (_ in 0...index * 8)
					body.newValue("extra", body.typeId(F64));
				var first = body.firstRow(0), made = body.newValue("made", body.typeId(I32));
				body.beginRow();
				var row = body.endRow(IrOpcode.ConstInt, made, round * 6 + index, body.position(first));
				body.linkBefore(0, first, row);
				growing.push(body);
			}
			for (body in growing)
				kept.push(body.freeze(false));
		}
		for (index in 0...kept.length) {
			var body = kept[index];
			expect(body.aux(body.firstRow(0)) == index && body.valueLimit() == frozen.valueLimit() + 1 + (index % 6) * 8
				&& body.layoutDifference() == null, "growing and packing thaws keeps their columns independent");
		}
		expect(same(frozen) && same(untouched), "reusing edit blocks leaves shared columns alone");
	}

	/**
	 * Rows made or copied here and linked before, after or into new blocks; a block's tail moved to another. The layout stays
	 * sound and the rows are where they were linked.
	 */
	static function construction(body:IrBody):Void {
		var where = IrPosition.generated("construction-test"), int = body.typeId(I32);
		var made = body.newValue("made", int);
		body.beginRow();
		var row = body.endRow(IrOpcode.ConstInt, made, 42, where);
		var first = body.firstRow(0);
		body.linkBefore(0, body.nextRow(first), row);
		expect(body.nextRow(first) == row && body.definingRow(made) == row && body.layoutDifference() == null,
			"linking a made row");
		var sum = body.newValue("sum", int);
		body.beginRow();
		body.pushOperand(made);
		body.pushOperand(made);
		var add = body.endRow(IrOpcode.Add, sum, 0, where);
		body.linkAfter(0, row, add);
		var values = [for (_ in 0...body.valueLimit()) -1];
		var copiedValue = body.newValue("copied", int);
		values[sum] = copiedValue;
		var copy = body.copyRow(body, add, values);
		var count = body.blockCount();
		body.addBlock(count, 99);
		body.linkAfter(count, -1, copy);
		expect(body.operand(copy, 0) == made && body.output(copy) == copiedValue && body.firstRow(count) == copy
			&& body.layoutDifference() == null, "copying a row into a new block");
		var moved = body.nextRow(add);
		body.moveTail(0, moved, count);
		expect(body.nextRow(add) == -1 && body.lastRow(0) == add && body.nextRow(copy) == moved
			&& body.layoutDifference() == null, "moving a block's tail");
		var kept = 0;
		row = body.firstRow(0);
		while (row >= 0) {
			kept++;
			row = body.nextRow(row);
		}
		expect(kept == 3 && body.terminatorRow(0) == -1 && body.blockId(count) == 99 && body.terminatorRow(count) >= 0,
			"the rows are where they were linked");
	}

	/** Grow past the inline count, then cross back on a copy while the frozen source keeps its range. */
	static function wideOperands(source:IrBody):Void {
		var body = source.thaw(), row = body.firstRow(0);
		// Exercise the offset boundary without allocating a multi-million-operand body.
		@:privateAccess {
			var limit = 1 << 23;
			expect(IrBody.packRange(limit - 1, limit - 1 + 255) == 0x7FFFFFFF, "last inline range");
			var wide = body.rangeWord(limit, limit + 1);
			expect(wide < 0 && body.rangeStart(wide) == limit && body.rangeCount(wide) == 1, "wide offset");
		}
		for (i in 2...257)
			body.addPhiInput(row, 1 + i % 2, body.argument(i % 2));
		expect(body.operandCount(row) == 257 && body.operand(row, 255) == body.argument(1), "wide phi");
		var frozen = body.freeze(true);
		check(IrFunction.ofOwnedBody(frozen));
		for (copy in [frozen.thaw(), IrBodyBuilder.copy(frozen)]) {
			var first = copy.firstRow(0);
			copy.beginTrial(new IrBodyTrial());
			copy.beginRow();
			for (_ in 0...256)
				copy.pushOperand(copy.argument(0));
			var trial = copy.endRow(IrOpcode.Call, IrValueId.of(-1), symbol("trial"), copy.position(first));
			expect(copy.operandCount(trial) == 256, "wide trial");
			copy.rollback();
			expect(copy.operandCount(first) == 257 && copy.rowLimit() == trial, "wide rollback");
			copy.removePhiInput(first, 0);
			expect(copy.operandCount(first) == 256 && copy.operand(first, 0) == copy.argument(1), "wide copy");
			copy.removePhiInput(first, 0);
			expect(copy.operandCount(first) == 255 && copy.layoutDifference() == null, "inline again");
		}
		expect(frozen.operandCount(frozen.firstRow(0)) == 257, "wide original unchanged");
	}

	/** Edits keep the layout sound and say what changed; a frozen body refuses them; a thawed copy takes them. */
	static function edits(source:IrBody):Void {
		var body = source.thaw();
		var last = body.lastRow(0), before = body.previousRow(last);
		var removedOutput = body.output(before);
		body.removeRow(0, before);
		expect(body.previousRow(last) != before && body.definingRow(removedOutput) == -1
			&& body.layoutDifference() == null,
			"removing a row");
		body.addPhiInput(body.firstRow(0), 7, body.argument(0));
		expect(body.operandCount(body.firstRow(0)) == 3 && body.auxInt(body.firstRow(0), 2) == 7
			&& body.layoutDifference() == null, "adding a phi input moves its runs");
		body.removePhiInput(body.firstRow(0), 0);
		expect(body.operandCount(body.firstRow(0)) == 2 && body.auxInt(body.firstRow(0), 0) == 2,
			"removing a phi input");
		var blocks = body.blockCount();
		body.removeBlock(blocks - 1);
		expect(body.blockCount() == blocks - 1 && body.layoutDifference() == null, "removing a block");
		// A renamed thaw of an edited body must match compacting and then copying under the new signature.
		var builder = new IrBodyBuilder(), result = body.typeId(Void);
		var expected = IrBodyBuilder.copyAs(IrBodyBuilder.compact(body, builder), "clone", GeneratedHelper, result,
			!body.inlineHint, Keep, builder, body.nonNullMask);
		var clone = body.thawAs("clone", GeneratedHelper, result, !body.inlineHint, Keep, builder);
		expect(!clone.frozen && !clone.edited && clone.layoutDifference() == null
			&& IrFunctionStateEquality.sameBodies(expected, clone), "renamed thaw compacts under the new signature");
		var originalLimit = body.valueLimit();
		var added = clone.newValue("cloneOnly", body.typeId(I32));
		expect(body.valueLimit() == originalLimit && body.newValue("sourceOnly", body.typeId(I32)) == added
			&& clone.valueName(added) == "cloneOnly" && body.valueName(added) == "sourceOnly",
			"renamed thaw and source own their edits");
		var dropped = body.thaw();
		dropped.removeRow(0, dropped.previousRow(dropped.lastRow(0)));
		expect(dropped.freeze(false) == dropped && dropped.frozen, "a body the compile drops freezes as it is");
		sharedCopiesOfEdited(dropped);
		var frozen = body.freeze(true);
		expect(frozen != body && frozen.frozen && frozen.layoutDifference() == null
			&& IrFunctionStateEquality.sameBodies(body, frozen), "freezing a retained body compacts");
		var refused = false;
		try
			frozen.setAux(frozen.firstRow(0), 0)
		catch (_:compiler.core.InternalError)
			refused = true;
		expect(refused, "a frozen body refuses edits");
		construction(source.thaw());
		var shared = source.freeze(true),
			row = shared.firstRow(0),
			aux = shared.aux(row),
			changed = shared.withAuxes([row], [aux + 1]);
		expect(changed.frozen && changed.aux(row) == aux + 1 && shared.aux(row) == aux
			&& changed.opcode(row) == shared.opcode(row),
			"a body that shares columns but for its auxiliary fields");
		var unedited = source.thaw();
		expect(unedited.freeze(true) == unedited, "freezing an unedited body keeps it");
		renumbering(source.thaw());
	}

	/** A frozen body an edit left an unlinked row in: the copies sharing its columns are still edited, and survive the codec. */
	static function sharedCopiesOfEdited(dropped:IrBody):Void {
		var row = dropped.firstRow(0),
			copies = [
				dropped.withAuxes([row], [dropped.aux(row)]),
				dropped.withRetention(dropped.retention)
			];
		for (copy in copies) {
			expect(copy != dropped && copy.frozen && copy.edited
				&& copy.instructionCount() == dropped.instructionCount(),
				"a copy sharing an edited body's columns is edited");
			var restored = IrBodyCodec.decode(IrBodyCodec.encode(IrFunction.ofBody(copy))).encodedBody();
			expect(restored.instructionCount() == dropped.instructionCount()
				&& IrFunctionStateEquality.sameBodies(dropped, restored), "such a copy survives the codec");
		}
	}

	/** A body renumbered (`IrBodyBuilder.renumbered`) names its arguments first, then each row's output in row order. */
	static function renumbering(body:IrBody):Void {
		// A value made now takes the next id, above every other, though its row goes first.
		var first = body.firstRow(0);
		while (body.opcode(first) == IrOpcode.Phi)
			first = body.nextRow(first);
		var made = body.newValue("made", body.typeId(I32));
		body.beginRow();
		body.linkBefore(0, first, body.endRow(IrOpcode.ConstInt, made, 3, body.position(first)));
		var renumbered = IrBodyBuilder.renumbered(body), next = 0, ordered = true, named = false;
		for (index in 0...renumbered.argumentCount())
			ordered = ordered && (renumbered.argument(index):Int) == next++;
		for (block in 0...renumbered.blockCount()) {
			var row = renumbered.firstRow(block);
			while (row >= 0) {
				var output = renumbered.output(row);
				if (output.exists() && (output:Int) >= renumbered.argumentCount()) {
					ordered = ordered && (output:Int) == next++;
					named = named || renumbered.valueName(output) == "made"
						&& (output:Int) < renumbered.valueLimit() - 1;
				}
				row = renumbered.nextRow(row);
			}
		}
		expect(ordered && named && renumbered.layoutDifference() == null,
			"renumbering names values in the order they first appear");
		expect(renumbered.instructionCount() == body.instructionCount()
			&& IrFunctionStateEquality.sameBodies(renumbered, IrBodyBuilder.renumbered(renumbered)),
			"renumbering keeps every row and is stable");
	}

	/** Folding a shared body must preserve the original and link each replacement as its value's definition. */
	static function sharedConstantFolding():Void {
		for (merge in [false, true]) {
			nextId = 0;
			var condition = value("condition", Bool), a = value("a", I32), b = value("b", I32), out = value("out", I32);
			var fn = merge ? built("Main.merge", [condition], I32, [
				{id: 0, rows: [branch(condition, 1, 2)]},
				{id: 1, rows: [constInt(a, 42), jump(3)]},
				{id: 2, rows: [constInt(b, 42), jump(3)]},
				{id: 3, rows: [phi(out, [{block: 1, value: a}, {block: 2, value: b}]), returns(out)]}
			]) : built("Main.sum", [condition], I32, [
				{id: 0, rows: [constInt(a, 20), constInt(b, 22), binary(IrOpcode.Add, out, a, b), returns(out)]}
			]);
			var frozen = fn.body.freeze(true), before = IrBodyCodec.encode(fn), body = frozen.thaw();
			var fold = new compiler.ir.passes.cleanup.IrSccp();
			expect(fold.analyze(body) > 0 && fold.apply(body, new compiler.ir.IrPassScratch()), "fold shared value");
			var row = body.definingRow(IrValueId.of(out.id));
			expect(row >= 0 && body.opcode(row) == IrOpcode.ConstInt && body.aux(row) == 42
				&& body.layoutDifference() == null && body.freeze(true).layoutDifference() == null,
				"folded constant defines the original output");
			expect(IrBodyCodec.encode(fn).compare(before) == 0, "folding preserves the shared input");
		}
	}

	/** A native concat that fits a single call keeps its row. Longer and portable calls still split. */
	static function concatLowering():Void {
		for (profile in [compiler.ir.pipeline.TargetProfile.hashLink, compiler.ir.pipeline.TargetProfile.wasm]) {
			for (count in [2, 3, 8, 9]) {
				nextId = 0;
				var parts = [for (i in 0...count) value("part" + i, Bytes)], out = value("out", Bytes);
				var fn = built("main", parts, Bytes, [
					{id: 0, rows: [call(out, "__string_concat", parts), returns(out)]}
				]);
				var original = fn.freezeBody(), program = new IrProgram("main");
				program.functions = [fn];
				var pass = new compiler.ir.passes.IrTargetLowering(profile, compiler.ir.IrProgramIndex.of(program),
					false);
				var lowered = pass.transform(fn, 0, new compiler.ir.reuse.IrFactReader(pass, null, null)).body;
				var row = lowered.definingRow(IrValueId.of(out.id));
				var single = profile.nativeStringFastPaths && count <= 8;
				var target = single && count > 2 ? "__string_concat" + count : "__string_concat";
				expect(lowered.symbol(row).name == target && lowered.layoutDifference() == null,
					"concat target and layout");
				if (single) {
					expect(lowered.rowLimit() == original.rowLimit() && lowered.operandCount(row) == count,
						"reuse concat row");
					for (i in 0...count)
						expect(lowered.operand(row, i) == IrValueId.of(parts[i].id), "concat operand order");
				} else
					expect(lowered.operandCount(row) == 2, "pairwise concat tail");
				expect(original.symbol(original.firstRow(0)).name == "__string_concat", "preserve frozen concat");
			}
		}
	}

	/** Literal boxes match their creation whether the defining block is visited first or last. */
	static function literalLowering():Void {
		for (forward in [false, true]) {
			nextId = 0;
			var object = value("object", Obj(SymbolTable.intern("runtime.DynamicObject"))), boxed = value("boxed", Dyn);
			var create = call(object, compiler.core.StdlibNames.DYNAMIC_OBJECT_CREATE, []);
			var box:RowWriter = (rows, at) -> rows.unary(IrOpcode.ToDyn, boxed, object, at);
			var fn = built("main", [], Dyn, forward ? [
				{id: 0, rows: [jump(2)]},
				{id: 1, rows: [box, returns(boxed)]},
				{id: 2, rows: [create, jump(1)]}
			] : [{
				id: 0,
				rows: [create, box, returns(boxed)]
			}]);
			var original = fn.freezeBody(), program = new IrProgram("main");
			program.functions = [fn];
			var pass = new compiler.ir.passes.IrTargetLowering(compiler.ir.pipeline.TargetProfile.hashLink,
				compiler.ir.IrProgramIndex.of(program), false);
			var body = pass.transform(fn, 0, new compiler.ir.reuse.IrFactReader(pass, null, null)).body;
			var made = body.firstRow(forward ? 2 : 0), ret = body.lastRow(forward ? 1 : 0);
			expect(body.symbol(made).name == "__reflect_dynamic_object" && body.operand(ret, 0) == body.output(made)
				&& body.layoutDifference() == null, "literal returns the native object directly");
			expect(original.symbol(made).name == compiler.core.StdlibNames.DYNAMIC_OBJECT_CREATE,
				"preserve literal input");
		}
	}

	/** Boxing an Int, Int64, or Float for `__std_string` lowers directly to its unboxed native formatter when enabled. */
	static function numericTextLowering():Void {
		for (profile in [compiler.ir.pipeline.TargetProfile.hashLink, compiler.ir.pipeline.TargetProfile.portable]) {
			for (spec in [
				{type: I32, expected: "__string_from_int"},
				{type: I64, expected: "__int64_to_string"},
				{type: F64, expected: "__string_from_f64"}
			]) {
				nextId = 0;
				var input = value("input", spec.type), boxed = value("boxed", Dyn), out = value("out", Bytes);
				var box:RowWriter = (rows, at) -> rows.unary(IrOpcode.ToDyn, boxed, input, at);
				var fn = built("main", [input], Bytes, [
					{id: 0, rows: [box, call(out, "__std_string", [boxed]), returns(out)]}
				]);
				var original = fn.freezeBody(), program = new IrProgram("main");
				program.functions = [fn];
				var pass = new compiler.ir.passes.IrTargetLowering(profile, compiler.ir.IrProgramIndex.of(program),
					false);
				var lowered = pass.transform(fn, 0, new compiler.ir.reuse.IrFactReader(pass, null, null)).body;
				var row = lowered.definingRow(IrValueId.of(out.id));
				if (profile.nativeStringFastPaths) {
					expect(lowered.symbol(row).name == spec.expected
						&& lowered.operand(row, 0) == IrValueId.of(input.id)
						&& lowered.layoutDifference() == null, 'direct ${spec.expected} lowering');
				} else {
					expect(lowered.symbol(row).name == "__std_string"
						&& lowered.operand(row, 0) == IrValueId.of(boxed.id), "preserve boxed __std_string");
				}
				expect(original.symbol(original.definingRow(IrValueId.of(out.id))).name == "__std_string",
					"preserve frozen __std_string");
			}
		}
	}

	static function bodyPasses():Void {
		sharedConstantFolding();
		concatLowering();
		literalLowering();
		numericTextLowering();
		nextId = 0;
		var condition = value("condition", Bool),
			x = value("x", I32),
			dead = value("dead", I32),
			deadSum = value("deadSum", I32),
			kept = value("kept", I32);
		expect(editsSoundly("dead pure values", built("Main.dead", [condition, x], I32, [
			{
				id: 0,
				rows: [
					constInt(dead, 1),
					binary(IrOpcode.Add, deadSum, dead, x),
					binary(IrOpcode.Add, kept, x, x),
					returns(kept)
				]
			}
		]), (body, scratch) -> compiler.ir.passes.cleanup.IrDeadPureValues.runBody(body,
			scratch)).body.instructionCount() == 1,
			"dead pure values leave the one used");
		editsSoundly("jump threading", built("Main.bridges", [condition, x], I32, [
			{id: 0, rows: [branch(condition, 1, 2)]},
			{id: 1, rows: [jump(3)]},
			{id: 2, rows: [jump(4)]},
			{id: 4, rows: [jump(3)]},
			{id: 3, rows: [returns(x)]}
		]), (body, scratch) -> compiler.ir.passes.cleanup.IrJumpThreading.runBody(body, scratch));
		var yes = value("yes", Bool),
			no = value("no", Bool),
			joined = value("joined", Bool),
			one = value("one", I32),
			two = value("two", I32);
		editsSoundly("constant branches", built("Main.constants", [condition, x], I32, [
			{id: 0, rows: [branch(condition, 1, 2)]},
			{id: 1, rows: [constBool(yes, true), jump(3)]},
			{id: 2, rows: [constBool(no, false), jump(3)]},
			{id: 3, rows: [phi(joined, [{block: 1, value: yes}, {block: 2, value: no}]), branch(joined, 4, 5)]},
			{id: 4, rows: [constInt(one, 1), returns(one)]},
			{id: 5, rows: [constInt(two, 2), returns(two)]}
		]), (body, scratch) -> compiler.ir.passes.cleanup.IrJumpThreading.threadConstantBranchesBody(body, scratch));
		var area = value("area", compiler.ir.passes.scalars.IrHlFrameStorage.AREA),
			size = value("size", I32),
			offset = value("offset", I32),
			stored = value("stored", Void),
			loaded = value("loaded", I32);
		expect(editsSoundly("result area promotion", built("Main.area", [condition, x], I32, [
			{
				id: 0,
				rows: [
					constInt(size, 8),
					constInt(offset, 0),
					call(area, compiler.ir.passes.scalars.IrHlFrameStorage.RESULT_AREA, [size]),
					call(stored, compiler.ir.passes.scalars.IrHlFrameStorage.AREA_STORE, [area, offset, x]),
					call(loaded, compiler.ir.passes.scalars.IrHlFrameStorage.AREA_LOAD, [area, offset]),
					returns(loaded)
				]
			}
		]), (body, _) -> compiler.ir.passes.scalars.IrResultAreaPromotion.runBody(body)).body.instructionCount() == 2,
			"a promoted result area leaves only its constants");
		var receiver = value("receiver", Obj(SymbolTable.intern("Point")));
		expect(editsSoundly("receiver check elision", built("Main.checks", [condition, x, receiver], I32, [
			{id: 0, rows: [nullCheck(receiver), jump(1)]},
			{id: 1, rows: [nullCheck(receiver), returns(x)]}
		]), (body, scratch) -> compiler.ir.passes.cleanup.IrReceiverCheckElision.runBody(body,
			scratch)).body.instructionCount() == 1,
			"the second receiver check goes");
		var point = value("point", Obj(SymbolTable.intern("Point"))), reloaded = value("reloaded", I32);
		expect(editsSoundly("load-store forwarding", built("Main.fields", [condition, x, point], I32, [
			{id: 0, rows: [fieldSet(point, "x", x), fieldGet(reloaded, point, "x"), returns(reloaded)]}
		]), (body, scratch) -> compiler.ir.passes.cleanup.IrLoadStoreForwarding.runBody(body, null,
			scratch)).body.instructionCount() == 1,
			"the reload is forwarded");
		var real = value("real", F64), two = value("two", F64), half = value("half", F64);
		editsSoundly("strength reduction", built("Main.halve", [real], F64, [
			{id: 0, rows: [constFloat(two, 2.0), binary(IrOpcode.Div, half, real, two), returns(half)]}
		]), (body, scratch) -> compiler.ir.passes.cleanup.IrStrengthReduction.runBody(body));
		scalarReplacement();
		copyElision();
		var shared = value("shared", F64);
		sharedThaw(built("Main.shared", [real], F64, [
			{id: 0, rows: [constFloat(two, 2.0), binary(IrOpcode.Div, shared, real, two), returns(shared)]}
		]));
	}

	static function field(name:String, type:IrType, ?nativeSize:Int):IrObjectField
		return nativeSize == null ? {name: name, type: type} : {
			name: name,
			type: type,
			nativeLayout: {
				offset: 0,
				size: nativeSize,
				alignment: nativeSize,
				signed: true,
				inlineRecord: false
			}
		};

	static function object(name:String, isValue:Bool, fields:Array<IrObjectField>):IrObject
		return {
			name: name,
			isValue: isValue,
			base: null,
			interfaces: [],
			fields: fields,
			methods: []
		};

	/**
	 * The scalar replacement stage on bodies (what it makes is tested as text, tests/ir/scalar-replacement): it changes a
	 * function into one that is its body, edited in place when the stage owns it, as `runBody` edits a copy; and it gives back a
	 * function it leaves as it was as the same object.
	 */
	static function scalarReplacement():Void {
		nextId = 0;
		var objects = compiler.ir.IrObjectTable.of([
			"Pair" => object("Pair", true, [field("x", I32), field("y", I32)]),
			"Holder" => object("Holder", false, [field("pair", Obj(SymbolTable.intern("Pair")))])
		]);
		var holder = value("holder", Obj(SymbolTable.intern("Holder"))),
			pair = value("pair", Obj(SymbolTable.intern("Pair"))),
			x = value("x", I32);
		var construct = built("Main.construct", [holder, x], I32, [
			{id: 0, rows: [valueInit(pair), fieldSet(pair, "x", x), fieldSet(holder, "pair", pair), returns(x)]}
		]);
		var scratch = new compiler.ir.IrPassScratch(), expected = construct.body.thaw();
		if (!compiler.ir.passes.scalars.IrScalarReplacement.runBody(expected, objects, scratch, false, true))
			throw "IrBody: the scalar replacement test function must change";
		var result = compiler.ir.passes.scalars.IrScalarReplacement.rewriteBody(construct, objects, scratch, false,
			true),
			body = result.body;
		if (result == construct || body.layoutDifference() != null)
			throw "IrBody: the scalar replacement stage must give a function that is its body";
		if (!body.frozen && construct.body != body)
			throw "IrBody: the scalar replacement stage must edit the body it owns in place";
		if (compiler.ir.IrText.printBody(IrBodyBuilder.renumbered(body))
			!= compiler.ir.IrText.printBody(IrBodyBuilder.renumbered(expected)))
			throw "IrBody: the scalar replacement stage differs from the pass on a body";
		var unchanged = built("Main.unchanged", [], Void, [{id: 0, rows: [returns(value("nothing", Void))]}]);
		if (compiler.ir.passes.scalars.IrScalarReplacement.rewriteBody(unchanged, objects, scratch, false, true)
			!= unchanged)
			throw "IrBody: the scalar replacement stage must give back a function it does not change";
	}

	/** A value copy passed to a callee that only reads it is replaced by its source, and the callee is consulted. */
	static function copyElision():Void {
		nextId = 0;
		var parameter = value("parameter", Obj(SymbolTable.intern("Pair"))), field = value("field", I32);
		var reader = built("Main.reader", [parameter], I32, [{
			id: 0,
			rows: [fieldGet(field, parameter, "x"), returns(field)]
		}]);
		var source = value("source", Obj(SymbolTable.intern("Pair"))),
			copy = value("copy", Obj(SymbolTable.intern("Pair"))),
			fed = value("fed", I32),
			result = value("result", I32);
		var fn = built("Main.copies", [source], I32, [
			{
				id: 0,
				rows: [
					from("value-copy", valueInit(copy)),
					fieldGet(fed, source, "x"),
					fieldSet(copy, "x", fed),
					call(result, "Main.reader", [copy]),
					returns(result)
				]
			}
		]);
		var callees = new KnownCallees(["Main.reader" => reader.body]);
		expect(compiler.ir.passes.cleanup.IrCopyElision.hasCopiesBody(fn.body)
			&& !compiler.ir.passes.cleanup.IrCopyElision.hasCopiesBody(reader.body), "finding value copies");
		var elided = editsSoundly("copy elision", fn,
			(body, scratch) -> compiler.ir.passes.cleanup.IrCopyElision.runBody(body, callees, scratch));
		expect(!compiler.ir.passes.cleanup.IrCopyElision.hasCopiesBody(elided.body)
			&& callees.consulted.indexOf("Main.reader") >= 0, "copy elision passes the source and consults the callee");
	}

	/** `fn`'s body has a sound layout and survives the codec. */
	static function check(fn:IrFunction):Void {
		var layout = fn.body.layoutDifference();
		if (layout != null)
			throw 'The layout of ${fn.name} is broken: $layout';
		var decoded = IrBodyCodec.decode(IrBodyCodec.encode(fn)),
			difference = IrFunctionStateEquality.difference(fn, decoded);
		if (difference != null)
			throw 'The codec changed ${fn.name}: $difference';
	}

	#if hl
	/** Mix already known bodies with ones requiring a retry, then cross the batch boundary.
	 * Payloads must stay in input order even when workers roll over their output slabs. */
	static function compressedBatches(fn:IrFunction, empty:IrFunction):Void {
		var table = IrIdentityWriter.shared(),
			output = @:privateAccess new compiler.query.QueryStore.QueryStoreWriter();
		var count = @:privateAccess IrBodyCodec.PARALLEL_BATCH_SIZE + 1;
		var bodies = [for (i in 0...count)(i % 3 == 0 ? empty : fn).encodedBody()];
		@:privateAccess IrBodyCodec.writeSharedCompressedParallel(bodies, table, output, 3);
		var input =
			@:privateAccess compiler.query.QueryStore.QueryStoreReader.open(@:privateAccess output.finish([]).bytes());
		if (input == null)
			throw "invalid compressed IR store";
		var identities = IrIdentityReader.of(table.toBytes());
		var first:Array<std.bytes.Bytes> = [];
		for (i in 0...count) {
			var size = input.int(), payload = input.bytes(), kind = i % 3 == 0 ? 0 : 1;
			if (i < 2) {
				first.push(payload);
				var raw = size == 0 ? payload : std.compression.Lz4Block.decompress(payload, 0, payload.length, size);
				var decoded = IrFunction.ofBody(IrBodyCodec.decodeShared(raw, identities));
				expect(IrFunctionStateEquality.difference(kind == 0 ? empty : fn, decoded) == null,
					"compressed IR round trip");
			} else
				expect(payload.compare(first[kind]) == 0, "compressed IR payload order");
		}
	}
	#end

	/**
	 * Bodies written against one identity table, which is written once beside them, read back as they were through one reader of
	 * it; neither form is read as the other.
	 */
	static function sharedTable(functions:Array<IrFunction>):Void {
		var table = IrIdentityWriter.shared(),
			output = @:privateAccess new compiler.query.QueryStore.QueryStoreWriter();
		for (fn in functions)
			IrBodyCodec.writeShared(fn.encodedBody(), table, output);
		var input =
			@:privateAccess compiler.query.QueryStore.QueryStoreReader.open(@:privateAccess output.finish([]).bytes());
		if (input == null)
			throw "a store of shared bodies does not open";
		var written = [for (_ in functions) input.bytes()], identities = IrIdentityReader.of(table.toBytes());
		for (index in 0...functions.length) {
			var difference = IrFunctionStateEquality.difference(functions[index],
				IrFunction.ofBody(IrBodyCodec.decodeShared(written[index], identities)));
			if (difference != null)
				throw 'A shared identity table changed ${functions[index].name}: $difference';
		}
		expect(written[0].compare(written[2]) == 0 && written[0].length < IrBodyCodec.encode(functions[0]).length,
			"a body naming a shared table is the same bytes each time, and smaller");
		var refusals:Array<() -> Void> = [
			() -> IrBodyCodec.decodeBody(written[0]),
			() -> IrBodyCodec.decodeShared(IrBodyCodec.encode(functions[0]), identities),
			() -> IrIdentityReader.of(IrBodyCodec.encode(functions[0]))
		];
		for (refused in refusals) {
			var threw = false;
			try
				refused()
			catch (_:compiler.core.InternalError)
				threw = true;
			expect(threw, "a body and an identity table are not read as each other");
		}
	}

	static function expect(condition:Bool, what:String):Void
		if (!condition)
			throw 'IrBody: $what';
}

/** Callees for copy elision: the bodies given, no methods, and each name consulted. */
class KnownCallees implements compiler.ir.passes.cleanup.IrCopyElision.IrCopyElisionCallees {
	final bodies:Map<String, IrBody>;
	public final consulted:Array<String> = [];

	public function new(bodies:Map<String, IrBody>)
		this.bodies = bodies;

	public function bodyOf(name:String):Null<IrBody>
		return bodies.get(name);

	public function resolveMethod(receiver:IrType, method:String):Null<String>
		return null;

	public function consult(name:String):Void
		consulted.push(name);
}
