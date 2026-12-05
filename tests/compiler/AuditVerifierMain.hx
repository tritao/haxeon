import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPosition;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.SourceProvenance;
import compiler.ir.model.SourceProvenance.Located;
import compiler.ir.passes.scalars.IrHlFrameStorage;
import compiler.ir.verify.IrVerifier;

class AuditVerifierMain {
	static function verifyLaneArrayInvariant():Void {
		function make(operation:String, element:IrType, valueObject:Bool):IrProgram {
			var builder = new IrBuilder(),
				array = builder.argument("array", Array(element)),
				index = builder.constInt(0),
				value = builder.argument("value", element),
				out = new IrValue(1000, "out", element),
				provenance = SourceProvenance.generated("lane-verifier-test");
			var where = IrPosition.of(provenance);
			switch operation {
				case "get":
					builder.rowsIn(builder.currentBlock()).binary(IrOpcode.ArrayGet, out, array, index, where);
				case "set":
					builder.rowsIn(builder.currentBlock()).store(IrOpcode.ArraySet, [array, index, value], 0, where);
				case "iterator":
					builder.rowsIn(builder.currentBlock())
						.unary(IrOpcode.IteratorNew, new IrValue(1001, "iterator", Iterator(element)), array, where);
				case "push":
					builder.rowsIn(builder.currentBlock()).call(IrOpcode.Call, new IrValue(1002, "length", I32), null,
						[array, value], IrSymbol.of("__array_push_ref").id, where);
				case "alias":
					builder.rowsIn(builder.currentBlock()).call(IrOpcode.Call, new IrValue(1002, "length", I32), null,
						[array, value], IrSymbol.of("$aliased-push").id, where);
				case "concat-second":
					var dynamicArray = builder.argument("dynamic", Array(Dyn));
					builder.rowsIn(builder.currentBlock()).call(IrOpcode.Call, new IrValue(1003, "array", Array(Dyn)),
						null,
						[dynamicArray, array], IrSymbol.of("__array_concat_ref").id, where);
				default:
					throw 'Unknown test operation $operation';
			}
			builder.returnValue(builder.constInt(0));
			var program = new IrProgram("main");
			program.natives.push({
				name: "$aliased-push",
				library: "haxeon_runtime",
				symbol: "__array_push_ref",
				arguments: [Array(element), element],
				result: I32
			});
			program.objects.push({
				name: "S",
				isValue: valueObject,
				base: null,
				interfaces: [],
				fields: [],
				methods: []
			});
			program.functions.push(builder.finish("main", I32, Ordinary));
			return program;
		}
		for (operation in ["get", "set", "iterator", "push", "alias", "concat-second"]) {
			for (element in [Obj("S"), Nullable(Obj("S"))]) {
				var rejected = false;
				try
					IrVerifier.verifyValueArraysLowered(make(operation, element, true))
				catch (error:InternalError) {
					if (error.message.indexOf("ordinary array operation on inline value lanes") < 0)
						throw error;
					rejected = true;
				}
				if (!rejected)
					throw 'Verifier accepted $operation on $element lanes';
			}
			IrVerifier.verifyValueArraysLowered(make(operation, Obj("S"), false));
			IrVerifier.verifyValueArraysLowered(make(operation, Dyn, true));
		}
	}

	static function rejected(program:IrProgram, expected:String):Void {
		try {
			IrVerifier.verify(program);
		} catch (error:InternalError) {
			if (error.message.indexOf(expected) >= 0)
				return;
			throw error;
		}
		throw 'Verifier accepted malformed IR: $expected';
	}

	static function typeError(source:String):Void {
		try {
			Frontend.compile(source);
		} catch (error:CompileError) {
			if (error.diagnostic.code == "E1002" || error.diagnostic.code == "E1009")
				return;
			throw error;
		}
		throw "Expected a typed conversion diagnostic";
	}

	static function rejectedFunctions(program:IrProgram, names:Map<String, Bool>, expected:String):Void {
		try {
			IrVerifier.verifyFunctions(program, names);
		} catch (error:InternalError) {
			if (error.message.indexOf(expected) >= 0)
				return;
			throw error;
		}
		throw 'Selective verifier accepted malformed IR: $expected';
	}

