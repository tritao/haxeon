import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrPosition;
import compiler.ir.IrVerifier;
import compiler.ir.passes.enums.IrEnumTagLowering;
import compiler.ir.passes.enums.IrEnumTagStorage;
import runtime.ValueText;

/** Tag storage rewrites only the values and escapes that change representation. */
@:access(compiler.ir.passes.enums.IrInlineEnumEligibility)
class EnumTagRewriteMain {
	static function plain(name:String, index:Int):IrFunction {
		var b = new IrBuilder();
		b.returnValue(b.add(b.constInt(index), b.constInt(42)));
		return b.finish(name, I32, Ordinary);
	}

	/** The operation of the first row of `fn` and the value ids it defines and reads, to compare across an edit. */
	static function firstShape(fn:IrFunction):String {
		var body = fn.body, row = body.firstRow(0);
		return body.opcode(row).name() + " " + body.output(row) + " "
			+ [for (index in 0...body.operandCount(row)) body.operand(row, index)].join(",");
	}

	static function main():Void {
		for (size in [1000, 4000]) {
			var p = new IrProgram("plain0"), originals = [for (i in 0...size) plain("plain" + i, i)];
			p.enums = [{name: "Mode", cases: [{name: "Off", params: []}, {name: "On", params: []}]}];
			p.functions = originals.copy();
			var b = new IrBuilder(),
				mode = b.argument("mode", Enum(SymbolTable.intern("Mode"))),
				number = b.argument("number", I32);
			b.add(number, b.constInt(1));
			b.returnValue(mode);
			var mixed = b.finish("mixed", Enum(SymbolTable.intern("Mode")), Ordinary),
				scalar = firstShape(mixed);
			p.functions.push(mixed);
			var descriptor = new IrBuilder();
			descriptor.returnValue(descriptor.typeValue(Function([Enum(SymbolTable.intern("Mode"))],
				Array(Enum(SymbolTable.intern("Mode"))))));
			p.functions.push(descriptor.finish("descriptor", TypeRef, Ordinary));
			var escape = new IrBuilder(), input = escape.argument("mode", Enum(SymbolTable.intern("Mode")));
			escape.constInt(7);
			escape.call("accept", [input], Void);
			escape.returnValue(escape.constInt(42));
			p.functions.push(escape.finish("escape", I32, Ordinary));
			p.natives = [{name: "accept", library: "test", symbol: "accept", arguments: [Dyn], result: Void}];

			IrEnumTagLowering.run(p);
			for (i in 0...size) if (p.functions[i]
				!= originals[i]) throw "An unrelated numeric function was copied by tag lowering";
			// The changed function is its body edited: the unaffected value and instruction stay as they were.
			var changed = p.functions[size];
			if (changed == mixed || changed.arguments[1].id != number.id
				|| !IrVerifier.sameType(changed.arguments[1].type, I32)
				|| firstShape(changed) != scalar
				|| !IrVerifier.sameType(changed.arguments[0].type, EnumTag(SymbolTable.intern("Mode"))))
				throw "Tag lowering changed unaffected values or failed to rewrite the changed argument";
			var described = p.functions[size + 1].body, descriptorRow = described.firstRow(0);
			if (described.opcode(descriptorRow) != compiler.ir.IrOpcode.TypeValue)
				throw "Missing descriptor";
			if (!IrVerifier.sameType(described.typeOperand(descriptorRow),
				Function([EnumTag(SymbolTable.intern("Mode"))], Array(EnumTag(SymbolTable.intern("Mode"))))))
				throw "A descriptor-only tag use was skipped";
			IrEnumTagLowering.escapes(p);
			IrVerifier.verify(p);
			var escaped = p.functions[size + 2],
				count = p.functions.length,
				before = escaped.body;
			IrEnumTagLowering.escapes(p);
			if (p.functions.length != count) throw "Repeated escape lowering duplicated helpers";
			if (p.functions[size + 2] != escaped || escaped.body != before)
				throw "An already-lowered escape was rebuilt";
			if (new compiler.ir.inspect.IrInterpreter(p).run() != 42)
				throw "Selective rewriting changed unrelated execution";
		}

		// An arbitrary number of nominal tags must not enlarge the payload escape graph.
		var tagProgram = new IrProgram("main");
		tagProgram.functions = [plain("main", 0)];
		tagProgram.enums = [for (index in 0...4096)
			{
				name: "Tag" + index, cases: [{name: "Only", params: []}]
			}];
		tagProgram.enums.push({name: "Payload", cases: [{name: "Some", params: [I32]}]});
		var planner = new compiler.ir.passes.enums.IrInlineEnumLayout(tagProgram.enums, [], 64,
			compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget.HashLink);
		var eligibility = new compiler.ir.passes.enums.IrInlineEnumEligibility(tagProgram, planner);
		if (eligibility.words != 1 || eligibility.allowed.exists("Tag0") || !eligibility.allowed.exists("Payload"))
			throw "Payload-free tags entered the payload escape graph";
		tagProgram.enums.pop();
		eligibility = new compiler.ir.passes.enums.IrInlineEnumEligibility(tagProgram, planner);
		if (eligibility.words != 0 || eligibility.allowed.keys().hasNext())
			throw "A tags-only program needs no payload eligibility scan";

		var edge = new IrValue(10, "edge", EnumTag(SymbolTable.intern("Missing"))),
			output = new IrValue(11, "phi", I32);
		var bad = new IrBuilder();
		bad.rowsIn(bad.currentBlock()).phi(output, [{block: 0, value: edge}], IrPosition.generated("test"));
		bad.returnValue(bad.constInt(42));
		var malformed = new IrProgram("main");
		malformed.functions = [bad.finish("main", I32, Ordinary)];
		var message = "";
		try
			IrEnumTagStorage.verifyFunction(malformed.functions[0], name -> false)
		catch (error:Dynamic)
			message = ValueText.of(error);
		if (!message.contains('requires a payload-free enum "Missing"'))
			throw "Allocation-free verification skipped an invalid phi edge type";
		println("PASS: 1,000/4,000 unrelated functions retain their IR; escapes are stable; descriptor and phi checks remain complete");
	}
}
