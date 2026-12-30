import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.IrVerifier;
import compiler.ir.codec.CanonicalIrCodec;
import compiler.ir.passes.arrays.IrValueArrayLayout;
import compiler.ir.passes.enums.IrInlineEnumLayout;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;
import compiler.types.DeclarationIndex.DeclarationId;
import runtime.ValueText;

class InlineEnumArrayLayoutMain {
	static function main():Void {
		for (target in [HashLink, Wasm32, WasmGc]) {
			var declaration:IrEnum = {
				name: "Element",
				cases: [{name: "Empty", params: []}, {name: "Value", params: [I32, Bytes]}]
			};
			var planner = new IrInlineEnumLayout([declaration], [], target == HashLink ? 64 : 32, target);
			var shape = planner.shape(declaration.name);
			if (shape == null) throw "Expected inline element";
			var program = new IrProgram("main"), body = new IrBuilder();
			body.returnValue(body.constInt(42));
			program.functions = [body.finish("main", I32, Ordinary)];
			program.objects = planner.generatedObjects();
			program.enums = [{
				name: declaration.name,
				cases: declaration.cases,
				isRecursive: false,
				inlineStorage: shape.valueObject.name
			}];
			var inlineAbi = compiler.abi.RuntimeAbi.describe(program);
			var boxed = CanonicalIrCodec.decode(CanonicalIrCodec.encode(program));
			boxed.enums = [declaration];
			var boxedAbi = compiler.abi.RuntimeAbi.describe(boxed);
			if (boxedAbi.enums.get(declaration.name) != "Empty();Value(I32,Bytes)")
				throw "Boxed enum ABI signatures must remain unchanged";
			for (pair in [[boxedAbi, inlineAbi], [inlineAbi, boxedAbi]]) {
				switch compiler.abi.PatchPlanner.plan(pair[0], pair[1]) {
					case ReloadDomain([EnumChanged(name)]) if (name == declaration.name):
					default: throw "Changing enum storage must reload the domain";
				}
			}
			var unchanged = CanonicalIrCodec.decode(CanonicalIrCodec.encode(program));
			var edited = new IrBuilder();
			edited.returnValue(edited.constInt(43));
			unchanged.functions = [edited.finish("main", I32, Ordinary)];
			switch compiler.abi.PatchPlanner.plan(inlineAbi, compiler.abi.RuntimeAbi.describe(unchanged)) {
				case Patch:
				default: throw "A body edit with unchanged enum storage must remain patchable";
			}
			var obsolete = CanonicalIrCodec.encode(program);
			obsolete.set(3, CanonicalIrCodec.VERSION - 1);
			rejected(() -> {
				CanonicalIrCodec.decode(obsolete);
			}, "Unsupported canonical Haxeon IR version");
			for (candidate in [program, CanonicalIrCodec.decode(CanonicalIrCodec.encode(program))]) {
				var objects = IrObjectTable.of([for (object in candidate.objects) object.name => object]);
				for (logical in [Enum(SymbolTable.intern(declaration.name))]) {
					var layout = new IrValueArrayLayout(objects, logical, target == HashLink ? 64 : 32, target,
						candidate.enums);
					if (!IrVerifier.sameType(layout.element, logical)
						|| !IrVerifier.sameType(layout.storage, Obj(SymbolTable.intern(shape.valueObject.name)))
						|| layout.hasValidity)
						throw "A public enum array must retain its logical type and use tag zero for null";
					if (layout.lanes.references != 1 || layout.scalarStorageWords(4) != 8
						|| layout.referenceStorageSlots(4) != 4)
						throw "Enum arrays must store complete tag/scalar/reference lanes without an optional wrapper";
				}
			}
			var sourceOptional =
				compiler.types.Type.CompilerType.TNullable(compiler.types.Type.CompilerType.TInstance(compiler.types.Type.NominalKind.Enum,
				DeclarationId.of(declaration.name), []));
			if (!IrVerifier.sameType(new compiler.ir.gen.IrGenerator(compiler.ir.pipeline.ProgramFacts.empty())
				.lowerType(sourceOptional), Enum(SymbolTable.intern(declaration.name)))
				|| !IrVerifier.sameType(new compiler.ir.gen.IrGenerator(compiler.ir.pipeline.ProgramFacts.empty())
				.lowerType(compiler.types.Type.CompilerType.TArray(sourceOptional)),
				Array(Enum(SymbolTable.intern(declaration.name)))))
				throw "Source Null<E> must use the enum's existing null-capable IR type";
			var objectTable = IrObjectTable.of([for (object in program.objects) object.name => object]);
			rejected(() -> {
				new IrValueArrayLayout(objectTable, Nullable(Enum(SymbolTable.intern(declaration.name))), 64, target,
					program.enums);
			}, "canonical Enum IR type");
			program.staticFields = [{name: "unrelatedOptional", type: Nullable(I32)}];
			var erased = compiler.backend.wasm.lower.IrDynamicErasure.run(program);
			if (erased == program || erased.enums[0].inlineStorage != shape.valueObject.name
				|| erased.enums[0].isRecursive != false)
				throw "Nullable erasure must preserve enum recursion classification and storage";
			IrVerifier.verify(erased);
			var closures = CanonicalIrCodec.decode(CanonicalIrCodec.encode(program));
			var callback = new IrBuilder(),
				payload = callback.argument("payload", Obj(SymbolTable.intern(shape.valueObject.name)));
			callback.returnValue(callback.fieldGet(payload, "tag", I32));
			var invoke = new IrBuilder(),
				argument = invoke.argument("payload", Obj(SymbolTable.intern(shape.valueObject.name)));
			var closure = invoke.staticClosure("callback", Function([argument.type], I32));
			invoke.returnValue(invoke.callClosure(closure, [argument], I32));
			closures.functions = [
				invoke.finish("main", I32, Ordinary),
				callback.finish("callback", I32, Ordinary)
			];
			compiler.ir.passes.scalars.IrScalarArguments.rewrite(closures);
			compiler.ir.passes.scalars.IrScalarClosures.rewrite(closures);
			if (closures.enums[0].inlineStorage != shape.valueObject.name || closures.enums[0].isRecursive != false)
				throw "Closure ABI rewriting must preserve enum layout classification and storage";
			for (nullable in [false, true]) for (operation in 0...4) {
				var bad = new IrBuilder(),
					element:IrType = nullable ? Nullable(Enum(SymbolTable.intern(declaration.name)))
						: Enum(SymbolTable.intern(declaration.name));
				var array = bad.argument("array", Array(element)),
					index = bad.constInt(0),
					value = bad.constNull(element);
				switch operation {
					case 0: bad.rowsIn(bad.currentBlock()).binary(IrOpcode.ArrayGet, bad.freshValue("v", element),
						array,
						index, IrPosition.generated("test"));
					case 1: bad.rowsIn(bad.currentBlock()).store(IrOpcode.ArraySet, [array, index, value], 0,
						IrPosition.generated("test"));
					case 2: bad.rowsIn(bad.currentBlock()).unary(IrOpcode.IteratorNew,
						bad.freshValue("v", Iterator(element)),
						array, IrPosition.generated("test"));
					case 3:
						bad.call("ordinary", [array, index], element);
						program.natives = [{
							name: "ordinary",
							library: "haxeon_runtime",
							symbol: "__array_get_ref",
							arguments: [Array(element), I32],
							result: element
						}];
				}
				bad.returnValue(bad.constInt(42));
				program.functions = [bad.finish("main", I32, Ordinary)];
				rejected(() -> IrVerifier.verifyValueArraysLowered(program),
					"ordinary array operation on inline value lanes");
			}
			program.functions = [body.finish("main", I32, Ordinary)];
			program.natives = [];
			var storage = program.enums[0].inlineStorage;
			for (bad in ["Missing", "Element", "$inline-enum:Other"]) {
				program.enums = [{name: declaration.name, cases: declaration.cases, inlineStorage: bad}];
				rejected(() -> IrVerifier.verify(program), "Invalid inline storage");
			}
			program.enums = [{
				name: declaration.name,
				cases: declaration.cases,
				inlineStorage: storage,
				isRecursive: true
			}];
			rejected(() -> IrVerifier.verify(program), "Invalid inline storage");
			program.enums = [declaration];
			var objects = IrObjectTable.of([for (object in program.objects) object.name => object]);
			rejected(() -> {
				new IrValueArrayLayout(objects, Enum(SymbolTable.intern(declaration.name)), 64, target, program.enums);
			}, "has no inline storage");
		}
		println("PASS: enum array logical/storage types and null tags survive canonical IR on all targets");
	}

	static function rejected(run:Void->Void, expected:String):Void {
		var error = "";
		try run() catch (caught:Dynamic) error = ValueText.of(caught);
		if (!error.contains(expected)) throw 'Expected "$expected", got "$error"';
	}
}