	static function verifyInlineEnumIntrinsics():Void {
		var first:IrEnum = {name: "InlineFirst", cases: [{name: "Value", params: [I32]}]},
			second:IrEnum = {name: "InlineSecond", cases: [{name: "Value", params: [I32]}]},
			planner = new compiler.ir.passes.enums.IrInlineEnumLayout([first, second], [], 64, HashLink),
			firstShape = planner.shape(first.name),
			secondShape = planner.shape(second.name);
		if (firstShape == null || secondShape == null)
			throw "Expected inline enum fixtures";
		var program = new IrProgram("main");
		program.objects = planner.generatedObjects();
		program.enums = [
			{name: first.name, cases: first.cases, inlineStorage: firstShape.valueObject.name},
			{name: second.name, cases: second.cases, inlineStorage: secondShape.valueObject.name}
		];
		var box = new IrBuilder(),
			storage = box.argument("storage", Obj(firstShape.valueObject.name));
		box.returnValue(box.intrinsic(InlineEnumBox(Enum(first.name)), [storage], Dyn));
		var unbox = new IrBuilder(),
			dynamicValue = unbox.argument("value", Dyn);
		unbox.returnValue(unbox.intrinsic(InlineEnumUnbox(Enum(first.name)), [dynamicValue],
			Obj(firstShape.valueObject.name)));
		program.functions = [
			box.finish("main", Dyn, Ordinary),
			unbox.finish("unbox", Obj(firstShape.valueObject.name), Ordinary)
		];
		IrVerifier.verify(program);
		var bytes = compiler.ir.codec.CanonicalIrCodec.encode(program);
		var restored = compiler.ir.codec.CanonicalIrCodec.decode(bytes);
		if (compiler.ir.codec.CanonicalIrCodec.encode(restored).compare(bytes) != 0)
			throw "Inline enum intrinsics did not round-trip";
		for (index in 0...program.functions.length)
			if (!compiler.ir.codec.IrFunctionStateEquality.same(program.functions[index], restored.functions[index]))
				throw "Inline enum intrinsic function state changed in the codec";
		var badBox = new IrBuilder(),
			wrongStorage = badBox.argument("storage", Obj(secondShape.valueObject.name));
		badBox.returnValue(badBox.intrinsic(InlineEnumBox(Enum(first.name)), [wrongStorage], Dyn));
		program.functions = [badBox.finish("main", Dyn, Ordinary)];
		rejected(program, "Invalid IR inline enum box signature");
		var badUnbox = new IrBuilder(),
			input = badUnbox.argument("value", Dyn);
		badUnbox.returnValue(badUnbox.intrinsic(InlineEnumUnbox(Enum(first.name)), [input],
			Obj(secondShape.valueObject.name)));
		program.functions = [
			badUnbox.finish("main", Obj(secondShape.valueObject.name), Ordinary)
		];
		rejected(program, "Invalid IR inline enum unbox signature");
		var badType = new IrBuilder(),
			badInput = badType.argument("storage", Obj(firstShape.valueObject.name));
		badType.returnValue(badType.intrinsic(InlineEnumBox(I32), [badInput], Dyn));
		program.functions = [badType.finish("main", Dyn, Ordinary)];
		rejected(program, "IR inline enum intrinsic requires a nominal enum type");
		var missingStorage = new IrBuilder(),
			missingInput = missingStorage.argument("storage", Obj(firstShape.valueObject.name));
		missingStorage.returnValue(missingStorage.intrinsic(InlineEnumBox(Enum("NoStorage")), [missingInput], Dyn));
		program.enums.push({name: "NoStorage", cases: [{name: "Value", params: [I32]}]});
		program.functions = [
			missingStorage.finish("main", Dyn, Ordinary)
		];
		rejected(program, "IR inline enum intrinsic requires declared inline storage");
		var wrongArity = new IrBuilder();
		wrongArity.returnValue(wrongArity.intrinsic(InlineEnumBox(Enum(first.name)), [], Dyn));
		program.functions = [wrongArity.finish("main", Dyn, Ordinary)];
		rejected(program, "IR enum Dynamic intrinsic requires one argument");
	}

