import compiler.CompileOptions;
import compiler.Compiler;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrVerifier;
import runtime.ValueText;

/** A missed physical rewrite must fail even when it occurs in an unselected cached body. */
class InlineEnumInvariantMain {
	static function copy(program:IrProgram):IrProgram {
		var result = new IrProgram(program.entryPoint);
		result.objects = program.objects.copy();
		result.enums = program.enums.copy();
		result.interfaces = program.interfaces.copy();
		result.staticFields = program.staticFields.copy();
		result.natives = program.natives.copy();
		result.cNatives = program.cNatives.copy();
		result.functions = program.functions.copy();
		return result;
	}

	static function main():Void {
		for (target in ["hl", "wasm32", "wasm-gc"])
			for (inlineEnabled in [false, true]) {
				var c = new Compiler("stdlib");
				c.configure("enum-invariant-" + target + inlineEnabled, "enum-invariant",
					compiler.backend.BackendTargets.defines(target));
				c.options = new CompileOptions({inlining: inlineEnabled});
				c.update("Main.hx",
					'enum E { Code(value:Int); } function main():Int { var values:Array<E>=[Code(42)]; return switch values[0] { case Code(value): value; }; }');
				var base = c.compile("Main").ir,
					declaration:Null<IrEnum> = null;
				for (entry in base.enums)
					if (entry.name == "E")
						declaration = entry;
				var inlineStorage = declaration != null ? declaration.inlineStorage : null;
				if (inlineStorage == null)
					throw "Expected selected source enum";
				IrVerifier.verify(base);
				var inlineEnum:IrType = Obj(SymbolTable.intern(inlineStorage)),
					sourceClosure:IrType = Function([inlineEnum], I32),
					targetClosure:IrType = Function([inlineEnum], Bool),
					adapter = copy(base),
					adapterBody = new IrBuilder(),
					erasedClosure = adapterBody.argument("closure", Dyn),
					callbackValue = adapterBody.argument("value", inlineEnum),
					typedClosure = adapterBody.safeCast(erasedClosure, sourceClosure),
					callbackResult = adapterBody.callClosure(typedClosure, [callbackValue], I32);
				adapterBody.returnValue(adapterBody.equal(callbackResult, adapterBody.constInt(42)));
				var castBody = new IrBuilder(), castInput = castBody.argument("closure", Dyn);
				castBody.returnValue(castInput);
				adapter.functions.push(castBody.finish("source-cast", Dyn, ClosureCast(sourceClosure), null, false,
					Reachable));
				adapter.functions.push(adapterBody.finish("adapter", Bool, ClosureAdapter(sourceClosure, targetClosure),
					null, false, Reachable));
				var varargsName = "varargs-adapter", varargsBody = new IrBuilder();
				varargsBody.argument("closure", Dyn);
				varargsBody.argument("value", inlineEnum);
				varargsBody.returnValue(varargsBody.constBool(true));
				adapter.functions.push(varargsBody.finish(varargsName, Bool, ClosureVarargs(targetClosure)));
				var castWrapper = new IrBuilder(),
					castReceiver = castWrapper.argument("closure", Dyn),
					varargsClosure = castWrapper.instanceClosure(varargsName, castReceiver, targetClosure);
				castWrapper.returnValue(castWrapper.toDyn(varargsClosure));
				adapter.functions.push(castWrapper.finish("target-cast", Dyn, ClosureCast(targetClosure), null, false,
					Reachable));
				IrVerifier.verify(adapter);
				var mismatched = copy(adapter);
				for (index in 0...mismatched.functions.length) if (mismatched.functions[index].name == "adapter")
					mismatched.functions[index] = adapterBody.finish("adapter", Bool,
					ClosureAdapter(targetClosure, targetClosure), null, false, Reachable);
				var mismatchError = "";
				try IrVerifier.verify(mismatched) catch (failure:Dynamic) mismatchError = ValueText.of(failure);
				if (!mismatchError.contains("Inline value storage requires a logical cast adapter"))
					throw 'Mismatched closure kind was not rejected: $mismatchError';
				var unadapted = copy(base), badCast = new IrBuilder(), badClosure = badCast.argument("closure", Dyn);
				badCast.safeCast(badClosure, sourceClosure);
				badCast.returnValue(badCast.constInt(42));
				unadapted.functions.push(badCast.finish("unadaptedClosureCast", I32, Ordinary));
				var badCastError = "";
				try IrVerifier.verify(unadapted) catch (failure:Dynamic) badCastError = ValueText.of(failure);
				if (!badCastError.contains("Inline value storage requires a logical cast adapter"))
					throw 'Unadapted closure cast was not rejected for $target inline=$inlineEnabled: $badCastError';
				var containers = copy(base), valid = new IrBuilder();
				valid.argument("array", Nullable(Array(Enum(SymbolTable.intern("E")))));
				valid.argument("iterator", Iterator(Enum(SymbolTable.intern("E"))));
				valid.returnValue(valid.constInt(42));
				containers.functions.push(valid.finish("logicalHandles", I32, Ordinary));
				containers.objects.push({
					name: "LogicalHandles",
					isValue: false,
					base: null,
					interfaces: [],
					methods: [],
					fields: [{
						name: "callback",
						type: Function([Array(Enum(SymbolTable.intern("E"))), Iterator(Enum(SymbolTable.intern("E")))],
							I32)
					}]
				});
				IrVerifier.verify(containers);
				for (kind in 0...14) {
					var bad = copy(base),
						b = new IrBuilder(),
						result:IrType = I32,
						name = "forgedEnumUse";
					switch kind {
						case 0:
							b.constNull(Enum(SymbolTable.intern("E")));
						case 1:
							b.equal(new IrValue(1000, "left", Enum(SymbolTable.intern("E"))),
								new IrValue(1001, "right", Enum(SymbolTable.intern("E"))));
						case 2:
							b.phi(Obj(SymbolTable.intern(inlineStorage)), [{
								block: 0,
								value: new IrValue(1000, "incoming", Enum(SymbolTable.intern("E")))
							}]);
						case 3:
							b.argument("callback", Function([Nullable(Enum(SymbolTable.intern("E")))],
								Array(Enum(SymbolTable.intern("E")))));
						case 4:
							result = Array(Function([Enum(SymbolTable.intern("E"))], I32));
						case 5:
							bad.objects.push({
								name: "ForgedHolder",
								isValue: false,
								base: null,
								interfaces: [],
								methods: [],
								fields: [{name: "value", type: Nullable(Enum(SymbolTable.intern("E")))}]
							});
						case 6:
							bad.staticFields.push({
								name: "forgedGlobal",
								type: Function([], Enum(SymbolTable.intern("E")))
							});
						case 7:
							bad.interfaces.push({
								name: "ForgedContract",
								bases: [],
								methods: [{name: "accept", arguments: [Enum(SymbolTable.intern("E"))], result: Void}]
							});
						case 8:
							bad.natives.push({
								name: "__array_unhandled_ref",
								library: "test",
								symbol: "forged",
								arguments: [],
								result: Enum(SymbolTable.intern("E"))
							});
						case 9:
							b.call("__std_is_of_type", [b.constNull(Dyn), b.typeValue(Enum(SymbolTable.intern("E")))],
								Bool);
						case 10:
							b.returnValue(b.typeValue(Enum(SymbolTable.intern("E"))));
							result = TypeRef;
						case 12:
							bad.cNatives.push({
								name: "forged_c",
								library: "test",
								symbol: "forged_c",
								signature: "v_p",
								pointerOwnership: "borrowed",
								pointerRelease: null,
								pointerLength: null,
								pointerNullable: false,
								arguments: [Function([Enum(SymbolTable.intern("E"))], I32)],
								argumentModes: [Value],
								result: Void,
								blocking: true
							});
						case 13:
							b.argument("callbacks", Iterator(Function([Enum(SymbolTable.intern("E"))], Void)));
						case 11:
							name = "$inline-enum:helper:not-an-escape:E";
							b.constNull(Enum(SymbolTable.intern("E")));
					}
					if (kind != 10)
						b.returnValue(b.constInt(42));
					bad.functions.push(b.finish(name, result, Ordinary));
					var error = "";
					try
						IrVerifier.verifyFunctions(bad, ["main" => true])
					catch (failure:Dynamic)
						error = ValueText.of(failure);
					if (!error.contains('IR inline enum "E" retains nominal value storage'))
						throw 'Missing invariant for $target inline=$inlineEnabled case=$kind: $error';
				}
			}
		println("PASS: inline enum operands, outputs, phis, fields, signatures and non-array descriptors fail closed on all targets/inlining modes");
	}
}
