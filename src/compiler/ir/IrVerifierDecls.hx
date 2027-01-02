package compiler.ir;

import compiler.core.Provides.ProviderOperation;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrIntrinsic;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrVerifier.IrInlineEnumChecks;
import compiler.ir.IrVerifier.IrSignature;
import compiler.ir.IrVerifier.IrVerifyFunctions;
import compiler.ir.IrVerifier.IrVerifyProgram;
import compiler.ir.IrVerifier.IrVerifyTable;
import compiler.ir.IrVerifyStage.IrVerifyAnswers;
import compiler.ir.passes.arrays.IrArrayFactory;
import compiler.ir.passes.arrays.IrValueArrayElementRewrite;
import compiler.ir.passes.arrays.IrValueArrayElements;
import compiler.ir.passes.enums.IrEnumTagStorage;
import compiler.ir.passes.enums.IrInlineEnumStorage;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.ir.passes.nullability.IrOptionalFieldPlaces;
import compiler.ir.passes.nullability.IrOptionalFieldStorage;
import compiler.ir.passes.nullability.IrOptionalScalarFlow;
import compiler.ir.passes.nullability.IrOptionalValueFlow;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.passes.values.IrValueLaneReference;
import compiler.ir.passes.values.IrValueLaneRuntime;

import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.Ir.IrInterface;
import compiler.ir.Ir.IrEnum;
import compiler.ir.Ir.IrCNativeArgumentMode;
import compiler.ir.IrFunction.IrFunctionKind;

/**
 * Program-level verification helpers split from `IrVerifier`: target-free checks, inline-enum lowering checks,
 * `prepare`, helper/ABI contract checks, and C-native declaration validation.
 */
@:allow(compiler.ir)
class IrVerifierDecls {
	/**
	 * Generated IR is the same for every target (ADR 0003 layer 4): it calls nothing the target lowering makes in a target's
	 * place (`IrTargetLowering.isTargetName`: typed array allocation, the runtime's concatenations of several strings and
	 * its unboxed number texts, `$hl:` and `$wasm` helpers), no empty array's singleton, which the array factory picks for
	 * its element's storage (`IrArrayFactory.EMPTY_PREFIX`), and nothing of the value array's storage, which the value array
	 * rewrite chooses (`IrValueArrayElementRewrite.isValueArrayName`), nor of an optional field's: its slots and helpers
	 * (`IrOptionalFieldStorage.isSlotName`, `IrSymbol.FLAG_OPTIONAL_FIELD`), which it names as places (`IrOptionalFieldPlaces`), though it does
	 * name the slots the declarations hold (a nullable scalar's, ADR 0023), and an optional
	 * value's boxes, which the optional scalar flow makes (`IrOptionalValueFlow.isBoundaryHelper`); an `ArraySet`'s auxiliary field says only whether it
	 * stores into its function's own new array, on an array that may be a view of other storage (`IrBody.OWN_STORAGE`).
	 */
	public static function verifyTargetFree(fn:IrFunction, declarations:IrObjectTable):Void {
		var body = fn.encodedBody();
		for (row in body.rows())
			switch body.opcode(row) {
				case IrOpcode.Call, IrOpcode.CNativeCall, IrOpcode.StaticClosure:
					var sym = body.symbol(row), name = sym.name;
					if (sym.hasFlag(compiler.ir.IrSymbol.FLAG_TARGET_LOWERING))
						throw new InternalError('IR verification failed for ${fn.name}: generated IR names "$name", which only a target makes');
					if (name.startsWith(IrArrayFactory.EMPTY_PREFIX))
						throw new InternalError('IR verification failed for ${fn.name}: generated IR names "$name", which only the array factory makes');
					if (IrValueArrayElementRewrite.isValueArrayName(name))
						throw new InternalError('IR verification failed for ${fn.name}: generated IR names "$name", which only the value array rewrite makes');
					if (sym.hasFlag(compiler.ir.IrSymbol.FLAG_OPTIONAL_FIELD))
						throw new InternalError('IR verification failed for ${fn.name}: generated IR names "$name", which only the optional field storage makes');
					if (IrOptionalValueFlow.isBoundaryHelper(name))
						throw new InternalError('IR verification failed for ${fn.name}: generated IR names "$name", which only the optional scalar flow makes');
				case IrOpcode.FieldGet, IrOpcode.FieldSet if (IrOptionalFieldStorage.isSlotName(body.symbol(row).name)
					&& !declares(declarations, body.valueType(body.operand(row, 0)), body.symbol(row).name)):
					throw new InternalError('IR verification failed for ${fn.name}: generated IR names the slot "${body.symbol(row).name}", which only the optional field storage makes');
				case IrOpcode.ArraySet if (body.aux(row) != 0
					&& (body.aux(row) != IrBody.OWN_STORAGE
					|| !IrTypeTools.mayViewOtherStorage(body.valueType(body.operand(row, 0))))):
					throw new InternalError('IR verification failed for ${fn.name}: an array store has auxiliary field ${body.aux(row)}');
				default:
			}
	}

	/** Whether the class of `type` or a base declares `field`: a nullable scalar's slot is declared (ADR 0023), an optional field's is not yet. */
	static function declares(declarations:IrObjectTable, type:IrType, field:String):Bool {
		var name:Null<String> = switch type {
			case Obj(ownerSym): var owner = ownerSym.name();
				owner;
			default: null;
		};
		while (name != null) {
			var object = declarations.get(name);
			if (object == null)
				return false;
			for (declared in object.fields)
				if (declared.name == field)
					return true;
			name = object.base;
		}
		return false;
	}

	/**
	 * Throws unless `object`, the result pair of a split nullable `scalar` (`IrNullableScalarFlow.RESULT_OBJECTS`), is a value of
	 * exactly its flag and its payload.
	 */
	static function checkNullableResultPair(object:IrObject, scalar:IrType):Void {
		var fields = object.fields;
		var scalarOk = switch scalar {
			case I32, I64, F32, F64, Bool: true;
			default: false;
		};
		if (!scalarOk || !object.isValue || fields.length != 2
			|| fields[0].name != IrNullableScalarFlow.RESULT_PRESENT || !fields[0].type.match(Bool)
			|| fields[1].name != IrNullableScalarFlow.RESULT_PAYLOAD || !IrTypeIdentity.same(fields[1].type, scalar))
			throw new InternalError('IR nullable result pair "${object.name}" of $scalar is not a value of its flag and payload');
	}

	/** Throws when row `row` of `fn` names an optional field place its stage left (`IrOptionalFieldPlaces`, the storage's copy). */
	static function placeResolved(fn:IrFunction, body:IrBody, row:Int):Void {
		var sym = body.symbol(row);
		if (sym.request.match(OptionalPlace(_)) || IrOptionalFieldPlaces.isLogicalOperation(sym.name))
			throw new InternalError('IR verification failed for ${fn.name}: "${sym.name}" was left by the optional field stages');
	}

	/** Physical values must not retain an inline enum's nominal boxed carrier. */

	public static function verifyInlineEnumsLowered(program:IrProgram):Void {
		var checks = inlineEnumChecks(program);
		if (checks != null)
			for (fn in program.functions)
				checks.check(fn);
	}