	static function verifyValueConstructionShape():Void {
		var value:IrObject = {
			name: "ShapeValue",
			isValue: true,
			base: null,
			interfaces: [],
			fields: [],
			methods: []
		};
		var reference:IrObject = {
			name: "ShapeReference",
			isValue: false,
			base: null,
			interfaces: [],
			fields: [],
			methods: []
		};
		var oldAllocation = new IrBuilder();
		oldAllocation.newObject(value.name);
		oldAllocation.returnValue(oldAllocation.constInt(42));
		var oldProgram = new IrProgram("main");
		oldProgram.objects = [value, reference];
		oldProgram.functions = [
			oldAllocation.finish("main", I32, Ordinary)
		];
		rejected(oldProgram, 'IR object allocation cannot initialize value "ShapeValue"');

		var invalidValue = new IrBuilder();
		invalidValue.valueInit(reference.name);
		invalidValue.returnValue(invalidValue.constInt(42));
		oldProgram.functions = [
			invalidValue.finish("main", I32, Ordinary)
		];
		rejected(oldProgram, 'Unknown or mismatched IR value "ShapeReference"');

		var valid = new IrBuilder();
		valid.valueInit(value.name);
		valid.returnValue(valid.constInt(42));
		var legacy = new IrBuilder();
		legacy.argument("this", Obj(value.name));
		legacy.returnValue(legacy.constVoid());
		oldProgram.functions = [
			valid.finish("main", I32, Ordinary),
			legacy.finish("ShapeValue.new", Void, Ordinary)
		];
		rejected(oldProgram, 'IR value constructor "ShapeValue.new" must return its value');
		var receiverConstructor = new IrBuilder(),
			receiver = receiverConstructor.argument("this", Obj(value.name));
		receiverConstructor.returnValue(receiver);
		oldProgram.functions[1] = receiverConstructor.finish("ShapeValue.new", Obj(value.name), Ordinary);
		rejected(oldProgram, 'IR value constructor "ShapeValue.new" must not take a receiver');
		oldProgram.functions.pop();
		IrVerifier.verify(oldProgram);
		var decoded = compiler.ir.codec.CanonicalIrCodec.decode(compiler.ir.codec.CanonicalIrCodec.encode(oldProgram));
		IrVerifier.verify(decoded);
	}

	/** A dropped value's debug binding keeps its id: new values are numbered above it, and no other value may take it. */
	static function verifyStaleDebugBindings():Void {
		var builder = new IrBuilder(),
			input = builder.argument("input", I32),
			dropped = new IrValue(40, "dropped", Obj("Gone"));
		builder.returnValue(input);
		function binding(value:IrValue):compiler.ir.model.IrFunction.IrDebugBinding
			return {
				identity: "local:dropped",
				name: "dropped",
				value: value,
				anchor: compiler.core.SourceAnchor.file("test.hx"),
				scopeStart: 0,
				scopeEnd: 1
			};
		var fn = builder.finish("main", I32, Ordinary, [binding(dropped)]);
		if (fn.nextValueId() != 41)
			throw 'A new value must be numbered above a bound one, not ${fn.nextValueId()}';
		var program = new IrProgram("main");
		program.functions.push(fn);
		IrVerifier.verify(program);
		var reused = new IrBuilder(),
			argument = reused.argument("input", I32),
			other = new IrValue(40, "other", I32);
		reused.rowsIn(reused.currentBlock()).binary(IrOpcode.Add, other, argument, argument,
			IrPosition.of(SourceProvenance.generated("stale-binding-test")));
		reused.returnValue(other);
		var stale = new IrProgram("main");
		// A body has one value table, so the conflict is only expressible as objects.
		var made = reused.finish("main", I32, Ordinary);
		stale.functions.push(new compiler.ir.model.IrFunction("main", made.arguments, I32, made.blocks, Ordinary,
			[binding(dropped)]));
		rejected(stale, "Debug binding dropped names value 40");
	}

