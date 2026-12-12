import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrObjectTable;
import compiler.ir.model.IrProviders;
import compiler.ir.model.IrTypeIdentity;
import compiler.ir.passes.enums.IrEnumTagStorage;
import compiler.ir.passes.enums.IrInlineEnumEscapes;
import compiler.ir.passes.enums.IrInlineEnumLayout;
import compiler.ir.verify.IrVerifier;

/**
 * Every producer of an enum's Dynamic boundary calls the provider or adapter that serves it directly, by the name it is declared
 * under: the value-array bridges, the Wasm varargs and closure adapters and the scalar closure ABIs of both targets.
 */
class InlineRequestModelMain {
	static function main():Void {
		var logical:IrType = Enum("Payload");
		var mappings:Array<{op:IrIntrinsic, subject:IrType, expected:ProviderOperation}> = [
			{op: EnumDynamicBox(logical), subject: logical, expected: ProviderOperation.BoxDynamic},
			{op: EnumDynamicView(logical), subject: logical, expected: ProviderOperation.ViewDynamic}
		];
		for (entry in mappings) {
			var row = IrProviders.typedOperation(entry.op);
			if (row == null || !IrTypeIdentity.same(row.subject, entry.subject)
				|| row.operation != entry.expected)
				throw 'Incorrect typed provider request: ${entry.op}';
		}
		var declaration:IrEnum = {name: "Payload", cases: [{name: "Value", params: [I32]}]},
			planner = new IrInlineEnumLayout([declaration], [], 64, HashLink),
			shape = planner.shape("Payload");
		if (shape == null)
			throw "Expected inline enum layout";
		var program = new IrProgram("main");
		program.objects = planner.generatedObjects();
		program.enums = [
			{name: declaration.name, cases: declaration.cases, inlineStorage: shape.valueObject.name}
		];
		var objects = IrObjectTable.of([for (object in program.objects) object.name => object]),
			boxName = IrInlineEnumEscapes.boxName("Payload"),
			unboxName = IrInlineEnumEscapes.unboxName("Payload"),
			physical:IrType = Obj(shape.valueObject.name);
		// The names the producers call are the providers' own, declared for the enum's box and unbox.
		var generated = IrInlineEnumEscapes.functions(program.enums, objects, planner);
		if (generated.length != 2)
			throw "Expected both inline enum providers";
		for (fn in generated)
			switch fn.kind {
				case Provider(subject, operation) if (IrTypeIdentity.same(subject, logical)):
					var expected = operation == ProviderOperations.detailed(ProviderOperation.InlineEnumHelper,
						"box") ? boxName : operation == ProviderOperations.detailed(ProviderOperation.InlineEnumHelper,
						"unbox") ? unboxName : null;
					if (fn.name != expected)
						throw 'Inline enum provider ${fn.name} is not named for its role $operation';
				default:
					throw 'Inline enum provider ${fn.name} does not declare its role';
			}
		var boxProvider = generated[0], unboxProvider = generated[1];
		var factory = new compiler.ir.passes.arrays.IrValueArrayFactory(objects, logical, 64, HashLink, 0,
			program.enums);
		var bridgeBoxes = 0, bridgeUnboxes = 0;
		/** Whether `row` takes one operand of type `input` and gives a value of type `output`. */
		function converts(body:compiler.ir.model.IrBody, row:Int, input:IrType, output:IrType):Bool
			return body.operandCount(row) == 1
				&& IrVerifier.sameType(body.valueType(body.operand(row, 0)), input)
				&& IrVerifier.sameType(body.valueType(body.output(row)), output);
		for (fn in factory.bridge.functions()) {
			for (row in IrRows.callRows(fn, boxName)) {
				if (!converts(fn.body, row, physical, Dyn))
					throw "Incorrect value-array box call";
				bridgeBoxes++;
			}
			for (row in IrRows.callRows(fn, unboxName)) {
				if (!converts(fn.body, row, Dyn, physical))
					throw "Incorrect value-array unbox call";
				bridgeUnboxes++;
			}
		}
		if (bridgeBoxes != 1 || bridgeUnboxes != 1)
			throw 'Expected one provider call per array bridge, got $bridgeBoxes/$bridgeUnboxes';
		// Late Wasm varargs adapters call the enum conversions before escape resolution too.
		for (valueType in [physical, EnumTag("Tag")]) {
			var signature:IrType = Function([valueType], valueType);
			var adapter = compiler.backend.wasm.runtime.WasmDynamicCalls.varargsAdapter("varargs-test", signature,
				program.enums);
			var boxes = IrRows.callRows(adapter, boxName).length
				+ IrRows.callRows(adapter, IrEnumTagStorage.boxName("Tag")).length,
				unboxes = IrRows.callRows(adapter, unboxName).length
					+ IrRows.callRows(adapter, IrEnumTagStorage.unboxName("Tag")).length;
			if (boxes != 1 || unboxes != 1)
				throw 'Expected varargs conversion calls for $valueType, got $boxes/$unboxes';
		}
		// A late Wasm32 closure cast adapts Dynamic arguments/results to the physical inline layout.
		var closureProgram = new IrProgram("closure-main");
		closureProgram.enums = program.enums;
		closureProgram.objects = program.objects;
		var sourceSignature:IrType = Function([physical], physical),
			targetSignature:IrType = Function([Dyn], Dyn);
		var sourceBuilder = new IrBuilder(),
			sourceValue = sourceBuilder.argument("value", physical);
		sourceBuilder.returnValue(sourceValue);
		var closureBuilder = new IrBuilder(),
			sourceClosure = closureBuilder.staticClosure("closure-source", sourceSignature),
			targetClosure = closureBuilder.safeCast(closureBuilder.toDyn(sourceClosure), targetSignature);
		closureBuilder.returnValue(targetClosure);
		closureProgram.functions = [
			closureBuilder.finish("closure-main", targetSignature, Ordinary),
			sourceBuilder.finish("closure-source", physical, Ordinary)
		];
		compiler.backend.wasm.linear.WasmLinearClosureAdapters.generate(closureProgram, [], "closure-main", []);
		var closureBoxes = 0, closureUnboxes = 0;
		for (fn in closureProgram.functions)
			switch fn.kind {
				case ClosureAdapter(_, _):
					closureBoxes += IrRows.callRows(fn, boxName).length;
					closureUnboxes += IrRows.callRows(fn, unboxName).length;
				default:
			}
		if (closureBoxes == 0 || closureUnboxes == 0)
			throw 'Missing closure adapter conversion calls: $closureBoxes/$closureUnboxes';
		// HashLink scalar closure erasure/restoration calls the same providers.
		var hlProgram = new IrProgram("hl-main");
		hlProgram.enums = program.enums;
		hlProgram.objects = program.objects;
		var hlSource = new IrBuilder(),
			hlValue = hlSource.argument("value", physical);
		hlSource.returnValue(hlValue);
		var hlMain = new IrBuilder(),
			hlClosure = hlMain.staticClosure("hl-source", sourceSignature);
		hlMain.returnValue(hlMain.toDyn(hlClosure));
		hlProgram.functions = [
			hlMain.finish("hl-main", Dyn, Ordinary),
			hlSource.finish("hl-source", physical, Ordinary)
		];
		compiler.ir.passes.scalars.IrScalarArguments.rewrite(hlProgram);
		compiler.ir.passes.scalars.IrScalarClosures.rewrite(hlProgram);
		var hlBoxes = 0, hlUnboxes = 0;
		for (fn in hlProgram.functions) {
			hlBoxes += IrRows.callRows(fn, boxName).length;
			hlUnboxes += IrRows.callRows(fn, unboxName).length;
		}
		if (hlBoxes == 0 || hlUnboxes == 0)
			throw 'Missing HashLink scalar closure conversion calls: $hlBoxes/$hlUnboxes';
		// The Wasm scalar-closure pass calls the declared providers, which the lowered program verifies with.
		var wasmProgram = new IrProgram("wasm-main");
		wasmProgram.enums = program.enums;
		wasmProgram.objects = program.objects;
		var wasmSource = new IrBuilder(),
			wasmValue = wasmSource.argument("value", physical);
		wasmSource.returnValue(wasmValue);
		var wasmMain = new IrBuilder(),
			wasmClosure = wasmMain.staticClosure("wasm-source", sourceSignature);
		wasmMain.returnValue(wasmMain.toDyn(wasmClosure));
		wasmProgram.functions = [
			wasmMain.finish("wasm-main", Dyn, Ordinary),
			wasmSource.finish("wasm-source", physical, Ordinary),
			boxProvider,
			unboxProvider
		];
		var wasmResult = compiler.backend.wasm.lower.WasmScalarClosureEscapes.rewrite(wasmProgram, [], [], []);
		var wasmBoxes = 0, wasmUnboxes = 0;
		for (fn in wasmResult.functions) {
			wasmBoxes += IrRows.callRows(fn, boxName).length;
			wasmUnboxes += IrRows.callRows(fn, unboxName).length;
		}
		if (wasmBoxes == 0 || wasmUnboxes == 0)
			throw 'Wasm scalar closure did not call its declared providers: $wasmBoxes/$wasmUnboxes';
		IrVerifier.verifyInlineEnumsLowered(wasmResult);
		// A call of a provider is checked against the provider's signature.
		var box = new IrBuilder(), value = box.argument("value", physical);
		box.returnValue(box.call(boxName, [value], Dyn));
		var unbox = new IrBuilder(), dynamicValue = unbox.argument("value", Dyn);
		unbox.returnValue(unbox.call(unboxName, [dynamicValue], physical));
		program.functions = [
			box.finish("main", Dyn, Ordinary),
			unbox.finish("unbox", physical, Ordinary),
			boxProvider,
			unboxProvider
		];
		IrVerifier.verify(program);
		IrVerifier.verifyInlineEnumsLowered(program);
		var malformed = program.copy(),
			malformedBuilder = new IrBuilder(),
			wrong = malformedBuilder.argument("value", I32);
		malformedBuilder.returnValue(malformedBuilder.call(boxName, [wrong], Dyn));
		malformed.functions = [malformedBuilder.finish("main", Dyn, Ordinary), boxProvider, unboxProvider];
		var rejected = false;
		try
			IrVerifier.verify(malformed)
		catch (error:InternalError)
			rejected = true;
		if (!rejected)
			throw "A malformed inline enum provider call was accepted";
		// A function with a provider's name but not its declared role does not lower the enum's values.
		var impostor = program.copy();
		impostor.functions = [program.functions[0], boxProvider.copyAs(boxName, GeneratedHelper)];
		var rejectedImpostor = false;
		try
			IrVerifier.verifyInlineEnumsLowered(impostor)
		catch (error:InternalError) {
			if (error.message.indexOf('IR inline enum "Payload" retains nominal value storage') < 0)
				throw error;
			rejectedImpostor = true;
		}
		if (!rejectedImpostor)
			throw "A helper name without the declared provider role bypassed verification";
		// Each enum's calls name its own providers.
		var other:IrEnum = {name: "OtherPayload", cases: [{name: "Value", params: [I32]}]},
			nominalPlanner = new IrInlineEnumLayout([declaration, other], [], 64, HashLink),
			firstNominal = nominalPlanner.shape("Payload"),
			secondNominal = nominalPlanner.shape("OtherPayload");
		if (firstNominal == null || secondNominal == null)
			throw "Expected nominal inline enum fixtures";
		var nominalEnums:Array<IrEnum> = [
			{name: declaration.name, cases: declaration.cases, inlineStorage: firstNominal.valueObject.name},
			{name: other.name, cases: other.cases, inlineStorage: secondNominal.valueObject.name}
		],
			nominalObjects =
				IrObjectTable.of([for (object in nominalPlanner.generatedObjects()) object.name => object]),
			named = 0;
		for (fn in IrInlineEnumEscapes.functions(nominalEnums, nominalObjects, nominalPlanner))
			switch fn.kind {
				case Provider(Enum(enumName), operation):
					if (operation == ProviderOperations.detailed(ProviderOperation.InlineEnumHelper, "box")
						&& fn.name == IrInlineEnumEscapes.boxName(enumName)
						|| operation == ProviderOperations.detailed(ProviderOperation.InlineEnumHelper, "unbox")
						&& fn.name == IrInlineEnumEscapes.unboxName(enumName))
						named++;
				default:
			}
		if (named != 4)
			throw 'Expected each enum\'s providers under its own names, got $named';
		Sys.println("PASS: enum Dynamic boundaries call the declared providers by the names they are declared under");
	}
}