	/**
	 * The program's part of `verifyInlineEnumsLowered`, checked now, and the check of each function, which reads what `context`
	 * spells besides the function; null when the program has no inline enum.
	 */
	static function inlineEnumChecks(program:IrProgram, ?flags:Array<Int>):Null<IrInlineEnumChecks> {
		var selected = new SymbolMap<IrEnum>();
		for (declaration in program.enums)
			if (declaration.inlineStorage != null)
				selected.set(SymbolTable.intern(declaration.name), declaration);
		if (selected.isEmpty())
			return null;
		function forbidden(type:IrType):Null<String>
			return switch type {
				case Enum(nameSym): var name = nameSym.name();
					var id = SymbolTable.known(name);
					!id.isNone() && selected.exists(id) ? name : null;
				case Array(element), Iterator(element): switch element {
						// Containers retain their logical element descriptor; their values are lane handles.
						case Enum(_), Nullable(Enum(_)): null;
						default: forbidden(element);
					};
				case Nullable(element): forbidden(element);
				case Function(arguments, result):
					var found = forbidden(result);
					for (argument in arguments)
						if (found == null)
							found = forbidden(argument);
					found;
				default: null;
			};
		function check(type:IrType, where:String):Void {
			var name = forbidden(type);
			if (name != null)
				throw new InternalError('IR inline enum "$name" retains nominal value storage in $where');
		}
		// The hot checks build their message only when they fail: `check(type, 'operand ${fn.name}')` concatenated a string for every
		// operand of every instruction, passing or not.
		function fails(type:IrType):Bool
			return forbidden(type) != null;
		var escapes = new SymbolMap<Bool>(),
			nativeSymbols = new SymbolMap<String>();
		for (native in program.natives)
			nativeSymbols.set(SymbolTable.intern(native.name), native.symbol);
		var selectedTypes = new SymbolMap<IrEnum>();
		for (id => declaration in selected)
			selectedTypes.set(SymbolTable.intern(TypeKey.of(Enum(SymbolTable.intern(id.name()))).toString()),
				declaration);
		// The escape helpers are providers: with the functions' flags (`functionFlags`), only those are read.
		var functions = program.functions;
		for (position in 0...functions.length) {
			if (flags != null && flags[position] & IrVerifier.PROVIDER == 0)
				continue;
			var fn = functions[position];
			switch fn.kind {
				case Provider(subject, operation):
					var subjectId = SymbolTable.known(TypeKey.of(subject).toString());
					var declaration = subjectId.isNone() ? null : selectedTypes.get(subjectId);
					var inlineStorage = declaration == null ? null : declaration.inlineStorage;
					if (inlineStorage != null) {
						var box = operation == compiler.core.Provides.ProviderOperations
							.detailed(compiler.core.Provides.ProviderOperation.InlineEnumHelper, "box"),
							unbox = operation == compiler.core.Provides.ProviderOperations
								.detailed(compiler.core.Provides.ProviderOperation.InlineEnumHelper, "unbox"),
							storage:IrType = Obj(SymbolTable.intern(inlineStorage));
						if ((box || unbox)
							&& fn.arguments.length == 1
							&& IrVerifier.sameType(fn.arguments[0].type, box ? storage : Dyn)
							&& IrVerifier.sameType(fn.result, box ? Dyn : storage))
							escapes.set(SymbolTable.intern(fn.name), true);
					}
				default:
			}
		}

		for (object in program.objects)
			for (field in object.fields) {
				if (fails(field.type))
					check(field.type, 'field ${object.name}.${field.name}');
				if (field.nonNull == true && !validDeclaredNonNullType(field.type))
					throw new InternalError('IR object field ${object.name}.${field.name} is marked nonNull with non-reference type ${field.type}');
			}
		for (field in program.staticFields) {
			if (fails(field.type))
				check(field.type, 'static field ${field.name}');
			if (field.nonNull == true && !validDeclaredNonNullType(field.type))
				throw new InternalError('IR static field ${field.name} is marked nonNull with non-reference type ${field.type}');
		}
		for (contract in program.interfaces)
			for (method in contract.methods) {
				for (argument in method.arguments)
					if (fails(argument))
						check(argument, 'interface ${contract.name}.${method.name}');
				if (fails(method.result))
					check(method.result, 'interface result ${contract.name}.${method.name}');
			}
		for (native in program.natives) {
			for (argument in native.arguments)
				if (fails(argument))
					check(argument, 'native ${native.name}');
			if (fails(native.result))
				check(native.result, 'native result ${native.name}');
		}
		for (native in program.cNatives) {
			for (argument in native.arguments)
				if (fails(argument))
					check(argument, 'C native ${native.name}');
			if (fails(native.result))
				check(native.result, 'C native result ${native.name}');
		}
		// A function's check reads the selected enums, the escape helpers and the native symbols besides the function itself.
		var selectedNames = [for (id in selected.keys()) id.name()],
			escapeNames = [for (id in escapes.keys()) id.name()];
		std.Comparison.sort(selectedNames);
		std.Comparison.sort(escapeNames);
		var context = selectedNames.join(",")
			+ "|"
			+ escapeNames.join(",")
			+ "|"
			+ [for (native in program.natives) native.name + "=" + native.symbol].join(",");
		return new IrInlineEnumChecks(context, function(fn:IrFunction):Void {
			var original = IrFunction.originalOf(fn.name, fn.kind),
				originalId = SymbolTable.known(original);
			if (!originalId.isNone() && escapes.exists(originalId))
				return;
			if (original != fn.name) {
				var helperEnum:Null<String> = if (original.startsWith("$inline-enum:helper:box:"))
					original.removePrefix("$inline-enum:helper:box:");
				else if (original.startsWith("$inline-enum:helper:unbox:"))
					original.removePrefix("$inline-enum:helper:unbox:");
				else
					null;
				if (helperEnum != null) {
					var enumId = SymbolTable.known(helperEnum);
					if (!enumId.isNone() && selected.exists(enumId))
						return;
				}
			}
			for (argument in fn.arguments)
				if (fails(argument.type))
					check(argument.type, 'argument ${fn.name}');
			if (fails(fn.result))
				check(fn.result, 'result ${fn.name}');
			var body = fn.encodedBody(), descriptors:Null<Map<Int, IrType>> = null;
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.TypeValue && forbidden(body.typeOperand(row)) != null) {
					if (descriptors == null)
						descriptors = [];
					descriptors.set(body.output(row), body.typeOperand(row));
				}
			var anyDescriptors = descriptors != null;
			// A descriptor of a forbidden type may only be the second argument of the calls that allocate or test by it; `row` is the
			// use's row, or -1 for a use that is not an operand (a binding, a phi input, a terminator's).
			function descriptorUse(value:IrValueId, row:Int):Void {
				var table = descriptors;
				var type = table == null ? null : table.get(value);
				if (type == null)
					return;
				var valid = false;
				if (row >= 0 && body.opcode(row) == IrOpcode.Call && body.operandCount(row) > 1
					&& body.operand(row, 1) == value) {
					var callee = body.symbol(row).name,
						calleeId = SymbolTable.known(callee),
						symbol = calleeId.isNone() ? null : nativeSymbols.get(calleeId);
					if (symbol == null)
						symbol = callee;
					if (symbol == "__value_array_alloc" || symbol == "__value_array_retype"
						|| symbol == "__array_alloc_typed_ref")
						valid = switch body.valueType(body.output(row)) {
							case Array(element): IrVerifier.sameType(element, type);
							default: false;
						};
					else if (symbol == "__std_is_exact_type" && bridgeAccepts(fn, type))
						valid = fn.arguments.length == 1 && IrVerifier.sameType(fn.arguments[0].type, Dyn)
							&& IrVerifier.sameType(fn.result, Bool);
					else if ((symbol == "__std_is_exact_type" || symbol == "__std_is_of_type")
						&& IrVerifier.testsByEnumDescriptor(fn))
						valid = switch type {
							case Enum(nameSym): var name = nameSym.name();
								var expected = fn.kind.match(EnumDynamicEquality(_)) ? 2 : 1,
									allDynamic = fn.arguments.length == expected;
								for (argument in fn.arguments)
									if (!IrVerifier.sameType(argument.type, Dyn))
										allDynamic = false;
								var enumId = SymbolTable.known(name);
								!enumId.isNone() && selected.exists(enumId) && allDynamic
									&& IrVerifier.sameType(fn.result, Bool);
							default: false;
						};
				}
				if (!valid)
					check(type, 'non-array descriptor use ${fn.name}');
			}
			for (index in 0...body.bindingCount()) {
				var value = body.bindingValue(index), type = body.valueType(value);
				if (fails(type))
					check(type, 'debug binding ${fn.name}');
				if (anyDescriptors)
					descriptorUse(value, -1);
			}
			for (row in body.rows()) {
				var opcode = body.opcode(row), out = body.output(row);
				if (out.exists() && fails(body.valueType(out)))
					check(body.valueType(out), 'instruction output ${fn.name}');
				var use = opcode == IrOpcode.Phi || opcode.isTerminator() ? -1 : row;
				for (index in 0...body.operandCount(row)) {
					var input = body.operand(row, index), type = body.valueType(input);
					if (fails(type))
						check(type, (opcode == IrOpcode.Phi ? 'phi input ' : opcode.isTerminator()
							? 'terminator ' : 'instruction operand ')
							+ fn.name);
					if (anyDescriptors)
						descriptorUse(input, use);
				}
				if (opcode == IrOpcode.MakeEnum) {
					var enumName = body.symbol(row).name, enumId = SymbolTable.known(enumName);
					if (!enumId.isNone() && selected.exists(enumId))
						check(Enum(SymbolTable.intern(enumName)), 'boxed constructor ${fn.name}');
				}
			}
		});
	}

	/** Whether `fn` is the Dynamic bridge's test of a value array of `element` (`IrValueArrayBridge`), which tests by its descriptor. */
	static function bridgeAccepts(fn:IrFunction, element:IrType):Bool
		return switch fn.kind {
			case Provider(subject, operation): operation == ProviderOperation.ValueArrayBridgeAccepts
				&& IrVerifier.sameType(subject, element);
			default: false;
		};

	/**
	 * Checks what the program declares and how its functions fit together, and gives what the check of each function reads of the
	 * program (`IrVerifyProgram.verify`). With `checkBodies` (`CompileOptions.checkIrBody`), each function verified must also
	 * have a body whose layout is consistent (`IrBody.layoutDifference`).
	 */
	public static function prepare(program:IrProgram, checkBodies:Bool, ?flags:Array<Int>,
			?names:compiler.ir.pipeline.IrFunctionIndex, eagerSignatures = false):IrVerifyProgram {
		var functions = program.functions,
			flagsOf = flags != null ? flags : [for (fn in functions) IrVerifier.functionFlags(fn)],
			functionsByName = names != null ? names : new compiler.ir.pipeline.IrFunctionIndex("verifier", functions),
			index = IrProgramIndex.of(program);
		// The column holds the last function of each name, so a function it does not hold shares its name with a later one.
		for (fn in functions)
			if (!functionsByName.holds(fn))
				throw new InternalError('Duplicate IR function "${fn.name}"');
		var natives = new SymbolMap<IrSignature>();
		for (native in program.natives) {
			IrVerifier.addSignature(natives, native.name, native.arguments, native.result);
			var storage = IrValueLaneRuntime.storageOperation(native);
			if (storage != null)
				verifyLaneStorage(native, storage);
		}
		for (native in program.cNatives)
			verifyCNative(native);
		for (native in program.cNatives)
			IrVerifier.addSignature(natives, native.name, native.arguments, native.result);
		for (id in natives.keys()) {
			var name = id.name();
			if (functionsByName.find(name) != null)
				throw new InternalError('Duplicate IR function "$name"');
		}
		var objects = index.objectsByName(),
			enums = index.enumsByName(),
			enumsById = index.enumsById(),
			objectTable = IrObjectTable.ofIndex(index);
		var held = new IrVerifyFunctions(program, functions, functionsByName, natives, enumsById, objectTable,
			eagerSignatures);
		var signature = held.signature;
		for (position in 0...functions.length)
			if (flagsOf[position] & IrVerifier.CLOSURE_CAST != 0)
				held.addClosureCast(functions[position]);
		var physicalValues = new SymbolMap<Bool>();
		for (object in program.objects) {
			if (objects.get(object.name) != object)
				throw new InternalError('Duplicate IR object "${object.name}"');
			for (field in object.fields)
				if (!nativeWidthAgrees(field))
					throw new InternalError('The C layout of "${object.name}.${field.name}" disagrees with its width type: '
						+ '${IrTypeIdentity.text(field.type)}, native ${field.nativeLayout}');
		}
		for (object in program.objects)
			if (object.isValue) {
				var name = object.name + ".new",
					fn = functionsByName.find(name);
				if (fn != null) {
					if (!IrVerifier.sameType(fn.result, Obj(SymbolTable.intern(object.name))))
						throw new InternalError('IR value constructor "$name" must return its value');
					if (fn.arguments.length > 0 && fn.arguments[0].name == "this")
						throw new InternalError('IR value constructor "$name" must not take a receiver');
				} else {
					var nameId = SymbolTable.known(name);
					var constructor = nameId.isNone() ? null : natives.get(nameId);
					if (constructor != null && !IrVerifier.sameType(constructor.result,
						Obj(SymbolTable.intern(object.name))))
						throw new InternalError('IR value constructor "$name" must return its value');
				}
			}
		// A method slot has one physical signature, its topmost declaration's. An override in it with another one is handed
		// values it does not expect when called through the slot (IrOverrideBridges gives such overrides a bridge). Calls are
		// checked against their receiver's own entry, so with every entry agreeing with its slot, calls agree with it too.
		for (object in program.objects) {
			final objectBase = object.base;
			if (objectBase != null)
				for (method in object.methods) {
					var ownFn = functionsByName.findSymbol(method.functionName);
					if (ownFn != null) {
						var slotFn:Null<IrFunction> = null,
							slotNative:Null<IrSignature> = null,
							current = objects.get(objectBase);
						while (current != null) {
							for (baseMethod in current.methods)
								if (baseMethod.name == method.name) {
									var declared = functionsByName.findSymbol(baseMethod.functionName);
									if (declared != null) {
										slotFn = declared;
										slotNative = null;
									} else {
										var natId = SymbolTable.known(baseMethod.functionName.name);
										var nat = natId.isNone() ? null : natives.get(natId);
										if (nat != null) {
											slotNative = nat;
											slotFn = null;
										}
									}
								}
							final currentBase = current.base;
							current = currentBase == null ? null : objects.get(currentBase);
						}
						if (slotFn != null) {
							if (ownFn != slotFn && !IrVerifierBody.sameFunctionSlotSignature(ownFn, slotFn)) {
								var own = IrVerifier.signatureOf(ownFn), slot = IrVerifier.signatureOf(slotFn);
								throw new InternalError('IR override "${method.functionName}" of slot "${method.name}" takes ${own.arguments.slice(1)} and returns ${own.result}, but the slot takes ${slot.arguments.slice(1)} and returns ${slot.result}');
							}
						} else if (slotNative != null) {
							var own = IrVerifier.signatureOf(ownFn);
							if (!IrVerifierBody.sameSlotSignature(own, slotNative))
								throw new InternalError('IR override "${method.functionName}" of slot "${method.name}" takes ${own.arguments.slice(1)} and returns ${own.result}, but the slot takes ${slotNative.arguments.slice(1)} and returns ${slotNative.result}');
						}
						continue;
					}
					var ownId = SymbolTable.known(method.functionName.name);
					var own = ownId.isNone() ? null : natives.get(ownId);
					if (own == null)
						continue;
					var slot = IrVerifierBody.slotSignature(objectTable, objectBase, method.name, signature);
					if (slot != null && !IrVerifierBody.sameSlotSignature(own, slot))
						throw new InternalError('IR override "${method.functionName}" of slot "${method.name}" takes ${own.arguments.slice(1)} and returns ${own.result}, but the slot takes ${slot.arguments.slice(1)} and returns ${slot.result}');
				}
		}
		// Each enum first, so a storage it names wrongly is reported as its own fault, not as the storage object's.
		for (enumDecl in program.enums) {
			if (enums.get(enumDecl.name) != enumDecl)
				throw new InternalError('Duplicate IR enum "${enumDecl.name}"');
			if (enumDecl.declaration != null) {
				if (enumDecl.declaration == enumDecl.name)
					throw new InternalError('IR enum "${enumDecl.name}" cannot specialize itself');
				var base = enums.get(enumDecl.declaration);
				if (base == null || base.declaration != null)
					throw new InternalError('IR enum "${enumDecl.name}" references invalid base declaration "${enumDecl.declaration}"');
			}
			IrInlineEnumStorage.validate(enumDecl, objectTable);
		}
		// Private enum records and values containing opaque references need logical escape adapters.
		for (object in program.objects) {
			var roles = (object.boxedValue != null ? 1 : 0) + (object.inlineEnum != null ? 1 : 0)
				+ (object.optionalComponents != null ? 1 : 0) + (object.nullableResult != null ? 1 : 0);
			if (roles > 1)
				throw new InternalError('IR object "${object.name}" declares more than one generated role');
			if (object.boxedValue != null) {
				if (object.isValue || object.boxedValue == object.name)
					throw new InternalError('Invalid IR value box object "${object.name}"');
				var target = objects.get(object.boxedValue);
				if (target == null || !target.isValue)
					throw new InternalError('IR value box "${object.name}" references non-value "${object.boxedValue}"');
			}
			if (object.inlineEnum != null) {
				if (!object.isValue)
					throw new InternalError('IR inline enum storage "${object.name}" must be a value object');
				// Storage of an enum that keeps no inline storage is unused; storage another enum's names is a mismatch.
				var owner = enums.get(object.inlineEnum);
				if (owner != null && owner.inlineStorage != null && owner.inlineStorage != object.name)
					throw new InternalError('IR inline enum storage "${object.name}" does not match enum "${object.inlineEnum}"');
				physicalValues.set(SymbolTable.intern(object.name), true);
			}
			var components = object.optionalComponents;
			if (components != null) {
				if (!object.isValue || components == object.name)
					throw new InternalError('IR optional components "${object.name}" must be a value object other than its value');
				var value = objects.get(components);
				if (value != null && !value.isValue)
					throw new InternalError('IR optional components "${object.name}" hold non-value "$components"');
			}
			var resultScalar = object.nullableResult;
			if (resultScalar != null)
				checkNullableResultPair(object, resultScalar);
		}
		var physicalTable = new IrVerifyTable<Bool>(IrVerifyProgram.PHYSICAL_VALUES, (key:String) -> {
			var id = SymbolTable.known(key);
			id.isNone() ? null : physicalValues.get(id);
		}, (key:String) -> {
			var id = SymbolTable.known(key);
			!id.isNone() && physicalValues.exists(id);
		}, (id:SymbolId) -> physicalValues.get(id));
		var changed = true;
		while (changed) {
			changed = false;
			for (object in program.objects) {
				if (!object.isValue)
					continue;
				var objId = SymbolTable.intern(object.name);
				if (!physicalValues.exists(objId))
					for (field in object.fields)
						if (IrVerifierBody.requiresLogicalValueAdapter(field.type, physicalTable)) {
							physicalValues.set(objId, true);
							changed = true;
							break;
						}
			}
		}
		var interfaces = index.interfacesByName();
		for (interfaceDecl in program.interfaces)
			if (interfaces.get(interfaceDecl.name) != interfaceDecl)
				throw new InternalError('Duplicate IR interface "${interfaceDecl.name}"');
		var inlineEnums = inlineEnumChecks(program, flagsOf);
		IrEnumTagStorage.verify(program);
		var globals = index.staticFieldsByName();
		for (field in program.staticFields)
			if (globals.get(field.name) != field)
				throw new InternalError('Duplicate IR static field "${field.name}"');
		for (position in 0...functions.length)
			checkHelper(functions[position], flagsOf[position], objectTable, enumsById, functionsByName);
		// Carrier results are permitted only for an actual reference leaf in a lane array.
		for (position in 0...functions.length)
			if (flagsOf[position] & IrVerifier.LANE_CHECKED != 0)
				held.addCarrierSlot(functions[position]);
		if (signature(program.entryPoint) == null)
			throw new InternalError('Unknown IR entry point "${program.entryPoint}"');
		// A class id proves a class only where the ids are the program's (IrExactTypeFacts).
		var classIds = program.classIds.ofProgram ? program.classIds.ids : null;
		var objectsById = index.objectsById(),
			interfacesById = index.interfacesById(),
			closureCasts = held.closureCasts,
			carrierSlots = held.carrierSlots;
		return new IrVerifyProgram(checkBodies, inlineEnums, held,
			new IrVerifyTable<IrSignature>(IrVerifyProgram.SIGNATURES, signature, (key:String) -> false),
			new IrVerifyTable<IrObject>(IrVerifyProgram.OBJECTS, (key:String) -> objects.get(key),
			(key:String) -> objects.exists(key), (id:SymbolId) -> objectsById.get(id)),
			new IrVerifyTable<IrInterface>(IrVerifyProgram.INTERFACES, (key:String) -> interfaces.get(key),
			(key:String) -> interfaces.exists(key), (id:SymbolId) -> interfacesById.get(id)),
			new IrVerifyTable<IrEnum>(IrVerifyProgram.ENUMS, (key:String) -> enums.get(key),
			(key:String) -> enums.exists(key), (id:SymbolId) -> enumsById.get(id)),
			new IrVerifyTable<IrType>(IrVerifyProgram.GLOBALS, (key:String) -> {
				var field = globals.get(key);
				field == null ? null : field.type;
			}, (key:String) -> globals.exists(key)),
				new IrVerifyTable<Bool>(IrVerifyProgram.SCALAR_FUNCTIONS,
				(key:String) -> {
			var target = held.index.find(key);
			target != null && IrFunction.isScalarAbiKind(target.kind) ? true : null;
		},
			(key:String) -> false),
			new IrVerifyTable<Bool>(IrVerifyProgram.CARRIER_SLOTS, (key:String) -> {
			var id = SymbolTable.known(key);
			id.isNone() ? null : carrierSlots.get(id);
		}, (key:String) -> {
			var id = SymbolTable.known(key);
			!id.isNone() && carrierSlots.exists(id);
		}, (id:SymbolId) -> carrierSlots.get(id)),
			new IrVerifyTable<Bool>(IrVerifyProgram.PHYSICAL_VALUES, (key:String) -> {
			var id = SymbolTable.known(key);
			id.isNone() ? null : physicalValues.get(id);
		}, (key:String) -> {
			var id = SymbolTable.known(key);
			!id.isNone() && physicalValues.exists(id);
		}, (id:SymbolId) -> physicalValues.get(id)),
			new IrVerifyTable<String>(IrVerifyProgram.CLOSURE_CASTS, (key:String) -> {
			var id = SymbolTable.known(key);
			id.isNone() ? null : closureCasts.get(id);
		}, (key:String) -> {
			var id = SymbolTable.known(key);
			!id.isNone() && closureCasts.exists(id);
		}, (id:SymbolId) -> closureCasts.get(id)),
			new IrVerifyTable<Int>(IrVerifyProgram.CLASS_IDS,
			(key:String) -> {
			var table = classIds;
			table == null ? null : table.get(key);
		},
			(key:String) -> false));
	}

	/**
	 * The checks of `fn` against its declaration that `prepare` makes by its `flags` (`functionFlags`), besides its closure cast
	 * and its lane carrier slot: of a scalar closure, value array, value-lane runtime, Dynamic boundary, enum or optional helper,
	 * and of a copy in another ABI.
	 */
	static function checkHelper(fn:IrFunction, flags:Int, objects:IrObjectTable,
			enums:SymbolMap<IrEnum>, functions:compiler.ir.pipeline.IrFunctionIndex):Void {
		if (flags & IrVerifier.ABI_COPY != 0)
			verifyCopy(fn, functions);
		if (flags & IrVerifier.SCALAR_CLOSURE != 0)
			verifyScalarClosure(fn, objects);
		if (flags & IrVerifier.VALUE_ARRAY_HELPER != 0)
			verifyValueArrayHelper(fn);
		if (flags & IrVerifier.VALUE_LANE_RUNTIME != 0)
			verifyValueLaneRuntime(fn);
		if (flags & IrVerifier.DYNAMIC_HELPER != 0)
			verifyDynamicHelper(fn);
		if (flags & IrVerifier.ENUM_HELPER != 0)
			verifyEnumHelper(fn, enums);
		if (flags & IrVerifier.OPTIONAL_HELPER != 0)
			verifyOptionalHelper(fn, objects);
	}

	/**
	 * A copy of a function in another ABI (`ScalarArguments`, `OptionalScalar`) against the declaration it carries, which passes
	 * and backends read for what the copy stands for (`IrFunction.declarationOf`): it does not name itself as its original, the
	 * original, while the program holds it, is of the kind declared, and a copy of a typed dispatcher or entry takes the receiver
	 * its declaration does, as the backends' typed method tables call it (`IrTypedDispatch`). A type matches as declared or as
	 * Wasm's Dynamic erasure rewrites it.
	 */
	static function verifyCopy(fn:IrFunction, functions:compiler.ir.pipeline.IrFunctionIndex):Void {
		function invalid(why:String):InternalError
			return new InternalError('Invalid ABI copy "${fn.name}": $why');
		var copied = switch fn.kind {
			case ScalarArguments(original, declaration), OptionalScalar(original, declaration):
				{original: original, declaration: declaration};
			default: throw invalid("it is not declared as one");
		};
		if (copied.original == fn.name)
			throw invalid("it names itself as its original");
		var original = functions.find(copied.original);
		if (original != null && !compiler.ir.codec.IrFunctionStateEquality.sameKind(original.kind, copied.declaration))
			throw invalid('it declares its original "${copied.original}" ${IrVerifyAnswers.kindPrint(copied.declaration)}, '
				+ 'which is ${IrVerifyAnswers.kindPrint(original.kind)}');
		var receiver:Null<IrType> = switch IrFunction.declarationOf(copied.declaration) {
			case Provider(_, operation) if (IrProviders.hasBase(operation, ProviderOperation.TypedDispatchEntry)): Dyn;
			case Provider(subject, operation) if (IrProviders.hasBase(operation, ProviderOperation.DynamicDispatch)):
				subject;
			default: null;
		};
		if (receiver != null
			&& (fn.arguments.length == 0 || !(IrVerifier.sameType(fn.arguments[0].type, receiver)
			|| IrVerifier.sameType(fn.arguments[0].type, IrTypeTools.erase(receiver)))))
			throw invalid('a copy of a typed dispatcher or entry takes its receiver as ${IrTypeIdentity.text(receiver)}');
	}

	/** The text of the target type `fn` casts closures to, when it is a closure cast: no two functions may cast to one type. */
	static function closureCastKey(fn:IrFunction):Null<String>
		return switch fn.kind {
			case ClosureCast(target): IrTypeIdentity.text(target);
			default: null;
		};

	/**
	 * Checks `fn`, of a kind `prepare` checks against the lanes (`LANE_CHECKED`), and gives whether it writes when it is a lane
	 * carrier accessor, else null.
	 */
	static function carrierSlot(fn:IrFunction, enumList:Array<IrEnum>, objectTable:IrObjectTable,
			laneValues:IrInlineValueLayout):Null<Bool> {
		switch fn.kind {
			case EnumTagAdapter(type, box):
				switch type {
					case EnumTag(_):
					default: throw new InternalError("Enum tag adapter requires a tag type");
				}
				if (fn.arguments.length != 1
					|| !IrVerifier.sameType(fn.arguments[0].type, box ? type : Dyn)
					|| !IrVerifier.sameType(fn.result, box ? Dyn : type))
					throw new InternalError("Invalid enum tag adapter signature");
			case ValueArraySlot(namespace, _, operation):
				if (namespace < 0)
					throw new InternalError("Invalid value-array slot namespace");
				switch operation {
					case Read(slot, _, _), Write(slot, _, _):
						if (slot < 0) throw new InternalError("Invalid value-array slot");
					default:
				}
			default:
		}
		var access = switch fn.kind {
			case ValueArraySlot(_, element, Read(_, path, true)): {element: element, path: path, write: false};
			case ValueArraySlot(_, element, Write(_, path, true)): {element: element, path: path, write: true};
			default: null;
		};
		if (access == null)
			return null;
		var fieldFound = false;
		var stored = switch access.element {
			case Enum(nameSym), Nullable(Enum(nameSym)): var name = nameSym.name();
				var resolved = IrInlineEnumStorage.resolve(enumList, objectTable, name);
				if (resolved == null)
					throw new InternalError("Lane carrier accessor requires inline enum storage");
				resolved;
			default: access.element;
		};
		for (slot in laneValues.slots(stored))
			if (!slot.isPresence && IrValueLaneReference.isCarrier(slot.type)
				&& IrVerifierBody.sameCarrierPath(IrInlineValueLayout.sourcePath(slot.path), access.path))
				fieldFound = true;
		if (!fieldFound
			|| fn.arguments.length != (access.write ? 3 : 2)
			|| !IrVerifier.sameType(fn.arguments[0].type, Array(access.element))
			|| !IrVerifier.sameType(fn.arguments[1].type, I32)
			|| (access.write ? !IrValueLaneReference.isCarrier(fn.arguments[2].type)
			|| !IrVerifier.sameType(fn.result, Void) : !IrValueLaneReference.isCarrier(fn.result)))
			throw new InternalError('Invalid lane carrier accessor signature for "${fn.name}"');
		return access.write;
	}

	/**
	 * A value array helper's declared operation (`isValueArrayOperation`) against its signature: the array of its element (an
	 * iterator over it, for the iterator's next) it works on, the indexes and lengths as `I32`, the Dynamic bridge's and the
	 * constructors' sides exactly, and the element a boundary moves in or out as a type other than `Void`; an optional boundary's
	 * element is an optional value object, which it moves in its components wrapper (`IrOptionalScalarFlow.wrapperName`).
	 */

	static function verifyValueArrayHelper(fn:IrFunction):Void {
		function invalid(why:String):InternalError
			return new InternalError('Invalid value array helper "${fn.name}": $why');
		var declared = switch fn.kind {
			case Provider(subject, operation) if (IrVerifier.isValueArrayOperation(IrProviders.base(operation))):
				{element: subject, operation: IrProviders.base(operation)};
			default: throw invalid("it is not declared as one");
		};
		var element = declared.element, operation = declared.operation, array:IrType = Array(element);
		var wrapper:Null<IrType> = !IrValueArrayElements.isOptionalBoundary(operation) ? null : switch element {
			case Nullable(Obj(nameSym)): var name = nameSym.name();
				Obj(SymbolTable.intern(IrOptionalScalarFlow.wrapperName(name)));
			default: throw invalid("an optional boundary serves an array of optional value objects");
		};
		// A type the declaration gives is in the signature as declared, or as the Wasm backends' Dynamic erasure represents it: it
		// rewrites every signature (`IrDynamicErasure`) and keeps the declarations.
		function represents(declared:IrType, type:IrType):Bool
			return IrVerifier.sameType(declared, type) || IrVerifier.sameType(IrTypeTools.erase(declared), type);
		// Whether the arguments are `shape` and the result is `result`, a null in either standing for the moved element.
		function fits(shape:Array<Null<IrType>>, result:Null<IrType>):Bool {
			if (fn.arguments.length != shape.length)
				return false;
			var types = [for (argument in fn.arguments) argument.type].concat([fn.result]),
				expected = shape.concat([result]);
			for (index in 0...types.length) {
				var type = expected[index];
				if (type == null) {
					final wrap = wrapper;
					if (types[index].match(Void) || (wrap != null && !represents(wrap, types[index])))
						return false;
				} else if (!represents(type, types[index]))
					return false;
			}
			return true;
		}
		var valid = switch operation {
			case ProviderOperation.ValueArrayGet, ProviderOperation.ValueArrayOptionalGet,
				ProviderOperation.ValueArrayPlaceRead: fits([array, I32], null);
			case ProviderOperation.ValueArraySet, ProviderOperation.ValueArrayOptionalSet,
				ProviderOperation.ValueArrayInsert, ProviderOperation.ValueArrayOptionalInsert,
				ProviderOperation.ValueArrayPlaceWrite: fits([array, I32, null], Void);
			case ProviderOperation.ValueArrayPush, ProviderOperation.ValueArrayOptionalPush,
				ProviderOperation.ValueArrayUnshift,
				ProviderOperation.ValueArrayOptionalUnshift: fits([array, null], I32);
			case ProviderOperation.ValueArrayPop, ProviderOperation.ValueArrayOptionalPop,
				ProviderOperation.ValueArrayShift,
				ProviderOperation.ValueArrayOptionalShift: fits([array], null);
			case ProviderOperation.ValueArrayIteratorNext: fits([Iterator(element)], null);
			// A specialized value method takes the element's place (the array and the index), then the method's own arguments.
			case ProviderOperation.ValueArrayMethod: fn.arguments.length >= 2 && represents(array, fn.arguments[0].type)
				&& IrVerifier.sameType(fn.arguments[1].type, I32);
			case ProviderOperation.ValueArrayAllocate: fits([I32], array);
			case ProviderOperation.ValueArrayRetype: fits([Array(Dyn)], array);
			case ProviderOperation.ValueArrayBridgeRead: fits([array, I32], Dyn);
			case ProviderOperation.ValueArrayBridgeWrite: fits([array, I32, Dyn, Bool], Void);
			case ProviderOperation.ValueArrayBridgeAccepts: fits([Dyn], Bool);
			default: false;
		};
		if (!valid)
			throw invalid('its signature does not fit its operation "$operation" on ${IrTypeIdentity.text(array)}: ('
				+ [for (argument in fn.arguments) IrTypeIdentity.text(argument.type)].join(", ") + ') -> '
				+ IrTypeIdentity.text(fn.result));
	}

	/** A lane storage native (`IrLaneStorageOperation`, by its runtime symbol) against its primitive's exact signature. */
	static function verifyLaneStorage(native:IrNative, operation:IrLaneStorageOperation):Void {
		var expected = IrValueLaneRuntime.storageSignature(operation),
			valid = native.arguments.length == expected.arguments.length && IrVerifier.sameType(native.result,
				expected.result);
		for (index in 0...native.arguments.length)
			valid = valid && IrVerifier.sameType(native.arguments[index], expected.arguments[index]);
		if (!valid)
			throw new InternalError('Invalid lane storage primitive "${native.name}": its signature does not fit its operation "'
				+ IrValueLaneRuntime.storageText(operation) + '": ('
				+ [for (type in native.arguments) IrTypeIdentity.text(type)].join(", ") + ') -> '
				+ IrTypeIdentity.text(native.result));
	}

	/**
	 * A scalar closure helper's declared closure type and role (`IrScalarClosureRole`) against its signature: what each role takes
	 * and returns as `Dynamic` and `Bool` exactly, the erased closure type exactly, and the closures it takes or returns in the scalar
	 * call ABI by their shape, nullable only for the roles that serve a nullable closure type.
	 */
	static function verifyScalarClosure(fn:IrFunction, objects:IrObjectTable):Void {
		function invalid(why:String):InternalError
			return new InternalError('Invalid scalar closure helper "${fn.name}": $why');
		var declared = switch fn.kind {
			case ScalarClosure(type, role): {type: type, role: role};
			default: throw invalid("it is not declared as one");
		};
		var nullable = declared.type.match(Nullable(_)),
			callable = switch declared.type {
				case Nullable(inner): inner;
				default: declared.type;
			},
				arity = switch callable {
			case Function(arguments, _): arguments.length;
			default: throw invalid("its closure type is not a function type");
		};
		if (nullable && !declared.role.match(Erase | Restore))
			throw invalid("only erasures and restorations serve a nullable closure type");
		var erasedCallable:IrType = Function([for (_ in 0...arity) Dyn], Dyn),
			erased = nullable ? Nullable(erasedCallable) : erasedCallable;
		function isClosure(type:IrType):Bool
			return switch type {
				case Nullable(Function(_, _)): nullable;
				case Function(_, _): !nullable;
				default: false;
			};
		function environmentClosure(type:IrType):Null<IrType> {
			var object = switch type {
				case Obj(nameSym): var name = nameSym.name();
					objects.get(name);
				default: null;
			};
			if (object == null || object.isValue || object.fields.length != 1 || object.fields[0].name != "closure")
				return null;
			return object.fields[0].type;
		}
		var arguments = fn.arguments;
		switch declared.role {
			case SignatureCheck:
				if (arguments.length != 1 || !IrVerifier.sameType(arguments[0].type, Dyn)
					|| !IrVerifier.sameType(fn.result, Bool))
					throw invalid("a signature check takes a Dynamic closure and returns Bool");
			case Erase:
				if (arguments.length != 1 || !isClosure(arguments[0].type) || !IrVerifier.sameType(fn.result, erased))
					throw invalid("an erasure takes the closure and returns it erased");
			case Restore:
				if (arguments.length != 1 || !IrVerifier.sameType(arguments[0].type, Dyn) || !isClosure(fn.result))
					throw invalid("a restoration takes a Dynamic closure and returns the closure");
			case ErasedCall:
				var held = arguments.length == 0 ? null : environmentClosure(arguments[0].type);
				if (arguments.length != arity + 1 || held == null || !isClosure(held)
					|| !IrVerifier.sameType(fn.result, Dyn))
					throw invalid("an erased call takes the environment holding the closure, then each argument as Dynamic");
				for (index in 1...arguments.length)
					if (!IrVerifier.sameType(arguments[index].type, Dyn))
						throw invalid("an erased call takes each argument as Dynamic");
			case RestoredCall:
				var held = arguments.length == 0 ? null : environmentClosure(arguments[0].type);
				if (held == null || !IrVerifier.sameType(held, erased))
					throw invalid("a restored call takes the environment holding the erased closure first");
		}
	}

	/**
	 * A portable lane-array runtime helper's declared role (`IrValueLaneRole`) against its signature: every role operates on
	 * `Array(Dyn)` and scalar arguments/results with an exact signature shared by Wasm and the native-runtime C generator.
	 */
	/**
	 * A Dynamic boundary helper's declared operation (`isDynamicOperation`) against its signature: a checked cast, an interface unbox
	 * and an interface cast take a `Dynamic` and give their subject, a value object for the unbox and an interface for the cast; an
	 * interface or generic owner type test takes a `Dynamic` and gives a `Bool`; a box's method takes the box, a typed dispatch entry
	 * and an erased generic owner's operation take their receiver as a `Dynamic`, and a typed dispatcher takes the interface it
	 * serves. A type matches as declared, or as Wasm's Dynamic erasure or the closed enum tag ABI rewrites it.
	 */
	static function verifyDynamicHelper(fn:IrFunction):Void {
		function invalid(why:String):InternalError
			return new InternalError('Invalid Dynamic boundary helper "${fn.name}": $why');
		var declared = switch fn.kind {
			case Provider(subject, operation) if (IrVerifier.isDynamicOperation(IrProviders.base(operation))):
				{subject: subject, operation: IrProviders.base(operation)};
			default: throw invalid("it is not declared as one");
		};
		var subject = declared.subject, operation = declared.operation;
		// Wasm's Dynamic erasure (`IrDynamicErasure`), the closed enum tag ABI (`IrClosedEnumTagAbi`), and the scalar closure
		// ABI (`IrScalarArguments`) rewrite signatures and keep the declarations.
		function represents(declared:IrType, type:IrType):Bool
			return IrVerifier.sameType(declared, type) || IrVerifier.sameType(IrTypeTools.erase(declared), type)
				|| switch [
					declared,
					type
				] {
					case [Enum(nameSym), EnumTag(tagSym)]: var name = nameSym.name();
						var tag = tagSym.name();
						name == tag;
					case [Function(_, _), Function(_, _)]: true;
					case [Nullable(inner), Nullable(other)]: represents(inner, other);
					default: false;
				};
		function takes(first:IrType, count:Int):Bool
			return (count < 0 ? fn.arguments.length >= -count : fn.arguments.length == count)
				&& represents(first, fn.arguments[0].type);
		var valid = switch operation {
			case ProviderOperation.CheckedCast: takes(Dyn, 1) && represents(subject, fn.result);
			case ProviderOperation.InterfaceUnbox: subject.match(Obj(_)) && takes(Dyn, 1)
				&& represents(subject, fn.result);
			case ProviderOperation.InterfaceCast: subject.match(Virtual(_)) && takes(Dyn, 1)
				&& represents(subject, fn.result);
			case ProviderOperation.InterfaceTypeTest,
				ProviderOperation.GenericTypeTest: subject.match(Obj(_)) && takes(Dyn, 1)
				&& IrVerifier.sameType(fn.result, Bool);
			case ProviderOperation.InterfaceBox: subject.match(Obj(_)) && fn.arguments.length >= 1
				&& fn.arguments[0].type.match(Obj(_));
			case ProviderOperation.TypedDispatchEntry,
				ProviderOperation.GenericErased: subject.match(Obj(_)) && takes(Dyn, -1);
			case ProviderOperation.DynamicDispatch: subject.match(Virtual(_)) && takes(subject, -1);
			default: false;
		};
		if (!valid)
			throw invalid('its signature does not fit its operation "$operation" on ${IrTypeIdentity.text(subject)}: ('
				+ [for (argument in fn.arguments) IrTypeIdentity.text(argument.type)].join(", ") + ') -> '
				+ IrTypeIdentity.text(fn.result));
	}

	/**
	 * An enum helper's declaration against its signature. Of the enum Dynamic family (`IrEnumDynamicDispatch`): a box takes its
	 * enum and gives a `Dynamic`, a view takes and gives an `Array<Dynamic>`, an unbox takes a `Dynamic` and gives its enum, a type
	 * test takes a `Dynamic` and an equality dispatcher two, both giving a `Bool`. Of an inline enum's case helpers
	 * (`IrInlineEnumLowering`), each on the enum's value record (its `inlineStorage`): a construction takes its case's payload and
	 * gives the record, the null value gives it, a payload read, the case index and the null test take it and give a payload of a
	 * declared case, an `I32` and a `Bool`. A type matches as declared, or as Wasm's Dynamic erasure, the closed enum tag ABI or the
	 * inline enum storage rewrites it.
	 */
	static function verifyEnumHelper(fn:IrFunction, enums:SymbolMap<IrEnum>):Void {
		function invalid(why:String):InternalError
			return new InternalError('Invalid enum helper "${fn.name}": $why');
		function declared(type:IrType):IrEnum {
			var found = switch type {
				case Enum(nameSym): var name = nameSym.name();
					var id = SymbolTable.known(name);
					id.isNone() ? null : enums.get(id);
				default: null;
			};
			if (found == null)
				throw invalid('it is not declared for an enum of the program: ${IrTypeIdentity.text(type)}');
			return found;
		}
		function represents(declared:IrType, type:IrType):Bool
			return IrVerifier.sameType(declared, type) || IrVerifier.sameType(IrTypeTools.erase(declared), type)
				|| switch [
					declared,
					type
				] {
					case [Enum(nameSym), EnumTag(tagSym)]: var name = nameSym.name();
						var tag = tagSym.name();
						name == tag;
					case [Enum(nameSym), Obj(storageSym)]: var name = nameSym.name();
						var storage = storageSym.name();
						var id = SymbolTable.known(name);
						var found = id.isNone() ? null : enums.get(id);
						found != null && found.inlineStorage == storage;
					default: false;
				};
		function fits(expected:Array<IrType>, result:IrType):Bool {
			if (fn.arguments.length != expected.length || !represents(result, fn.result))
				return false;
			for (index in 0...expected.length)
				if (!represents(expected[index], fn.arguments[index].type))
					return false;
			return true;
		}
		var dynamicArray:IrType = Array(Dyn);
		var valid = switch fn.kind {
			case EnumDynamicBox(type, false):
				declared(type);
				fits([type], Dyn);
			case EnumDynamicBox(type, true):
				declared(type);
				fits([dynamicArray], dynamicArray);
			case EnumDynamicUnbox(type):
				declared(type);
				fits([Dyn], type);
			case EnumDynamicTest(type, _):
				declared(type);
				fits([Dyn], Bool);
			case EnumDynamicEquality(_): fits([Dyn, Dyn], Bool);
			case InlineEnumCase(type, role):
				var found = declared(type), storage = found.inlineStorage;
				if (storage == null)
					throw invalid('its enum has no inline storage: ${found.name}');
				var record:IrType = Obj(SymbolTable.intern(storage));
				function inCase(constructor:Int):Bool
					return constructor >= 0 && constructor < found.cases.length;
				switch role {
					case Construct(constructor): inCase(constructor)
						&& fn.arguments.length == found.cases[constructor].params.length
						&& represents(record, fn.result);
					case Field(constructor, field): inCase(constructor) && field >= 0
						&& field < found.cases[constructor].params.length && fn.arguments.length == 1
						&& represents(record, fn.arguments[0].type);
					case NullValue: fits([], record);
					case Index: fits([record], I32);
					case IsNull: fits([record], Bool);
				}
			default: throw invalid("it is not declared as one");
		};
		if (!valid)
			throw invalid('its signature does not fit its declaration (${IrVerifyAnswers.kindPrint(fn.kind)}): ('
				+ [for (argument in fn.arguments) IrTypeIdentity.text(argument.type)].join(", ") + ') -> '
				+ IrTypeIdentity.text(fn.result));
	}

	/**
	 * An optional or nullable helper's declaration against its signature. An optional value's (`IrOptionalValueFlow`), of a value
	 * class: its copy takes and gives the optional value, its box takes the value's components wrapper
	 * (`IrOptionalScalarFlow.wrapperName`) and gives the optional value, its unbox the reverse. An optional field's
	 * (`IrOptionalFieldStorage`), of a field its owner class stores inline, at a path of value fields inside it: each takes the
	 * owner first; the field's reader gives and its writer takes an optional value object, a place's reader gives and its writer
	 * takes a value object, optional exactly where the owner keeps a flag for the place (a reader that unwraps gives the value
	 * object of an optional one), and a method run on the place takes the owner as its receiver. A nullable scalar's (`IrNullableScalarFlow`,
	 * `IrNullableScalarFields`), of a nullable scalar type: require takes the flag and the payload and gives the payload,
	 * equality takes two of them and gives a `Bool`, make takes them and gives the nullable scalar, payload takes the nullable
	 * scalar and gives the payload, and a normalizer takes and gives the nullable scalar, of an integer wider than its storage.
	 * A type matches as declared, or as Wasm's Dynamic erasure rewrites it.
	 */
	static function verifyOptionalHelper(fn:IrFunction, objects:IrObjectTable):Void {
		function invalid(why:String):InternalError
			return new InternalError('Invalid optional helper "${fn.name}": $why');
		function declaredClass(type:IrType):IrObject {
			var found = switch type {
				case Obj(nameSym): var name = nameSym.name();
					objects.get(name);
				default: null;
			};
			if (found == null)
				throw invalid('it is not declared for a class of the program: ${IrTypeIdentity.text(type)}');
			return found;
		}
		function valueClass(type:IrType):Null<IrObject> {
			var found = switch type {
				case Obj(nameSym): var name = nameSym.name();
					objects.get(name);
				default: null;
			};
			return found != null && found.isValue ? found : null;
		}
		function represents(declared:IrType, type:IrType):Bool
			return IrVerifier.sameType(declared, type) || IrVerifier.sameType(IrTypeTools.erase(declared), type);
		function fits(expected:Array<IrType>, result:IrType):Bool {
			if (fn.arguments.length != expected.length || !represents(result, fn.result))
				return false;
			for (index in 0...expected.length)
				if (!represents(expected[index], fn.arguments[index].type))
					return false;
			return true;
		}
		var valid = switch fn.kind {
			case Provider(subject, operation) if (IrVerifier.isOptionalValueOperation(IrProviders.base(operation))):
				var value = valueClass(subject);
				if (value == null)
					throw invalid('it is not declared for a value class: ${IrTypeIdentity.text(subject)}');
				var optional:IrType = Nullable(subject),
					wrapper:IrType = Obj(SymbolTable.intern(IrOptionalScalarFlow.wrapperName(value.name)));
				switch IrProviders.base(operation) {
					case ProviderOperation.OptionalCopy: fits([optional], optional);
					case ProviderOperation.OptionalBox: fits([wrapper], optional);
					default: fits([optional], wrapper);
				}
			case OptionalField(owner, field, path, role):
				// The storage stage makes the declarations physical as it makes these helpers: the owner stores the field as its
				// slots (`IrInlineValueLayout.slotName`), with a flag for the field and for each optional value inside it.
				var declaring = declaredClass(owner);
				function flagged(at:Array<String>):Bool {
					var slot = IrInlineValueLayout.slotName(field, at, true);
					for (declared in declaring.fields)
						if (declared.name == slot)
							return true;
					return false;
				}
				if (!flagged([]))
					throw invalid('${declaring.name} stores no optional field "$field"');
				var optional = path.length == 0 || flagged(path), arguments = fn.arguments;
				// A value object at the place as the signature has it: optional exactly where the owner keeps a flag, unless
				// unwrapped. Wasm's Dynamic erasure gives an optional one as `Dynamic`.
				function atPlace(type:IrType, unwrapped:Bool):Bool
					return switch type {
						case Nullable(inner): optional && !unwrapped && valueClass(inner) != null;
						case Dyn: optional && !unwrapped;
						case Obj(_): (unwrapped ? optional : !optional) && valueClass(type) != null;
						default: false;
					};
				function takesOwner(count:Int):Bool
					return (count < 0 ? arguments.length >= -count : arguments.length == count)
						&& represents(owner, arguments[0].type);
				switch role {
					case FieldRead: path.length == 0 && takesOwner(1) && atPlace(fn.result, false);
					case FieldWrite: path.length == 0 && takesOwner(2) && atPlace(arguments[1].type, false)
						&& IrVerifier.sameType(fn.result, Void);
					// The field itself is read whole by its reader; its place, unwrapped.
					case PlaceRead(unwrapped): (unwrapped || path.length > 0) && takesOwner(1)
						&& atPlace(fn.result, unwrapped);
					case PlaceWrite: path.length > 0 && takesOwner(2) && atPlace(arguments[1].type, false)
						&& IrVerifier.sameType(fn.result, Void);
					case PlaceMethod(_): takesOwner(-1);
				}
			case NullableScalar(scalar, role):
				switch scalar {
					case I32, I64, F32, F64, Bool:
					default: throw invalid('it is not declared for a scalar: ${IrTypeIdentity.text(scalar)}');
				}
				var nullable:IrType = Nullable(scalar);
				switch role {
					case Require: fits([Bool, scalar], scalar);
					case Equal: fits([Bool, scalar, Bool, scalar], Bool);
					case Make: fits([Bool, scalar], nullable);
					case Payload: fits([nullable], scalar);
					case Normalize(size, _):
						var bits = switch scalar {
							case I32: 32;
							case I64: 64;
							default: throw invalid("a normalizer serves an integer");
						};
						size > 0 && size * 8 < bits && fits([nullable], nullable);
				}
			default: throw invalid("it is not declared as one");
		};
		if (!valid)
			throw invalid('its signature does not fit its declaration (${IrVerifyAnswers.kindPrint(fn.kind)}): ('
				+ [for (argument in fn.arguments) IrTypeIdentity.text(argument.type)].join(", ") + ') -> '
				+ IrTypeIdentity.text(fn.result));
	}

	static function verifyValueLaneRuntime(fn:IrFunction):Void {
		function invalid(why:String):InternalError
			return new InternalError('Invalid value-lane runtime helper "${fn.name}": $why');
		var role = switch fn.kind {
			case ValueLaneRuntime(role): role;
			default: throw invalid("it is not declared as one");
		};
		var array:IrType = Array(Dyn);
		function fits(expected:Array<IrType>, result:IrType):Bool {
			if (fn.arguments.length != expected.length || !IrVerifier.sameType(fn.result, result))
				return false;
			for (index in 0...expected.length)
				if (!IrVerifier.sameType(fn.arguments[index].type, expected[index]))
					return false;
			return true;
		}
		var valid = switch role {
			case CapacityFor, Insert: fits([array, I32], I32);
			case Reserve, ClearElement, Resize, RemoveAt: fits([array, I32], Void);
			case PrepareWrite: fits([array, I32, Bool, Bool], I32);
			case ClearRange: fits([array, I32, I32], Void);
			case Move: fits([array, I32, array, I32, I32], Void);
			case Copy: fits([array], array);
			case Slice, Splice: fits([array, I32, I32], array);
			case Concat: fits([array, array], array);
			case Reverse: fits([array], Void);
		};
		if (!valid)
			throw invalid('its signature does not fit its role $role: ('
				+ [for (argument in fn.arguments) IrTypeIdentity.text(argument.type)].join(", ") + ') -> '
				+ IrTypeIdentity.text(fn.result));
	}

	/**
	 * Whether a C record's field stores the width its type declares: its layout says the width of every field, and of a field
	 * with a width type the same one (docs/design/DECLARED_WIDTHS.md).
	 */
	static function nativeWidthAgrees(field:IrObjectField):Bool {
		var native = field.nativeLayout;
		if (native == null || native.inlineRecord || !IrTypeTools.isIntegerStorage(field.type))
			return true;
		var stored = IrTypeTools.integerStorage(native.size, native.signed);
		return stored != null && IrTypeIdentity.same(stored, field.type);
	}

	static function verifyCNative(native:IrCNative):Void {
		if (native.argumentModes == null || native.argumentModes.length != native.arguments.length)
			throw new InternalError('C native "${native.name}" has mismatched argument ABI metadata');
		if (native.pointerSize != null && native.pointerSize != 4 && native.pointerSize != 8)
			throw new InternalError('C native "${native.name}" has invalid pointer-size metadata');
		if (native.fixedResult != null && ((switch (native.result) {
			case ManagedBytes: false;
			default: true;
		}) || !validAggregateLayout(native.fixedResult.size, native.fixedResult.alignment)))
			throw new InternalError('C native "${native.name}" has invalid fixed aggregate result metadata');
		for (index in 0...native.argumentModes.length)
			switch native.argumentModes[index] {
				case BytesInput(lengthArgument):
					if ((switch (native.arguments[index]) {
						case ManagedBytes: false;
						default: true;
					})
						|| lengthArgument < 0
						|| lengthArgument >= native.arguments.length
						|| !IrVerifier.validByteInputCount(native.arguments[lengthArgument]))
						throw new InternalError('C native "${native.name}" has invalid byte-buffer argument metadata');
				case BytesInputOutput(lengthArgument):
					if ((switch (native.arguments[index]) {
						case ManagedBytes: false;
						default: true;
					})
						|| lengthArgument < 0
						|| lengthArgument >= native.arguments.length
						|| !IrVerifier.validByteInputCount(native.arguments[lengthArgument]))
						throw new InternalError('C native "${native.name}" has invalid mutable byte-buffer argument metadata');
				case BytesOutput(sizeArgument):
					if ((switch (native.arguments[index]) {
						case ManagedBytes: false;
						default: true;
					})
						|| sizeArgument < 0
						|| sizeArgument >= native.arguments.length
						|| (switch (native.arguments[sizeArgument]) {
						case ManagedBytes: false;
						default: true;
					}))
						throw new InternalError('C native "${native.name}" has invalid output-buffer argument metadata');
				case BytesSize:
					if ((switch (native.arguments[index]) {
						case ManagedBytes: false;
						default: true;
					}))
						throw new InternalError('C native "${native.name}" has invalid output-buffer size metadata');
				case FixedInput(size, alignment, _) | FixedValue(size, alignment, _) | FixedOutput(size, alignment,
					_) | FixedInputOutput(size, alignment, _):
					if ((switch (native.arguments[index]) {
						case ManagedBytes: false;
						default: true;
					}) || !validAggregateLayout(size, alignment))
						throw new InternalError('C native "${native.name}" has invalid fixed output layout metadata');
				case Value | Output | InputOutput:
			}
	}

	static function validDeclaredNonNullType(type:IrType):Bool
		return switch type {
			case Void | Nullable(_) | Dyn | SharedRef: false;
			default: true;
		};

	static function validAggregateLayout(size:Int, alignment:Int):Bool
		return size > 0 && size <= 0x10000000 && alignment > 0 && alignment <= 0x10000
			&& (alignment & (alignment - 1)) == 0;
}