	static function main():Void {
		verifyStaleDebugBindings();
		verifyValueConstructionShape();
		verifyInlineEnumIntrinsics();
		verifyLaneArrayInvariant();
		var intrinsicBuilder = new IrBuilder(),
			invalidInput = intrinsicBuilder.argument("value", I32);
		intrinsicBuilder.returnValue(intrinsicBuilder.intrinsic(EnumDynamicBox(Enum("Example")), [invalidInput], Dyn));
		var intrinsicProgram = new IrProgram("main");
		var intrinsicMain = intrinsicBuilder.finish("main", Dyn, Ordinary);
		intrinsicProgram.functions.push(intrinsicMain);
		rejected(intrinsicProgram, "Invalid IR enum Dynamic box signature");
		var dispatchRejected = false;
		try
			compiler.ir.passes.enums.IrEnumDynamicDispatch.rewrite(intrinsicProgram.functions)
		catch (error:InternalError) {
			if (error.message.indexOf("Invalid enum Dynamic box signature") < 0)
				throw error;
			dispatchRejected = true;
		}
		if (!dispatchRejected)
			throw "Enum Dynamic dispatch accepted an invalid typed box";
		var validBox = new IrBuilder(),
			enumInput = validBox.argument("value", Enum("Example"));
		validBox.returnValue(validBox.intrinsic(EnumDynamicBox(Enum("Example")), [enumInput], Dyn));
		var reserved = new IrBuilder();
		reserved.returnValue(reserved.constVoid());
		var collision = new IrProgram("main");
		collision.enums = [{name: "Example", cases: [{name: "Only", params: []}]}];
		collision.functions = compiler.ir.passes.enums.IrEnumDynamicDispatch.rewrite([
			validBox.finish("main", Dyn, Ordinary),
			reserved.finish(compiler.ir.passes.enums.IrEnumDynamicDispatch.boxName(Enum("Example")), Void, Ordinary)
		]);
		IrVerifier.verify(collision);
		var invalidAdapter = new IrProgram("main");
		invalidAdapter.functions.push(new compiler.ir.model.IrFunction("main", intrinsicMain.arguments, Dyn,
			intrinsicMain.blocks, EnumTagAdapter(EnumTag("Example"), true)));
		rejected(invalidAdapter, "Invalid enum tag adapter signature");
		var invalidTagBuilder = new IrBuilder(),
			invalidTagInput = invalidTagBuilder.argument("value", I32);
		invalidTagBuilder.returnValue(invalidTagBuilder.intrinsic(EnumTagBox(EnumTag("Example")), [invalidTagInput],
			Dyn));
		var invalidTag = new IrProgram("main");
		invalidTag.enums = [{name: "Example", cases: [{name: "Only", params: []}]}];
		invalidTag.functions.push(invalidTagBuilder.finish("main", Dyn, Ordinary));
		rejected(invalidTag, "Invalid IR enum tag box signature");
		var tagLoweringRejected = false;
		try
			compiler.ir.passes.enums.IrEnumTagLowering.escapes(invalidTag)
		catch (error:InternalError) {
			if (error.message.indexOf("Invalid enum tag box signature") < 0)
				throw error;
			tagLoweringRejected = true;
		}
		if (!tagLoweringRejected)
			throw "Enum tag lowering accepted an invalid typed box";
		var areaBuilder = new IrBuilder(),
			area = areaBuilder.call(IrHlFrameStorage.RESULT_AREA, [areaBuilder.constInt(IrHlFrameStorage.SLOT_BYTES)],
				IrHlFrameStorage.AREA);
		areaBuilder.returnValue(area);
		var areaProgram = new IrProgram("main");
		areaProgram.functions.push(areaBuilder.finish("main", area.type, Ordinary));
		rejected(areaProgram, "result area cannot be returned");

		var builder = new IrBuilder(),
			condition = builder.argument("condition", Bool),
			yes = builder.createBlock(),
			no = builder.createBlock();
		builder.branch(condition, yes, no);
		builder.select(no);
		var value = builder.constInt(42);
		builder.returnValue(value);
		builder.select(yes);
		builder.returnValue(value);
		var program = new IrProgram("main");
		program.functions.push(builder.finish("main", I32, Ordinary));
		rejected(program, "does not dominate");

		// One id with two types is only expressible as objects: a body has one value table.
		var forged = new IrBuilder(), integer = forged.constInt(42);
		forged.returnValue(integer);
		var forgedMain = forged.finish("main", Bool, Ordinary), forgedBlocks = forgedMain.blocks;
		forgedBlocks[0].terminator = new Located(IrTerminator.Return(new IrValue(integer.id, "forged", Bool)),
			SourceProvenance.generated("forged-value-test"));
		var forgedProgram = new IrProgram("main");
		forgedProgram.functions.push(new compiler.ir.model.IrFunction("main", [], Bool, forgedBlocks, Ordinary));
		rejected(forgedProgram, "definition type");

		var phiBuilder = new IrBuilder(),
			flag = phiBuilder.argument("flag", Bool),
			left = phiBuilder.createBlock(),
			right = phiBuilder.createBlock(),
			join = phiBuilder.createBlock();
		phiBuilder.branch(flag, left, right);
		phiBuilder.select(left);
		var leftValue = phiBuilder.constInt(42);
		phiBuilder.jump(join);
		phiBuilder.select(right);
		phiBuilder.jump(join);
		phiBuilder.select(join);
		var merged = phiBuilder.phi(I32, [{block: left.id, value: leftValue}, {block: right.id, value: leftValue}]);
		phiBuilder.returnValue(merged);
		var phiProgram = new IrProgram("main");
		phiProgram.functions.push(phiBuilder.finish("main", I32, Ordinary));
		rejected(phiProgram, "does not dominate");

		var critical = new IrBuilder(),
			criticalFlag = critical.argument("flag", Bool),
			initial = critical.constInt(1),
			other = critical.createBlock(),
			criticalJoin = critical.createBlock();
		critical.branch(criticalFlag, criticalJoin, other);
		critical.select(other);
		var alternative = critical.constInt(42);
		critical.jump(criticalJoin);
		critical.select(criticalJoin);
		critical.returnValue(critical.phi(I32, [{block: 0, value: initial}, {block: other.id, value: alternative}]));
		var criticalProgram = new IrProgram("main"),
			criticalFunction = critical.finish("main", I32, Ordinary);
		criticalProgram.functions.push(criticalFunction);
		var before = compiler.ir.codec.IrBodyCodec.encode(criticalFunction);
		compiler.hl.lower.HlLower.lower(criticalProgram);
		if (before.compare(compiler.ir.codec.IrBodyCodec.encode(criticalFunction)) != 0)
			throw "Phi edge splitting mutated cached SSA";
		IrVerifier.verify(criticalProgram);

		var cached = new IrBuilder(), cachedValue = cached.constInt(1);
		cached.returnValue(cachedValue);
		var invalid = new IrBuilder(), invalidValue = invalid.constInt(2);
		invalid.returnValue(invalidValue);
		var selectiveProgram = new IrProgram("cached");
		selectiveProgram.functions.push(cached.finish("cached", I32, Ordinary));
		selectiveProgram.functions.push(invalid.finish("edited", Bool, Ordinary));
		IrVerifier.verifyFunctions(selectiveProgram, ["cached" => true]);
		rejectedFunctions(selectiveProgram, ["edited" => true], "Wrong return type");

		typeError('function f(value:Dynamic):Int return 42; function main():Int { var g:(Int)->Int = f; return g("wrong"); }');
		typeError('function main():Int { var a:Array<Int> = [42]; var b:Array<Dynamic> = a; return 42; }');
		typeError('function main():Int { var a:Array<Int> = [42]; var b:Array<Null<Int>> = a; return 42; }');
		Sys.println("PASS: SSA dominance, edge uses, canonical types, and typed conversion diagnostics");
	}
}
