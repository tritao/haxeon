package compiler.ir;

import compiler.core.Provides.ProviderOperation;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolKeyIterator;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrIntrinsic;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrVerifyStage.IrVerifyAnswers;
import compiler.ir.analysis.IrExactTypeFacts;
import compiler.ir.passes.arrays.IrArrayFactory;
import compiler.ir.passes.arrays.IrBoundsCheckElimination;
import compiler.ir.passes.arrays.IrValueArrayElementRewrite;
import compiler.ir.passes.arrays.IrValueArrayElements;
import compiler.ir.passes.enums.IrEnumTagStorage;
import compiler.ir.passes.enums.IrInlineEnumStorage;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.ir.passes.nullability.IrOptionalFieldPlaces;
import compiler.ir.passes.nullability.IrOptionalFieldStorage;
import compiler.ir.passes.nullability.IrOptionalScalarFlow;
import compiler.ir.passes.nullability.IrOptionalValueFlow;
import compiler.ir.passes.objects.IrStructureAccess;
import compiler.ir.passes.scalars.IrHlFrameStorage;
import compiler.ir.passes.scalars.IrScalarArguments;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.passes.values.IrValueLaneReference;
import compiler.ir.passes.values.IrValueLaneRuntime;

import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.Ir.IrInterface;
import compiler.ir.Ir.IrEnum;
import compiler.ir.Ir.IrCNativeArgumentMode;
import compiler.ir.IrFunction.IrFunctionKind;

/** A function's or native's signature as the verifier checks calls against it. */
typedef IrSignature = {arguments:Array<IrType>, result:IrType, kind:IrFunctionKind};

/** Rejects malformed or ill-typed SSA programs before backend lowering. */
class IrVerifier {
	/** After value-array lowering, no ordinary array operation reads or writes an array of inline value lanes. */
	public static function verifyValueArraysLowered(program:IrProgram):Void {
		var lanes = new IrValueArrayLanes(program);
		for (fn in program.functions)
			lanes.check(fn);
	}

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
			if (flags != null && flags[position] & PROVIDER == 0)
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
							&& sameType(fn.arguments[0].type, box ? storage : Dyn)
							&& sameType(fn.result, box ? Dyn : storage))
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
							case Array(element): sameType(element, type);
							default: false;
						};
					else if (symbol == "__std_is_exact_type" && bridgeAccepts(fn, type))
						valid = fn.arguments.length == 1 && sameType(fn.arguments[0].type, Dyn)
							&& sameType(fn.result, Bool);
					else if ((symbol == "__std_is_exact_type" || symbol == "__std_is_of_type")
						&& testsByEnumDescriptor(fn))
						valid = switch type {
							case Enum(nameSym): var name = nameSym.name();
								var expected = fn.kind.match(EnumDynamicEquality(_)) ? 2 : 1,
									allDynamic = fn.arguments.length == expected;
								for (argument in fn.arguments)
									if (!sameType(argument.type, Dyn))
										allDynamic = false;
								var enumId = SymbolTable.known(name);
								!enumId.isNone() && selected.exists(enumId) && allDynamic && sameType(fn.result, Bool);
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
				&& sameType(subject, element);
			default: false;
		};

	/**
	 * Whether `fn` tests a `Dynamic` against the descriptors of the enums it was made for, which an inline enum keeps as its nominal
	 * descriptor: an enum Dynamic type test or equality dispatcher (`IrEnumDynamicDispatch`), as it declares.
	 */
	public static function testsByEnumDescriptor(fn:IrFunction):Bool
		return switch fn.kind {
			case EnumDynamicTest(_, _), EnumDynamicEquality(_): true;
			default: false;
		};

	public static function verify(program:IrProgram):Void {
		verifySelected(program, null);
	}

	/** Verifies `functions` against the declarations of `context` (its natives, objects, interfaces, enums and statics). */
	public static function verifyIn(context:IrProgram, functions:Array<IrFunction>):Void {
		var program = new IrProgram(context.entryPoint);
		program.natives = context.natives;
		program.cNatives = context.cNatives;
		program.objects = context.objects;
		program.interfaces = context.interfaces;
		program.enums = context.enums;
		program.staticFields = context.staticFields;
		program.functions = functions;
		verify(program);
	}

	/** Verify shared program metadata and only the named function bodies. */
	public static function verifyFunctions(program:IrProgram, names:Map<String, Bool>):Void {
		verifySelected(program, names);
	}

	static function verifySelected(program:IrProgram, selected:Null<Map<String, Bool>>):Void {
		var checked = prepare(program, false), inlineEnums = checked.inlineEnums;
		if (inlineEnums != null)
			for (fn in program.functions)
				inlineEnums.check(fn);
		for (fn in program.functions)
			if (selected == null || selected.exists(fn.name))
				checked.verify(fn);
	}

	/**
	 * Checks what the program declares and how its functions fit together, and gives what the check of each function reads of the
	 * program (`IrVerifyProgram.verify`). With `checkBodies` (`CompileOptions.checkIrBody`), each function verified must also
	 * have a body whose layout is consistent (`IrBody.layoutDifference`).
	 */
	public static function prepare(program:IrProgram, checkBodies:Bool, ?flags:Array<Int>,
			?names:compiler.ir.pipeline.IrFunctionIndex, eagerSignatures = false):IrVerifyProgram {
		var functions = program.functions,
			flagsOf = flags != null ? flags : [for (fn in functions) functionFlags(fn)],
			functionsByName = names != null ? names : new compiler.ir.pipeline.IrFunctionIndex("verifier", functions),
			index = IrProgramIndex.of(program);
		// The column holds the last function of each name, so a function it does not hold shares its name with a later one.
		for (fn in functions)
			if (!functionsByName.holds(fn))
				throw new InternalError('Duplicate IR function "${fn.name}"');
		var natives = new SymbolMap<IrSignature>();
		for (native in program.natives) {
			addSignature(natives, native.name, native.arguments, native.result);
			var storage = IrValueLaneRuntime.storageOperation(native);
			if (storage != null)
				verifyLaneStorage(native, storage);
		}
		for (native in program.cNatives)
			verifyCNative(native);
		for (native in program.cNatives)
			addSignature(natives, native.name, native.arguments, native.result);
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
			if (flagsOf[position] & CLOSURE_CAST != 0)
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
					if (!sameType(fn.result, Obj(SymbolTable.intern(object.name))))
						throw new InternalError('IR value constructor "$name" must return its value');
					if (fn.arguments.length > 0 && fn.arguments[0].name == "this")
						throw new InternalError('IR value constructor "$name" must not take a receiver');
				} else {
					var nameId = SymbolTable.known(name);
					var constructor = nameId.isNone() ? null : natives.get(nameId);
					if (constructor != null && !sameType(constructor.result, Obj(SymbolTable.intern(object.name))))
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
							if (ownFn != slotFn && !sameFunctionSlotSignature(ownFn, slotFn)) {
								var own = signatureOf(ownFn), slot = signatureOf(slotFn);
								throw new InternalError('IR override "${method.functionName}" of slot "${method.name}" takes ${own.arguments.slice(1)} and returns ${own.result}, but the slot takes ${slot.arguments.slice(1)} and returns ${slot.result}');
							}
						} else if (slotNative != null) {
							var own = signatureOf(ownFn);
							if (!sameSlotSignature(own, slotNative))
								throw new InternalError('IR override "${method.functionName}" of slot "${method.name}" takes ${own.arguments.slice(1)} and returns ${own.result}, but the slot takes ${slotNative.arguments.slice(1)} and returns ${slotNative.result}');
						}
						continue;
					}
					var ownId = SymbolTable.known(method.functionName.name);
					var own = ownId.isNone() ? null : natives.get(ownId);
					if (own == null)
						continue;
					var slot = slotSignature(objectTable, objectBase, method.name, signature);
					if (slot != null && !sameSlotSignature(own, slot))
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
						if (requiresLogicalValueAdapter(field.type, physicalTable)) {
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
			if (flagsOf[position] & LANE_CHECKED != 0)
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
		if (flags & ABI_COPY != 0)
			verifyCopy(fn, functions);
		if (flags & SCALAR_CLOSURE != 0)
			verifyScalarClosure(fn, objects);
		if (flags & VALUE_ARRAY_HELPER != 0)
			verifyValueArrayHelper(fn);
		if (flags & VALUE_LANE_RUNTIME != 0)
			verifyValueLaneRuntime(fn);
		if (flags & DYNAMIC_HELPER != 0)
			verifyDynamicHelper(fn);
		if (flags & ENUM_HELPER != 0)
			verifyEnumHelper(fn, enums);
		if (flags & OPTIONAL_HELPER != 0)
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
			&& (fn.arguments.length == 0 || !(sameType(fn.arguments[0].type, receiver)
			|| sameType(fn.arguments[0].type, IrTypeTools.erase(receiver)))))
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
					|| !sameType(fn.arguments[0].type, box ? type : Dyn)
					|| !sameType(fn.result, box ? Dyn : type))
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
				&& sameCarrierPath(IrInlineValueLayout.sourcePath(slot.path), access.path))
				fieldFound = true;
		if (!fieldFound
			|| fn.arguments.length != (access.write ? 3 : 2)
			|| !sameType(fn.arguments[0].type, Array(access.element))
			|| !sameType(fn.arguments[1].type, I32)
			|| (access.write ? !IrValueLaneReference.isCarrier(fn.arguments[2].type)
			|| !sameType(fn.result, Void) : !IrValueLaneReference.isCarrier(fn.result)))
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
			case Provider(subject, operation) if (isValueArrayOperation(IrProviders.base(operation))):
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
			return sameType(declared, type) || sameType(IrTypeTools.erase(declared), type);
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
				&& sameType(fn.arguments[1].type, I32);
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
			valid = native.arguments.length == expected.arguments.length && sameType(native.result, expected.result);
		for (index in 0...native.arguments.length)
			valid = valid && sameType(native.arguments[index], expected.arguments[index]);
		if (!valid)
			throw new InternalError('Invalid lane storage primitive "${native.name}": its signature does not fit its operation "'
				+ IrValueLaneRuntime.storageText(operation) + '": ('
				+ [for (type in native.arguments) IrTypeIdentity.text(type)].join(", ") + ') -> '
				+ IrTypeIdentity.text(native.result));
	}

	/**
	 * Whether `operation` (without its detail) is one a value array helper declares, which `prepare` checks against its signature
	 * (`verifyValueArrayHelper`).
	 */
	public static function isValueArrayOperation(operation:String):Bool
		return switch operation {
			case ProviderOperation.ValueArrayMethod, ProviderOperation.ValueArrayAllocate,
				ProviderOperation.ValueArrayRetype,
				ProviderOperation.ValueArrayBridgeRead, ProviderOperation.ValueArrayBridgeWrite,
				ProviderOperation.ValueArrayBridgeAccepts: true;
			default: IrValueArrayElements.isBoundary(operation);
		};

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
				if (arguments.length != 1 || !sameType(arguments[0].type, Dyn) || !sameType(fn.result, Bool))
					throw invalid("a signature check takes a Dynamic closure and returns Bool");
			case Erase:
				if (arguments.length != 1 || !isClosure(arguments[0].type) || !sameType(fn.result, erased))
					throw invalid("an erasure takes the closure and returns it erased");
			case Restore:
				if (arguments.length != 1 || !sameType(arguments[0].type, Dyn) || !isClosure(fn.result))
					throw invalid("a restoration takes a Dynamic closure and returns the closure");
			case ErasedCall:
				var held = arguments.length == 0 ? null : environmentClosure(arguments[0].type);
				if (arguments.length != arity + 1 || held == null || !isClosure(held) || !sameType(fn.result, Dyn))
					throw invalid("an erased call takes the environment holding the closure, then each argument as Dynamic");
				for (index in 1...arguments.length)
					if (!sameType(arguments[index].type, Dyn))
						throw invalid("an erased call takes each argument as Dynamic");
			case RestoredCall:
				var held = arguments.length == 0 ? null : environmentClosure(arguments[0].type);
				if (held == null || !sameType(held, erased))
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
			case Provider(subject, operation) if (isDynamicOperation(IrProviders.base(operation))):
				{subject: subject, operation: IrProviders.base(operation)};
			default: throw invalid("it is not declared as one");
		};
		var subject = declared.subject, operation = declared.operation;
		// Wasm's Dynamic erasure (`IrDynamicErasure`), the closed enum tag ABI (`IrClosedEnumTagAbi`), and the scalar closure
		// ABI (`IrScalarArguments`) rewrite signatures and keep the declarations.
		function represents(declared:IrType, type:IrType):Bool
			return sameType(declared, type) || sameType(IrTypeTools.erase(declared), type) || switch [declared, type] {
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
				&& sameType(fn.result, Bool);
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
			return sameType(declared, type) || sameType(IrTypeTools.erase(declared), type) || switch [declared, type] {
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
			return sameType(declared, type) || sameType(IrTypeTools.erase(declared), type);
		function fits(expected:Array<IrType>, result:IrType):Bool {
			if (fn.arguments.length != expected.length || !represents(result, fn.result))
				return false;
			for (index in 0...expected.length)
				if (!represents(expected[index], fn.arguments[index].type))
					return false;
			return true;
		}
		var valid = switch fn.kind {
			case Provider(subject, operation) if (isOptionalValueOperation(IrProviders.base(operation))):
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
						&& sameType(fn.result, Void);
					// The field itself is read whole by its reader; its place, unwrapped.
					case PlaceRead(unwrapped): (unwrapped || path.length > 0) && takesOwner(1)
						&& atPlace(fn.result, unwrapped);
					case PlaceWrite: path.length > 0 && takesOwner(2) && atPlace(arguments[1].type, false)
						&& sameType(fn.result, Void);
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

	/** Whether `operation` (without its detail) is one an optional value's helper declares (`IrOptionalValueFlow`). */
	public static function isOptionalValueOperation(operation:String):Bool
		return switch operation {
			case ProviderOperation.OptionalCopy, ProviderOperation.OptionalBox, ProviderOperation.OptionalUnbox: true;
			default: false;
		};

	/**
	 * Whether `operation` (without its detail) is one a Dynamic boundary helper declares, which `prepare` checks against its
	 * signature (`verifyDynamicHelper`): the value interface boxes' (`IrValueInterfaceBoxes`), the checked casts'
	 * (`IrCheckedDynamicCasts`), the typed interface dispatch's (`IrTypedDispatch`) and the generic owner erasure's
	 * (`IrGenericOwnerErasure`).
	 */
	public static function isDynamicOperation(operation:String):Bool
		return switch operation {
			case ProviderOperation.CheckedCast, ProviderOperation.InterfaceUnbox, ProviderOperation.InterfaceCast,
				ProviderOperation.InterfaceTypeTest, ProviderOperation.InterfaceBox, ProviderOperation.GenericTypeTest,
				ProviderOperation.TypedDispatchEntry, ProviderOperation.GenericErased,
				ProviderOperation.DynamicDispatch: true;
			default: false;
		};

	static function verifyValueLaneRuntime(fn:IrFunction):Void {
		function invalid(why:String):InternalError
			return new InternalError('Invalid value-lane runtime helper "${fn.name}": $why');
		var role = switch fn.kind {
			case ValueLaneRuntime(role): role;
			default: throw invalid("it is not declared as one");
		};
		var array:IrType = Array(Dyn);
		function fits(expected:Array<IrType>, result:IrType):Bool {
			if (fn.arguments.length != expected.length || !sameType(fn.result, result))
				return false;
			for (index in 0...expected.length)
				if (!sameType(fn.arguments[index].type, expected[index]))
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
						|| !validByteInputCount(native.arguments[lengthArgument]))
						throw new InternalError('C native "${native.name}" has invalid byte-buffer argument metadata');
				case BytesInputOutput(lengthArgument):
					if ((switch (native.arguments[index]) {
						case ManagedBytes: false;
						default: true;
					})
						|| lengthArgument < 0
						|| lengthArgument >= native.arguments.length
						|| !validByteInputCount(native.arguments[lengthArgument]))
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

	/** Counted byte inputs use the integer width declared by the native ABI. */
	public static function validByteInputCount(type:IrType):Bool
		return (switch (type) {
			case I32: true;
			default: false;
		}) || (switch (type) {
			case I64: true;
			default: false;
		});

	static function validDeclaredNonNullType(type:IrType):Bool
		return switch type {
			case Void | Nullable(_) | Dyn | SharedRef: false;
			default: true;
		};

	static function validAggregateLayout(size:Int, alignment:Int):Bool
		return size > 0 && size <= 0x10000000 && alignment > 0 && alignment <= 0x10000
			&& (alignment & (alignment - 1)) == 0;

	@:allow(compiler.ir.IrVerifyProgram)
	static function verifyFunction(fn:IrFunction, signatures:IrVerifyTable<IrSignature>,
			objects:IrVerifyObjects,
			interfaces:IrVerifyTable<IrInterface>, enums:IrVerifyTable<IrEnum>, globals:IrVerifyTable<IrType>,
			scalarFunctions:IrVerifyTable<Bool>, carrierSlots:IrVerifyTable<Bool>, physicalValues:IrVerifyTable<Bool>,
			closureCasts:IrVerifyTable<String>, classIds:IrVerifyTable<Int>):Void {
		if (fn.hasNonNullReturn() && !validDeclaredNonNullType(fn.result))
			throw new InternalError('IR function ${fn.name} is marked nonNullReturn with non-reference result ${fn.result}');
		if ((fn.nonNullMask & IrBody.NON_NULL_ARGUMENTS) != 0) {
			for (argIndex in 0...30)
				if (fn.hasNonNullArgument(argIndex)) {
					if (argIndex >= fn.arguments.length)
						throw new InternalError('IR function ${fn.name} marks out-of-range argument $argIndex nonNull');
					if (!validDeclaredNonNullType(fn.arguments[argIndex].type))
						throw new InternalError('IR function ${fn.name} marks non-reference argument $argIndex (${fn.arguments[argIndex].type}) nonNull');
				}
		}
		if (IrHlFrameStorage.isArea(fn.result))
			throw new InternalError("A result area cannot be returned");
		if (IrValueLaneReference.isCarrier(fn.result)
			&& !(carrierSlots.exists(fn.name) && carrierSlots.get(fn.name) == false))
			throw new InternalError("A value lane reference cannot be returned");
		for (arg in fn.arguments)
			if (IrHlFrameStorage.isArea(arg.type)
				&& !IrFunction.isScalarAbiKind(fn.kind))
				throw new InternalError("A result area cannot cross an ordinary function boundary");
			else if (IrValueLaneReference.isCarrier(arg.type)
				&& !IrFunction.isScalarAbiKind(fn.kind)
				&& !(carrierSlots.exists(fn.name) && carrierSlots.get(fn.name) == true))
				throw new InternalError("A value lane reference cannot cross an ordinary function boundary");
		var scratch = verifyScratch(),
			body = fn.encodedBody(),
			graph = scratch.graph.reset(body),
			values = scratch.values;
		var exact:Null<IrExactTypeFacts> = null;
		verifyReducible(fn, graph);
		if (graph.hasTry)
			verifyHandlers(fn, body);
		values.reset();
		// Lane references and result areas are rare. A function whose arguments and outputs have none of those types has no operand of
		// those types either (an operand has the type of its definition), so the operand scans for them are skipped.
		var lanes = false, areas = false;
		for (argument in fn.arguments) {
			lanes = lanes || IrValueLaneReference.isCarrier(argument.type);
			areas = areas || IrHlFrameStorage.isArea(argument.type);
		}
		for (row in body.rows()) {
			var produced = body.output(row);
			if (produced.exists()) {
				var type = body.valueType(produced);
				lanes = lanes || IrValueLaneReference.isCarrier(type);
				areas = areas || IrHlFrameStorage.isArea(type);
			}
		}
		var entry = body.blockId(0);
		for (index in 0...body.argumentCount())
			values.define(body.argument(index), entry, -1);
		for (id in graph.order) {
			var block = graph.indexOf(id),
				ordinary = false,
				position = 0,
				row = body.firstRow(block),
				terminator = body.terminatorRow(block);
			if (terminator < 0)
				throw new InternalError('Reachable IR block $id has no terminator');
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode.isTerminator() && row != terminator)
					throw new InternalError('IR block $id has a terminator before its end');
				verifyScalarReferenceUse(fn, body, row, scalarFunctions, carrierSlots, physicalValues, signatures,
					closureCasts, lanes, areas);
				switch opcode {
					case IrOpcode.Phi:
						if (ordinary)
							throw new InternalError("IR phis must precede ordinary instructions");
					case IrOpcode.BeginTry:
						ordinary = true;
						if (body.nextRow(row) != terminator)
							throw new InternalError("IR trap entry must end its block");
					default:
						ordinary = true;
				}
				var output = body.output(row);
				if (output.exists())
					values.define(output, id, position);
				position++;
				row = body.nextRow(row);
			}
		}
		for (id in graph.order) {
			var block = graph.indexOf(id), position = 0, row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Phi) {
					var out = body.output(row), count = body.operandCount(row), expected = graph.predecessorCount(id);
					// A phi needs a predecessor to take each input from.
					if (expected == 0 || count != expected)
						throw new InternalError('Phi $out does not cover every predecessor');
					for (input in 0...count) {
						var from = body.auxInt(row, input), repeated = false;
						for (earlier in 0...input)
							if (body.auxInt(row, earlier) == from)
								repeated = true;
						if (!hasEdge(graph, from, id) || repeated)
							throw new InternalError('Invalid phi predecessor $from');
						var value = body.operand(row, input);
						// Used at the end of the block it comes from.
						verifyUse(value, from, END_OF_BLOCK, values, graph);
						if (!sameType(body.valueType(value), body.valueType(out)))
							throw new InternalError('Wrong phi input type for $out: ${body.valueType(value)} from block $from, phi ${body.valueType(out)}');
					}
				} else
					for (index in 0...body.operandCount(row))
						verifyUse(body.operand(row, index), id, position, values, graph);
				if (body.opcode(row) == IrOpcode.ExactCast) {
					if (exact == null)
						exact = scratch.exact.reset(body, graph);
					verifyExactCast(fn, body, row, id, exact, classIds);
				}
				verifyRow(fn, body, row, signatures, objects, interfaces, enums, globals);
				position++;
				row = body.nextRow(row);
			}
		}
	}

	/**
	 * An exact cast is valid only where a dominating exact-class test, or compare of class ids that are the program's (`classIds`),
	 * proves its operand an object of exactly its class; `blockId` is its block's id, as the facts' dominance reads it.
	 */
	static function verifyExactCast(fn:IrFunction, body:IrBody, row:Int, blockId:Int, exact:IrExactTypeFacts,
			classIds:IrVerifyTable<Int>):Void {
		var expected = switch body.valueType(body.output(row)) {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: null;
		};
		if (expected == null || !exact.isExactly(blockId, body.operand(row, 0), expected, classIds.get))
			throw new InternalError('IR exact cast in ${fn.name} to $expected has no dominating exact-class test of its operand');
	}

	/** A use position after every row of its block: a phi input is used on the edge out of the block it comes from. */
	static inline final END_OF_BLOCK = 0x3fffffff;

	static function hasEdge(graph:IrBodyGraph, from:Int, to:Int):Bool {
		if (!graph.isReachable(from))
			return false;
		for (index in 0...graph.successorCount(from))
			if (graph.successor(from, index) == to)
				return true;
		return false;
	}

	/**
	 * Rejects irreducible control flow: a cycle that can be entered other than through its header. The SSA construction
	 * (`IrSsaVariables`, after Braun et al.) is minimal only on reducible graphs and has no minimization for the others, and
	 * Haxe's structured control flow never makes one, so one here means a lowering went wrong (`DIRECT_SSA.md`).
	 *
	 * In reverse postorder, an edge whose target is not later than its source is a retreating edge, one that closes a cycle; the
	 * graph is reducible exactly when every such edge's target dominates its source, which makes the target the cycle's header.
	 */
	static function verifyReducible(fn:IrFunction, graph:IrBodyGraph):Void {
		var from = graph.irreducibleSource();
		if (from >= 0)
			throw new InternalError('IR function ${fn.name} has irreducible control flow: '
				+ 'the edge from block $from to block ${graph.irreducibleTarget} closes a cycle that block ${graph.irreducibleTarget} does not head');
	}

	/**
	 * Rejects try regions a backend cannot place statically: every path must reach a block under the same innermost handler, an
	 * `EndTry` must end the innermost try, a handler begins with its `Catch` (so it has no phis, which no edge an exception takes
	 * could assign, and takes the exception before anything else can raise one), and the graph stays reducible with an edge from
	 * every block a handler covers. Haxe's try/catch nests, so a body that breaks this was lowered wrong. Wasm lays every handler
	 * out from these facts (`WasmStructurer`).
	 */
	static function verifyHandlers(fn:IrFunction, body:IrBody):Void {
		var graph = verifyScratch().handlerGraph.reset(body, true);
		if (!graph.staticHandlers)
			throw new InternalError('IR function ${fn.name} has a try region whose active handler differs by path');
		var handler = graph.handlerWithoutCatch();
		if (handler >= 0)
			throw new InternalError('IR function ${fn.name} has handler block $handler, which does not begin with its Catch');
		var from = graph.irreducibleSource();
		if (from >= 0)
			throw new InternalError('IR function ${fn.name} is irreducible with its handler edges: '
				+ 'the edge from block $from to block ${graph.irreducibleTarget} closes a cycle that block ${graph.irreducibleTarget} does not head');
	}

	static function sameCarrierPath(left:Array<String>, right:Array<String>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	static function requiresLogicalValueAdapter(type:IrType, values:IrVerifyTable<Bool>):Bool
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				values.exists(name);
			case Nullable(element), Array(element), Iterator(element): requiresLogicalValueAdapter(element, values);
			case Function(arguments, result):
				var found = requiresLogicalValueAdapter(result, values);
				for (argument in arguments)
					if (requiresLogicalValueAdapter(argument, values))
						found = true;
				found;
			default: IrValueLaneReference.isCarrier(type);
		};

	/**
	 * Whether a cast from Dynamic to a type holding inline values has its adapter elsewhere: a generated closure adapter's cast of
	 * its receiver, or another module's method, which the runtime's check of the cast adapts (`IrInterfaceDispatch.isForeignMethod`,
	 * as the enum storage reads it).
	 */
	static function adaptedElsewhere(fn:IrFunction, body:IrBody, output:IrValueId, input:IrValueId,
			signatures:IrVerifyTable<IrSignature>, closureCasts:IrVerifyTable<String>):Bool
		return isGeneratedClosureAdapterCast(fn, body, output, input, signatures, closureCasts)
			|| compiler.ir.passes.objects.IrInterfaceDispatch.isForeignMethod(body, input);

	/** A generated adapter may cast its erased receiver only at its declared semantic signature. */
	static function isGeneratedClosureAdapterCast(fn:IrFunction, body:IrBody, output:IrValueId, input:IrValueId,
			signatures:IrVerifyTable<IrSignature>, closureCasts:IrVerifyTable<String>):Bool {
		var source:IrType, target:IrType;
		switch fn.kind {
			case ClosureAdapter(s, t):
				source = s;
				target = t;
			default:
				return false;
		}
		if (!sameType(body.valueType(input), Dyn)
			|| fn.arguments.length == 0
			|| !sameType(fn.arguments[0].type, Dyn)
			|| !sameType(body.valueType(output), source))
			return false;
		var actualTarget:IrType = Function([for (index in 1...fn.arguments.length) fn.arguments[index].type],
			fn.result);
		if (!sameType(target, actualTarget))
			return false;
		var castName = closureCasts.get(IrTypeIdentity.text(source));
		if (castName == null)
			return false;
		var castSignature = signatures.get(castName);
		if (castSignature == null
			|| castSignature.arguments.length != 1
			|| !sameType(castSignature.arguments[0], Dyn)
			|| !sameType(castSignature.result, Dyn))
			return false;
		for (row in body.rows())
			if (body.opcode(row) == IrOpcode.CallClosure && body.operand(row, 0) == output)
				return true;
		return false;
	}

	static function isGeneratedClosureAdapterValue(fn:IrFunction, body:IrBody, value:IrValueId,
			signatures:IrVerifyTable<IrSignature>):Bool {
		var target:IrType;
		switch fn.kind {
			case ClosureCast(t):
				target = t;
			default:
				return false;
		}
		if (fn.arguments.length != 1
			|| !sameType(fn.arguments[0].type, Dyn)
			|| !sameType(fn.result, Dyn)
			|| !sameType(target, body.valueType(value)))
			return false;
		var targetArguments = switch target {
			case Function(arguments, _): arguments;
			default: return false;
		}, targetResult = switch target {
			case Function(_, result): result;
			default: return false;
		};
		var argument = body.argument(0);
		for (row in body.rows()) {
			if (body.opcode(row) != IrOpcode.InstanceClosure || body.output(row) != value
				|| !castReceiver(body, body.operand(row, 0), argument, signatures))
				continue;
			var adapter = signatures.get(body.symbol(row).name);
			if (adapter == null
				|| adapter.arguments.length != targetArguments.length + 1
				|| !sameType(adapter.arguments[0], Dyn)
				|| !sameType(adapter.result, targetResult))
				continue;
			var validKind = switch adapter.kind {
				case ClosureAdapter(_, t), ClosureVarargs(t): sameType(t, target);
				default: false;
			};
			if (!validKind)
				continue;
			var matches = true;
			for (index in 0...targetArguments.length)
				if (!sameType(adapter.arguments[index + 1], targetArguments[index]))
					matches = false;
			if (matches)
				return true;
		}
		return false;
	}

	/**
	 * Whether `receiver` is the closure a cast adapts: its argument, or what a Dynamic-to-Dynamic call makes of it (a
	 * backend casts a view as the closure it adapts, `WasmClosureIdentity`).
	 */
	static function castReceiver(body:IrBody, receiver:IrValueId, argument:IrValueId,
			signatures:IrVerifyTable<IrSignature>):Bool {
		if (receiver == argument)
			return true;
		var row = body.definingRow(receiver);
		if (row < 0 || body.opcode(row) != IrOpcode.Call || body.operandCount(row) != 1
			|| body.operand(row, 0) != argument)
			return false;
		var callee = signatures.get(body.symbol(row).name);
		return callee != null && callee.arguments.length == 1 && sameType(callee.arguments[0], Dyn)
			&& sameType(callee.result, Dyn);
	}

	/** The name a call row calls, or null for another row. */
	static inline function calleeOf(body:IrBody, row:Int):Null<String>
		return body.opcode(row) == IrOpcode.Call ? body.symbol(row).name : null;

	static function verifyScalarReferenceUse(fn:IrFunction, body:IrBody, row:Int, scalarFunctions:IrVerifyTable<Bool>,
			carrierSlots:IrVerifyTable<Bool>, physicalValues:IrVerifyTable<Bool>, signatures:IrVerifyTable<IrSignature>,
			closureCasts:IrVerifyTable<String>, lanes:Bool, areas:Bool):Void {
		var opcode = body.opcode(row), output = body.output(row);
		switch opcode {
			case IrOpcode.ToDyn:
				var value = body.operand(row, 0), valueType = body.valueType(value);
				if (sameType(body.valueType(output), Dyn)
					&& !IrValueLaneReference.isCarrier(valueType)
					&& requiresLogicalValueAdapter(valueType, physicalValues)
					&& !isGeneratedClosureAdapterValue(fn, body, value, signatures))
					throw new InternalError("Inline value storage requires a logical Dynamic adapter");
				if (IrScalarArguments.isPrivateClosureType(valueType))
					throw new InternalError("A scalar closure cannot cross a Dynamic boundary without an adapter");
			case IrOpcode.SafeCast:
				var value = body.operand(row, 0),
					valueType = body.valueType(value),
					outputType = body.valueType(output);
				if ((sameType(outputType, Dyn)
					&& !IrValueLaneReference.isCarrier(valueType)
					&& requiresLogicalValueAdapter(valueType, physicalValues))
					|| (sameType(valueType, Dyn)
					&& !IrValueLaneReference.isCarrier(outputType)
					&& requiresLogicalValueAdapter(outputType, physicalValues)
					&& !adaptedElsewhere(fn, body, output, value, signatures, closureCasts)))
					throw new InternalError("Inline value storage requires a logical cast adapter");
				if (IrScalarArguments.isPrivateClosureType(outputType)
					|| IrScalarArguments.isPrivateClosureType(valueType))
					throw new InternalError("A scalar closure cannot cross a cast boundary without an adapter");
			case IrOpcode.StaticClosure, IrOpcode.InstanceClosure:
				if (IrScalarArguments.isPrivateClosureType(body.valueType(output))
					&& !scalarFunctions.exists(body.symbol(row).name))
					throw new InternalError("A scalar closure must target a verified scalar function");
			default:
		}
		var callee = calleeOf(body, row),
			count = body.operandCount(row),
			intrinsic = opcode == IrOpcode.Call ? body.symbol(row).intrinsic() : IrIntrinsic.NotIntrinsic;
		if (output.exists() && IrValueLaneReference.isCarrier(body.valueType(output))) {
			var made = switch opcode {
				case IrOpcode.ConstNull, IrOpcode.FieldGet, IrOpcode.Phi: true;
				case IrOpcode.Call:
					intrinsic == IrIntrinsic.LaneReferencePack || intrinsic == IrIntrinsic.AreaLoad
						|| callee == IrValueLaneReference.READ
						|| (callee != null && carrierSlots.exists(callee) && carrierSlots.get(callee) == false);
				default: false;
			};
			if (!made)
				throw new InternalError("Only a value lane operation can create a lane reference");
		}
		// A terminator's operand leaves the function or picks a successor: the signature checks cover it.
		var scanned = !opcode.isTerminator();
		if (lanes && scanned && opcode != IrOpcode.Phi)
			for (index in 0...count)
				if (IrValueLaneReference.isCarrier(body.valueType(body.operand(row, index)))) {
					var allowed = switch opcode {
						case IrOpcode.FieldSet: index == 1;
						case IrOpcode.Call:
							(callee != null && scalarFunctions.exists(callee))
								|| (callee != null && carrierSlots.exists(callee) && carrierSlots.get(callee) == true)
								|| (intrinsic == IrIntrinsic.AreaStore && count == 3 && index == 2)
								|| (intrinsic == IrIntrinsic.LaneReferenceUnpack && count == 1)
								|| (callee == IrValueLaneReference.WRITE && count == 4 && index == 3);
						case IrOpcode.CallClosure:
							var closureType = body.valueType(body.operand(row, 0));
							index > 0 && IrScalarArguments.isPrivateClosureType(closureType)
								&& scalarClosureArgument(closureType, body, row, index);
						default: false;
					};
					if (!allowed)
						throw new InternalError("A value lane reference cannot escape its operation");
				}
		if (output.exists() && IrHlFrameStorage.isArea(body.valueType(output))
			&& !(intrinsic == IrIntrinsic.ResultArea && count == 1))
			throw new InternalError("Only a result area operation can create a result area");
		if (areas && scanned)
			for (index in 0...count)
				if (IrHlFrameStorage.isArea(body.valueType(body.operand(row, index)))) {
					var allowed = switch opcode {
						case IrOpcode.Phi:
							throw new InternalError("A result area cannot be merged");
						case IrOpcode.Call:
							(((intrinsic == IrIntrinsic.AreaLoad && count == 2) || (intrinsic == IrIntrinsic.AreaStore
								&& count == 3)) && index == 0)
								|| (callee != null && scalarFunctions.exists(callee));
						case IrOpcode.CallClosure:
							index > 0 && scalarClosureArgument(body.valueType(body.operand(row, 0)), body, row, index);
						default: false;
					};
					if (!allowed)
						throw new InternalError("A result area cannot escape its call");
				}
	}

	/** Whether operand `index` of closure call `row` is an argument the closure's type `type` takes at its type. */
	static function scalarClosureArgument(type:IrType, body:IrBody, row:Int, index:Int):Bool
		return switch type {
			case Function(expected, _):
				var argument = body.operand(row, index), found = false;
				for (other in 1...body.operandCount(row))
					if (body.operand(row, other) == argument && other - 1 < expected.length
						&& sameType(expected[other - 1], body.valueType(argument)))
						found = true;
				found;
			default: false;
		};

	static function verifyUse(value:IrValueId, block:Int, position:Int, values:IrVerifyValues, graph:IrBodyGraph):Void {
		if (!values.exists(value))
			throw new InternalError('Unknown IR definition $value');
		var definitionBlock = values.blockOf(value),
			definitionPosition = values.positionOf(value);
		if (definitionBlock == block ? definitionPosition >= position : !graph.dominates(definitionBlock, block))
			throw new InternalError('IR value $value does not dominate its use in block $block');
	}

	static function verifyRow(fn:IrFunction, body:IrBody, row:Int, signatures:IrVerifyTable<IrSignature>,
			objects:IrVerifyObjects, interfaces:IrVerifyTable<IrInterface>, enums:IrVerifyTable<IrEnum>,
			globals:IrVerifyTable<IrType>):Void {
		var opcode = body.opcode(row), out = body.output(row), outType = out.exists() ? body.valueType(out) : Void;
		// A width type declares a result, a field, an element or a payload; a value is held in its compute type.
		if (IrTypeTools.declaresWidth(outType))
			throw new InternalError('IR value $out (${opcode.name()}) of ${fn.name} has the width type ${IrTypeIdentity.text(outType)}');
		switch opcode {
			case IrOpcode.Phi:
			case IrOpcode.ConstVoid:
				expect(body, out, Void);
			case IrOpcode.ConstInt:
				switch outType {
					case I32, I64:
					default: throw new InternalError('IR integer constant $out must produce I32 or I64');
				}
			case IrOpcode.ConstInt64:
				expect(body, out, I64);
			case IrOpcode.ConstFloat:
				switch outType {
					case F32, F64:
					default: throw new InternalError('IR float constant $out must produce F32 or F64');
				}
			case IrOpcode.ConstString:
				expect(body, out, Bytes);
			case IrOpcode.StaticDataAddress:
				expect(body, out, I32);
				var length = body.auxInt(row, 0);
				if (length == 0 || (length & 3) != 0)
					throw new InternalError("IR static data must contain complete 32-bit words");
				for (index in 0...length) {
					var byte = body.auxInt(row, 1 + index);
					if (byte < 0 || byte > 255)
						throw new InternalError("IR static data contains a value outside the byte range");
				}
			case IrOpcode.PointerOffset:
				if (body.aux(row) & ~IrBody.ELEMENT_OFFSET != 0)
					throw new InternalError('IR pointer offset has unknown flags ${body.aux(row)}');
				expect(body, body.operand(row, 0), RawPtr);
				expect(body, body.operand(row, 1), I32);
				expect(body, out, RawPtr);
			case IrOpcode.MemoryLoad:
				expect(body, body.operand(row, 0), RawPtr);
				var size = body.aux(row) >> 1;
				if (size != 1 && size != 2 && size != 4 && size != 8)
					throw new InternalError('Unsupported IR memory load size $size');
			case IrOpcode.SpanGet:
				var spanReceiver = body.operand(row, 0);
				expectSpan(body.valueType(spanReceiver), body.valueSymbolId(spanReceiver), objects);
				expect(body, body.operand(row, 1), I32);
				var size = body.aux(row) >> 1;
				var fits = switch outType {
					case Bool: size == 1;
					case I32: size == 1 || size == 2 || size == 4;
					case F32: size == 4;
					case I64, F64: size == 8;
					// A pointer is the target's: 8 bytes on HashLink, 4 on Wasm's 32-bit linear memory.
					case RawPtr: size == 4 || size == 8;
					default: false;
				};
				if (!fits)
					throw new InternalError('IR span read $out of $size-byte elements cannot produce its type');
			case IrOpcode.MemoryStore:
				expect(body, body.operand(row, 0), RawPtr);
				var size = body.aux(row);
				if (size != 1 && size != 2 && size != 4 && size != 8)
					throw new InternalError('Unsupported IR memory store size $size');
			case IrOpcode.ConstBool:
				expect(body, out, Bool);
			case IrOpcode.ConstNull:
				switch outType {
					case Obj(_):
						var object = objects.shapeById(body.valueSymbolId(out));
						if (object != null && object.inlineEnum != null)
							throw new InternalError("IR inline enum null must use a tag-zero packet");
					default:
				}
				if (!isReference(outType) && !(switch outType {
					case EnumTag(_): true;
					default: false;
				}))
					throw new InternalError('IR null constant must produce a reference value');
			case IrOpcode.TypeValue:
				expect(body, out, TypeRef);
			case IrOpcode.ToDyn:
				var valueType = body.valueType(body.operand(row, 0)), nullable = nullableOf(outType);
				// Boxing a primitive may keep it on record as a nullable of its own type.
				if (!outType.match(Dyn | SharedRef) && !(nullable != null && sameType(nullable, valueType)))
					throw new InternalError('IR dynamic conversion must produce Dyn, a shared reference or the nullable of its input');
			case IrOpcode.IntToFloat:
				if (!sameType(body.valueType(body.operand(row, 0)), I32) || !sameType(outType, F64))
					throw new InternalError("IR Int-to-Float conversion requires I32 input and F64 output");
			case IrOpcode.IntToInt64:
				if (!sameType(body.valueType(body.operand(row, 0)), I32) || !sameType(outType, I64))
					throw new InternalError("IR Int-to-Int64 conversion requires I32 input and I64 output");
			case IrOpcode.Int64ToInt:
				if (!sameType(body.valueType(body.operand(row, 0)), I64) || !sameType(outType, I32))
					throw new InternalError("IR Int64-to-Int conversion requires I64 input and I32 output");
			case IrOpcode.Int64ToFloat:
				if (!sameType(body.valueType(body.operand(row, 0)), I64) || !sameType(outType, F64))
					throw new InternalError("IR Int64-to-Float conversion requires I64 input and F64 output");
			case IrOpcode.FloatToInt:
				if (!sameType(body.valueType(body.operand(row, 0)), F64) || !sameType(outType, I32))
					throw new InternalError("IR Float-to-Int conversion requires F64 input and I32 output");
			case IrOpcode.FloatToFloat:
				var valueType = body.valueType(body.operand(row, 0));
				if (!((sameType(valueType, F64) && sameType(outType, F32)) || (sameType(valueType, F32)
					&& sameType(outType, F64))))
					throw new InternalError("IR Float-to-Float conversion requires F64/F32 or F32/F64 types");
			case IrOpcode.SafeCast:
				if (!IrTypeTools.isDynamic(body.valueType(body.operand(row, 0))))
					throw new InternalError('IR safe cast source must be Dyn or a nullable primitive');
			case IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.Jump, IrOpcode.Unreachable:
			case IrOpcode.Catch:
				if (!sameType(outType, Dyn))
					throw new InternalError('IR catch value must be Dyn');
			case IrOpcode.GlobalGet:
				var name = body.symbol(row).name;
				var type = globals.get(name);
				if (type == null)
					throw new InternalError('Unknown IR static field "$name"');
				if (!sameType(outType, type))
					throw new InternalError('Mismatched IR static field "$name" (declared=${IrTypeIdentity.text(type)}, actual=${IrTypeIdentity.text(outType)})');
			case IrOpcode.TypeDescriptor:
				if (!sameType(outType, Obj(SymbolTable.intern(compiler.core.StdlibNames.TYPE_DESCRIPTOR))))
					throw new InternalError('IR type descriptor of "${body.symbol(row).name}" must be Obj(${compiler.core.StdlibNames.TYPE_DESCRIPTOR})');
			case IrOpcode.GlobalSet:
				var name = body.symbol(row).name;
				var type = globals.get(name);
				if (type == null)
					throw new InternalError('Unknown IR static field "$name"');
				var valueType = body.valueType(body.operand(row, 0));
				if (!sameType(valueType, type))
					throw new InternalError('Mismatched IR static field "$name" (declared=${IrTypeIdentity.text(type)}, actual=${IrTypeIdentity.text(valueType)})');
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div:
				var a = body.valueType(body.operand(row, 0)), b = body.valueType(body.operand(row, 1));
				if (!sameType(outType, a) || !sameType(a, b)
					|| (!sameType(a, I32) && !sameType(a, I64) && !sameType(a, F32) && !sameType(a, F64)))
					throw new InternalError("IR arithmetic requires matching numeric values");
			case IrOpcode.Mod:
				var a = body.valueType(body.operand(row, 0)), b = body.valueType(body.operand(row, 1));
				if (!sameType(outType, a) || !sameType(a, b) || !isInteger(a))
					throw new InternalError("IR modulo requires matching integer values");
			case IrOpcode.BitAnd, IrOpcode.BitXor, IrOpcode.BitOr:
				var a = body.valueType(body.operand(row, 0)), b = body.valueType(body.operand(row, 1));
				if (!sameType(outType, a) || !sameType(a, b) || !isInteger(a))
					throw new InternalError("IR bitwise operation requires matching integer values");
			case IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight:
				var a = body.valueType(body.operand(row, 0)), b = body.valueType(body.operand(row, 1));
				if (!sameType(outType, a) || !isInteger(a) || !sameType(b, I32))
					throw new InternalError("IR shift requires an Int or Int64 value and an Int count");
			case IrOpcode.Less, IrOpcode.LessEqual:
				expect(body, out, Bool);
				var a = body.valueType(body.operand(row, 0)), b = body.valueType(body.operand(row, 1));
				if (!sameType(a, b) || (!isInteger(a) && !sameType(a, F32) && !sameType(a, F64)))
					throw new InternalError('IR ordered comparison requires matching numeric values');
			case IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual:
				expect(body, out, Bool);
				var a = body.valueType(body.operand(row, 0)), b = body.valueType(body.operand(row, 1));
				if (!sameType(a, b) || !isInteger(a))
					throw new InternalError("IR unsigned comparison requires matching integer values");
			case IrOpcode.UnsignedDiv, IrOpcode.UnsignedMod:
				var a = body.valueType(body.operand(row, 0)), b = body.valueType(body.operand(row, 1));
				if (!sameType(outType, a) || !sameType(a, b) || !isInteger(a))
					throw new InternalError("IR unsigned division requires matching integer values");
			case IrOpcode.UnsignedToFloat:
				if (!isInteger(body.valueType(body.operand(row, 0))) || !sameType(outType, F64))
					throw new InternalError("IR unsigned-to-Float conversion requires an integer input and F64 output");
			case IrOpcode.Equal:
				expect(body, out, Bool);
				var a = body.valueType(body.operand(row, 0)), b = body.valueType(body.operand(row, 1));
				if (!sameType(a, b)
					|| (!isInteger(a) && !sameType(a, F32) && !sameType(a, F64) && !sameType(a, Bool) && !isReference(a)
					&& !(switch a {
						case EnumTag(_): true;
						default: false;
					})))
						throw new InternalError('IR equality requires matching primitive or reference values');
			case IrOpcode.Call, IrOpcode.CNativeCall:
				placeResolved(fn, body, row);
				verifyCall(body, row, opcode == IrOpcode.CNativeCall, outType, signatures, objects, interfaces);
			case IrOpcode.StaticClosure:
				var name = body.symbol(row).name, signature = signatures.get(name);
				if (signature == null)
					throw new InternalError('Unknown IR closure target "$name"');
				if (!sameType(outType, Function(signature.arguments, signature.result)))
					throw new InternalError('Wrong IR closure type for "$name"');
			case IrOpcode.InstanceClosure:
				var name = body.symbol(row).name, signature = signatures.get(name);
				if (signature == null || signature.arguments.length == 0)
					throw new InternalError('Unknown or receiver-less IR closure target "$name"');
				if (!compatible(body.valueType(body.operand(row, 0)), signature.arguments[0], objects, interfaces))
					throw new InternalError('Wrong IR instance closure receiver type');
				var closureType:IrType = Function(signature.arguments.slice(1), signature.result);
				if (!sameType(outType, closureType))
					throw new InternalError('Wrong IR instance closure type for "$name"');
			case IrOpcode.CallClosure:
				var closure = body.operand(row, 0),
					closureType = body.valueType(closure),
					count = body.operandCount(row) - 1;
				if (sameType(closureType, Dyn)) {
					// A call through a Dynamic value: the arguments and the result are Dynamic too.
					for (index in 0...count)
						if (!IrTypeTools.compatible(Dyn, body.valueType(body.operand(row, 1 + index))))
							throw new InternalError('IR dynamic closure call argument must be Dynamic');
					if (!sameType(outType, Dyn))
						throw new InternalError('IR dynamic closure call must produce a Dynamic value');
				} else {
					var functionType = switch closureType {
						case Function(arguments, result): {arguments: arguments, result: result};
						default: throw new InternalError('IR closure value $closure is not callable');
					};
					if (count != functionType.arguments.length)
						throw new InternalError('Wrong IR closure argument count');
					for (index in 0...count)
						if (!sameType(body.valueType(body.operand(row, 1 + index)), functionType.arguments[index]))
							throw new InternalError('Wrong IR closure argument type');
					if (!sameType(outType, IrTypeTools.valueType(functionType.result)))
						throw new InternalError('Wrong IR closure result type');
				}
			case IrOpcode.Upcast:
				var valueType = body.valueType(body.operand(row, 0));
				switch outType {
					case Obj(_) if (compatible(valueType, outType, objects, interfaces)
						&& !sameType(valueType, outType)):
					default: throw new InternalError('IR upcast from $valueType to $outType is not to a base class');
				}
			case IrOpcode.ExactCast:
				// Where it is valid is checked with the body's facts (`verifyExactCast`); here, what it casts.
				var source = body.valueType(body.operand(row, 0)),
					target = switch outType {
						case Obj(_): objects.shapeById(body.valueSymbolId(out));
						default: null;
					},
						reference = switch source {
					case Obj(_) | Virtual(_) | Structure(_) | Dyn | SharedRef: true;
					default: false;
				};
				if (!reference || target == null || target.isValue)
					throw new InternalError('IR exact cast from $source to $outType is not of a reference to a class');
			case IrOpcode.ClassId:
				if (!sameType(outType, I32))
					throw new InternalError('IR class id must be an I32, not $outType');
				var valueType = body.valueType(body.operand(row, 0));
				switch valueType {
					case Obj(_), Virtual(_), Structure(_):
					default: throw new InternalError('IR class id of $valueType is not of an object, an interface or a structure value');
				}
			case IrOpcode.ExactTypeTest:
				if (!sameType(outType, Bool))
					throw new InternalError('IR exact type test must produce Bool, not $outType');
				if (body.operandCount(row) != 2 || !sameType(body.valueType(body.operand(row, 1)), TypeRef))
					throw new InternalError('IR exact type test requires an operand and a TypeRef');
			case IrOpcode.NullCheck:
				if (out.exists())
					throw new InternalError('IR null check must not produce a value');
				if (body.operandCount(row) != 1)
					throw new InternalError('IR null check requires one operand');
				var checkedType = body.valueType(body.operand(row, 0));
				if (!isReference(checkedType) && !(switch checkedType {
					case EnumTag(_): true;
					default: false;
				}))
					throw new InternalError("Invalid receiver check");
			case IrOpcode.Select:
				if (body.operandCount(row) != 3)
					throw new InternalError('IR Select requires 3 operands (cond, whenTrue, whenFalse)');
				if (!sameType(body.valueType(body.operand(row, 0)), Bool))
					throw new InternalError('IR Select condition must be Bool');
				if (!sameType(body.valueType(body.operand(row, 1)), outType)
					|| !sameType(body.valueType(body.operand(row, 2)), outType))
					throw new InternalError('IR Select arms must match output type $outType');
				if (body.aux(row) != 0)
					throw new InternalError('IR Select auxiliary field must be 0');
			case IrOpcode.FloatUnary:
				if (body.operandCount(row) != 1)
					throw new InternalError('IR FloatUnary requires 1 operand');
				var valueType = body.valueType(body.operand(row, 0));
				if (!(sameType(valueType, F64) || sameType(valueType, F32)) || !sameType(valueType, outType))
					throw new InternalError('IR FloatUnary requires matching F64 or F32 input and output types');
				if (!compiler.ir.IrOpcode.IrFloatUnaryOp.isValid(body.aux(row)))
					throw new InternalError('IR FloatUnary has invalid op ${body.aux(row)}');
			case IrOpcode.RefEqual:
				if (body.operandCount(row) != 2 || !sameType(outType, Bool))
					throw new InternalError("Invalid reference identity signature");
				if (body.aux(row) != 0)
					throw new InternalError('IR RefEqual auxiliary field must be 0');
				for (index in 0...2) {
					var operand = body.operand(row, index),
						type = body.valueType(operand);
					var valid = switch type {
						case Obj(_): var object = objects.shapeById(body.valueSymbolId(operand));
							object != null && !object.isValue;
						// Managed references retain identity at erased boundaries; the operation never creates a box.
						case Bytes, ManagedBytes, Virtual(_), Structure(_), Dyn, SharedRef, Array(_), Iterator(_),
							Abstract(_): true;
						case Nullable(inner): isIdentityReference(inner, objects);
						default: false;
					};
					if (!valid)
						throw new InternalError('Reference identity requires class or interface references, got ${IrTypeIdentity.text(type)}');
				}
			case IrOpcode.BitCast:
				if (body.operandCount(row) != 1 || !isValidBitCast(body.valueType(body.operand(row, 0)), outType))
					throw new InternalError('Invalid IR BitCast from ${IrTypeIdentity.text(body.valueType(body.operand(row, 0)))} to ${IrTypeIdentity.text(outType)}');
				if (body.aux(row) != 0)
					throw new InternalError('IR BitCast auxiliary field must be 0');
			case IrOpcode.StringLength:
				if (body.operandCount(row) != 1)
					throw new InternalError('IR StringLength expects 1 operand');
				if (body.aux(row) != 0)
					throw new InternalError('IR StringLength auxiliary field must be 0');
				switch body.valueType(body.operand(row, 0)) {
					case Bytes | Nullable(Bytes):
					default: throw new InternalError('IR StringLength requires a string (Bytes) operand');
				}
				expect(body, out, I32);
			case IrOpcode.StringByteAt:
				if (body.operandCount(row) != 2)
					throw new InternalError('IR StringByteAt expects 2 operands');
				var aux = body.aux(row);
				if (aux & ~IrBoundsCheckElimination.UNCHECKED_AUX != 0)
					throw new InternalError('IR StringByteAt has invalid aux flags $aux');
				switch body.valueType(body.operand(row, 0)) {
					case Bytes | Nullable(Bytes):
					default: throw new InternalError('IR StringByteAt requires a string (Bytes) operand');
				}
				expect(body, body.operand(row, 1), I32);
				expect(body, out, I32);
			case IrOpcode.ToVirtual:
				switch [outType, body.valueType(body.operand(row, 0))] {
					case [Virtual(_), _]:
					// A structure value is an object seen as the structure: a record, another structure, a class or interface instance.
					case [Structure(_), Obj(_) | Structure(_) | Virtual(_)]:
					default: throw new InternalError('IR virtual conversion must produce an interface value, or a structure from an object');
				}
			case IrOpcode.MethodCall:
				var methodName = body.symbol(row).name,
					receiver = body.operand(row, 0),
					objectType = body.valueType(receiver),
					count = body.operandCount(row) - 1,
					signature = methodSignature(objectType, body.valueSymbolId(receiver), methodName, signatures,
						objects, interfaces);
				if (signature == null || signature.arguments.length != count + 1)
					throw new InternalError('Unknown or mismatched IR method "$methodName"');
				if (!compatible(objectType, signature.arguments[0], objects, interfaces))
					throw new InternalError('Wrong IR method receiver type for "$methodName": got $objectType, expected ${signature.arguments[0]}');
				for (index in 0...count) {
					var argumentType = body.valueType(body.operand(row, 1 + index));
					if (!compatible(argumentType, signature.arguments[index + 1], objects, interfaces))
						throw new InternalError('Wrong IR method argument type for "$methodName" at argument ${index + 1}: got $argumentType, expected ${signature.arguments[index + 1]}');
				}
				if (!sameType(outType, IrTypeTools.valueType(signature.result)))
					throw new InternalError('Wrong IR method result type for "$methodName": got $outType, expected ${signature.result}');
			case IrOpcode.NewObject:
				var typeName = body.symbol(row).name;
				if (!isObjectType(outType, typeName))
					throw new InternalError('Unknown or mismatched IR object "$typeName"');
				var object:Null<IrObject> = objects.shapeById(body.valueSymbolId(out));
				if (object == null)
					throw new InternalError('Unknown or mismatched IR object "$typeName"');
				if (object.isValue)
					throw new InternalError('IR object allocation cannot initialize value "$typeName"');
			case IrOpcode.ValueInit:
				var typeName = IrTypeTools.valueObjectName(outType),
					outSym = body.valueSymbolId(out),
					object = outSym.isNone() ? objects.shape(typeName) : objects.shapeById(outSym);
				if (object == null || !object.isValue || !isObjectType(outType, typeName))
					throw new InternalError('Unknown or mismatched IR value "$typeName"');
			case IrOpcode.FieldGet:
				placeResolved(fn, body, row);
				var fieldName = body.symbol(row).name, objectType = requireObject(body, body.operand(row, 0), objects);
				if (fieldName == IrSymbol.CHECK_FIELD)
					expect(body, out, I32);
				else {
					var field = findField(objectType, fieldName, objects);
					if (field == null || !sameType(outType, IrTypeTools.valueType(field.type)))
						throw new InternalError('Unknown or mismatched IR field "${objectType.name}.$fieldName": output=${IrTypeIdentity.text(outType)}, declared=${field == null ? "missing" : IrTypeIdentity.text(field.type)}');
				}
			case IrOpcode.FieldSet:
				placeResolved(fn, body, row);
				var fieldName = body.symbol(row).name,
					objectType = requireObject(body, body.operand(row, 0), objects),
					field = findField(objectType, fieldName, objects),
					valueType = body.valueType(body.operand(row, 1));
				if (field == null)
					throw new InternalError('Unknown IR field "${objectType.name}.$fieldName"');
				if (!sameType(IrTypeTools.valueType(field.type), valueType))
					throw new InternalError('Mismatched IR field "${objectType.name}.$fieldName": got $valueType, expected ${field.type}');
			case IrOpcode.StructureGet, IrOpcode.StructureSet:
				// The field as the shape's record declares it: the type every object the value may hold is read or written as.
				var fieldName = IrStructureAccess.fieldName(body, row),
					structReceiver = body.operand(row, 0),
					shape = switch body.valueType(structReceiver) {
						case Structure(nameSym): var name = nameSym.name();
							name;
						default: throw new InternalError('A structure field "$fieldName" accessed on a value that is not a structure');
					},
						record = objects.shapeById(body.valueSymbolId(structReceiver)),
						field = record == null ? null : findField(record, fieldName, objects),
						accessed = opcode == IrOpcode.StructureGet ? outType : body.valueType(body.operand(row, 1));
				if (field == null || !sameType(accessed, IrTypeTools.valueType(field.type)))
					throw new InternalError('Unknown or mismatched structure field "$shape.$fieldName": accessed as ${IrTypeIdentity.text(accessed)}, declared ${field == null ? "missing" : IrTypeIdentity.text(field.type)}');
			case IrOpcode.ArrayGet:
				var aux = body.aux(row);
				if (aux & ~(IrBoundsCheckElimination.UNCHECKED_AUX | IrBody.NON_NULL_ELEMENT) != 0)
					throw new InternalError('IR array read has invalid aux flags $aux');
				if (IrBody.nonNullElement(aux) && !validDeclaredNonNullType(outType))
					throw new InternalError('IR array read marks non-reference element $outType nonNull');
				expect(body, body.operand(row, 1), I32);
				switch body.valueType(body.operand(row, 0)) {
					case Array(element):
						if (!sameType(outType, IrTypeTools.valueType(element)))
							throw new InternalError('IR array read has the wrong element type');
					default: throw new InternalError('IR array read requires an Array value');
				}
			case IrOpcode.ArraySet:
				var aux = body.aux(row);
				if (aux & ~IrBoundsCheckElimination.UNCHECKED_AUX != 0)
					throw new InternalError('IR array write has invalid aux flags $aux');
				expect(body, body.operand(row, 1), I32);
				switch body.valueType(body.operand(row, 0)) {
					case Array(element):
						if (!sameType(body.valueType(body.operand(row, 2)), IrTypeTools.valueType(element)))
							throw new InternalError('IR array write has the wrong element type');
					default: throw new InternalError('IR array write requires an Array value');
				}
			case IrOpcode.NewArray:
				expect(body, body.operand(row, 0), I32);
				switch body.valueType(out) {
					case Array(_):
					default: throw new InternalError('IR NewArray must produce an Array value');
				}
			case IrOpcode.ArraySize:
				switch body.valueType(body.operand(row, 0)) {
					case Array(_):
					default: throw new InternalError('IR array size requires an Array value');
				}
				expect(body, out, I32);
			case IrOpcode.IteratorNew:
				switch body.valueType(body.operand(row, 0)) {
					case Array(element): expect(body, out, Iterator(element));
					default: throw new InternalError('IR iterator creation requires an Array value');
				}
			case IrOpcode.IteratorHasNext:
				switch body.valueType(body.operand(row, 0)) {
					case Iterator(_):
					default: throw new InternalError('IR hasNext requires an Iterator value');
				}
				expect(body, out, Bool);
			case IrOpcode.IteratorNext:
				switch body.valueType(body.operand(row, 0)) {
					case Iterator(element): expect(body, out, IrTypeTools.valueType(element));
					default: throw new InternalError('IR next requires an Iterator value');
				}
				if (sameType(outType, Void))
					throw new InternalError('IR iterator next cannot produce Void');
			case IrOpcode.MakeEnum:
				var typeName = body.symbol(row).name, constructor = body.auxInt(row, 1);
				if (!isEnumType(outType, typeName, enums))
					throw new InternalError('Unknown or mismatched IR enum "$typeName"');
				var enumDecl = enums.getById(body.valueSymbolId(out));
				if (enumDecl == null || constructor < 0 || constructor >= enumDecl.cases.length)
					throw new InternalError('Invalid IR enum constructor "$typeName"');
				var constructorDecl = enumDecl.cases[constructor], count = body.operandCount(row);
				if (constructorDecl.params.length != count)
					throw new InternalError('Invalid IR enum constructor "$typeName"');
				for (index in 0...count) {
					var given = body.valueType(body.operand(row, index)),
						expected = IrTypeTools.valueType(constructorDecl.params[index]);
					if (!sameType(given, expected))
						throw new InternalError('Wrong IR enum payload type for "$typeName.${constructorDecl.name}" at argument $index: got $given, expected $expected');
				}
			case IrOpcode.EnumIndex:
				expect(body, out, I32);
				switch body.valueType(body.operand(row, 0)) {
					case Enum(_), EnumTag(_):
					default: throw new InternalError('IR enum index requires an enum value');
				}
			case IrOpcode.EnumField:
				var enumOperand = body.operand(row, 0);
				switch body.valueType(enumOperand) {
					case Enum(_):
					default: throw new InternalError('IR enum field requires an enum value');
				};
				var enumDecl = enums.getById(body.valueSymbolId(enumOperand)),
					constructor = body.auxInt(row, 0),
					field = body.auxInt(row, 1);
				if (enumDecl == null || constructor < 0 || constructor >= enumDecl.cases.length)
					throw new InternalError('Invalid IR enum field constructor');
				var constructorDecl = enumDecl.cases[constructor];
				if (field < 0 || field >= constructorDecl.params.length
					|| !sameType(outType, IrTypeTools.valueType(constructorDecl.params[field])))
					throw new InternalError('Invalid IR enum field');
			case IrOpcode.Return:
				// A sized result takes its compute type's value (IrTypeTools.valueType).
				if (!sameType(body.valueType(body.operand(row, 0)), IrTypeTools.valueType(fn.result)))
					throw new InternalError('Wrong return type in ${fn.name}');
			case IrOpcode.Throw, IrOpcode.Rethrow:
				if (!sameType(body.valueType(body.operand(row, 0)), Dyn))
					throw new InternalError("IR throw value is not Dyn");
			case IrOpcode.Branch:
				if (!sameType(body.valueType(body.operand(row, 0)), Bool))
					throw new InternalError("IR branch condition is not Bool");
			case IrOpcode.Switch:
				if (!sameType(body.valueType(body.operand(row, 0)), I32))
					throw new InternalError("IR switch value is not I32");
				if (body.auxInt(row, 1) == 0)
					throw new InternalError("IR switch has no targets");
			default:
				throw new InternalError('Unknown IR opcode ${opcode.name()}');
		}
	}

	/**
	 * A call of `intrinsic` (`IrIntrinsic`), named `name`, against the signature it declares: none is a C native but the frame bytes,
	 * which a target may declare as one.
	 */
	static function verifyIntrinsic(intrinsic:IrIntrinsic, name:String, native:Bool, body:IrBody, row:Int, out:IrType,
			objects:IrVerifyObjects):Void {
		var count = body.operandCount(row);
		inline function argumentType(index:Int):IrType
			return body.valueType(body.operand(row, index));
		if (native && intrinsic != IrIntrinsic.FrameBytes)
			throw new InternalError((switch intrinsic {
				case IrIntrinsic.LaneReferencePack, IrIntrinsic.LaneReferenceUnpack: "A lane reference cast";
				default: "A result area intrinsic";
			}) + " is not a C native");
		switch intrinsic {
			case IrIntrinsic.LaneReferencePack, IrIntrinsic.LaneReferenceUnpack:
				if (count != 1)
					throw new InternalError('Wrong lane reference cast arity');
				if (intrinsic == IrIntrinsic.LaneReferencePack ? !IrValueLaneReference.isCarrier(out)
					|| !IrValueLaneReference.canCarry(argumentType(0))
					: !IrValueLaneReference.isCarrier(argumentType(0))
					|| !IrValueLaneReference.canCarry(out))
					throw new InternalError('Invalid lane reference cast');
			case IrIntrinsic.FrameBytes:
				if (count != 1 || !sameType(argumentType(0), I32) || !sameType(out, RawPtr))
					throw new InternalError("Invalid frame bytes intrinsic");
			case IrIntrinsic.ResultArea, IrIntrinsic.AreaStore, IrIntrinsic.AreaLoad:
				var expected = intrinsic == IrIntrinsic.ResultArea ? 1 : intrinsic == IrIntrinsic.AreaStore ? 3 : 2;
				if (count != expected)
					throw new InternalError('Wrong result area intrinsic arity for $name');
				var valid = sameType(argumentType(intrinsic == IrIntrinsic.ResultArea ? 0 : 1), I32)
					&& (intrinsic == IrIntrinsic.ResultArea
					? IrHlFrameStorage.isArea(out) : IrHlFrameStorage.isArea(argumentType(0)))
					&& (intrinsic != IrIntrinsic.AreaStore || sameType(out, Void))
					&& (intrinsic != IrIntrinsic.AreaLoad || !sameType(out, Void));
				if (!valid)
					throw new InternalError('Invalid result area intrinsic type for $name');
			case IrIntrinsic.WasmScalarReturn:
				if (!sameType(out, Void))
					throw new InternalError('Wasm scalar return "$name" must return Void');
			case IrIntrinsic.WasmScalarRethrow:
				if (count != 2 || !sameType(argumentType(0), Dyn) || !sameType(argumentType(1), Bool)
					|| !sameType(out, Void))
					throw new InternalError('Wasm scalar rethrow "$name" must take (Dyn, Bool) -> Void');
			case IrIntrinsic.NotIntrinsic:
		}
	}

	static inline function isInteger(type:IrType):Bool
		return sameType(type, I32) || sameType(type, I64);

	/** A call names its target with a symbol and a C native with its name; both are verified by name. */
	static function verifyCall(body:IrBody, row:Int, native:Bool, out:IrType, signatures:IrVerifyTable<IrSignature>,
			objects:IrVerifyObjects, interfaces:IrVerifyTable<IrInterface>):Void {
		var name = body.symbol(row).name, count = body.operandCount(row);
		inline function argumentType(index:Int):IrType
			return body.valueType(body.operand(row, index));
		if (IrArrayFactory.isEmptyRequest(name))
			throw new InternalError('The array factory left the empty array request "$name"');
		var intrinsic = body.symbol(row).intrinsic();
		if (intrinsic != IrIntrinsic.NotIntrinsic) {
			verifyIntrinsic(intrinsic, name, native, body, row, out, objects);
			return;
		}
		var signature = signatures.get(name);
		if (signature == null)
			throw new InternalError('Unknown IR call "$name"');
		if (count != signature.arguments.length)
			throw new InternalError('Wrong IR argument count for "$name"');
		for (index in 0...count)
			if (!compatible(argumentType(index), signature.arguments[index], objects, interfaces))
				throw new InternalError('Wrong IR argument type for "$name" at argument $index: got ${argumentType(index)}, expected ${signature.arguments[index]}');
		if (!sameType(out, IrTypeTools.valueType(signature.result))
			&& !trustedNativeResult(name, out, signature.result))
			throw new InternalError('Wrong IR result type for "$name": got ${IrTypeIdentity.text(out)}, expected ${IrTypeIdentity.text(signature.result)}');
	}

	static function requireObject(body:IrBody, value:IrValueId, objects:IrVerifyObjects):IrObject {
		return switch body.valueType(value) {
			case Obj(nameSym): var name = nameSym.name();
				var object = objects.shapeById(body.valueSymbolId(value));
				if (object == null)
					throw new InternalError('Unknown IR object "$name"');
				object;
			default: throw new InternalError('IR value $value is not an object');
		};
	}

	static function isObjectType(type:IrType, name:String):Bool
		return switch type {
			case Obj(valueSym): var value = valueSym.name();
				value == name;
			default: false;
		};

	static function isEnumType(type:IrType, name:String, enums:IrVerifyTable<IrEnum>):Bool
		return switch type {
			case Enum(valueSym): var value = valueSym.name();
				value == name && enums.exists(name);
			case EnumTag(valueSym): var value = valueSym.name();
				value == name && enums.exists(name);
			default: false;
		};

	/**
	 * Requires that `type` is an object whose first fields, its root class's, are a base pointer and a length: the runtime
	 * reads a span by their offsets (HashLink's `vspan`), and the typer makes span reads only of `runtime.memory.Span`.
	 */
	static function expectSpan(type:IrType, symbol:SymbolId, objects:IrVerifyObjects):Void {
		var name = switch type {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: throw new InternalError('IR span read of a value of type $type, which is no object');
		};
		var root = objects.whole.getById(symbol);
		while (root != null && root.base != null)
			root = objects.whole.get(root.base);
		if (root == null)
			throw new InternalError('IR span read of "$name", whose classes are not all declared');
		var fields = root.fields;
		if (fields.length < 3 || fields[0].name != "base" || !sameType(fields[0].type, RawPtr)
			|| fields[1].name != "length" || !sameType(fields[1].type, I32) || fields[2].name != "owner"
			|| !sameType(fields[2].type, RawPtr))
			throw new InternalError('IR span read of "$name", which does not begin with base:RawPtr, length:Int and owner:RawPtr as a span does');
	}

	static function findField(object:IrObject, name:String, objects:IrVerifyObjects):Null<IrObjectField> {
		var own = objects.field(object, name);
		if (own != null)
			return own;
		var baseName = object.base;
		if (baseName != null && objects.declared(baseName)) {
			var base = objects.shape(baseName);
			if (base != null)
				return findField(base, name, objects);
		}
		return null;
	}

	/** The signature of the topmost declaration of `name` at or above `objectName`: the physical signature of its slot. */
	static function sameFunctionSlotSignature(a:IrFunction, b:IrFunction):Bool {
		if (a.arguments.length != b.arguments.length || !sameType(a.result, b.result))
			return false;
		for (index in 1...a.arguments.length)
			if (!sameType(a.arguments[index].type, b.arguments[index].type))
				return false;
		return true;
	}

	static function slotSignature(objects:IrObjectTable, objectName:String, name:String,
			signature:(String) -> Null<IrSignature>):Null<IrSignature> {
		var found:Null<IrSignature> = null,
			current = objects.get(objectName);
		while (current != null) {
			for (method in current.methods)
				if (method.name == name) {
					var declared = signature(method.functionName.name);
					if (declared != null)
						found = declared;
				}
			current = current.base == null ? null : objects.get(current.base);
		}
		return found;
	}

	/** Whether two methods of one slot agree on everything but their receivers, which are each declaration's own class. */
	static function sameSlotSignature(a:{arguments:Array<IrType>, result:IrType, kind:IrFunctionKind},
			b:{
				arguments:Array<IrType>,
				result:IrType,
				kind:IrFunctionKind
			}):Bool {
		if (a.arguments.length != b.arguments.length || !sameType(a.result, b.result))
			return false;
		for (index in 1...a.arguments.length)
			if (!sameType(a.arguments[index], b.arguments[index]))
				return false;
		return true;
	}

	static function findMethodFunction(object:IrObject, name:String, objects:IrVerifyObjects):Null<String> {
		for (method in object.methods)
			if (method.name == name)
				return method.functionName.name;
		var baseName = object.base;
		if (baseName == null || !objects.declared(baseName))
			return null;
		var base = objects.shape(baseName);
		return base == null ? null : findMethodFunction(base, name, objects);
	}

	static function methodSignature(type:IrType, receiverSymbol:SymbolId, name:String,
			signatures:IrVerifyTable<IrSignature>,
			objects:IrVerifyObjects,
			interfaces:IrVerifyTable<IrInterface>):Null<{
				arguments:Array<IrType>,
				result:IrType,
				kind:IrFunctionKind
			}> {
		return switch type {
			case Obj(objectNameSym): var objectName = objectNameSym.name();
				var object = objects.shapeById(receiverSymbol);
				if (object == null)
					throw new InternalError('Unknown IR object "$objectName"');
				var functionName = findMethodFunction(object, name, objects);
				if (functionName == null || !signatures.exists(functionName)) null;
				else signatures.get(functionName);
			case Virtual(interfaceNameSym): var interfaceName = interfaceNameSym.name();
				var interfaceDecl = interfaces.getById(receiverSymbol);
				if (interfaceDecl == null) null;
				else {
					var method = findInterfaceMethod(interfaceDecl, name, interfaces);
					if (method == null)
						null;
					else {
						var arguments:Array<IrType> = [Virtual(SymbolTable.intern(interfaceName))];
						arguments = arguments.concat(method.arguments);
						{
							arguments: arguments, result: method.result, kind: Ordinary
						};
					}
				}
			default: null;
		};
	}

	static function findInterfaceMethod(interfaceDecl:IrInterface, name:String,
			interfaces:IrVerifyTable<IrInterface>):Null<IrInterfaceMethod> {
		for (method in interfaceDecl.methods)
			if (method.name == name)
				return method;
		for (base in interfaceDecl.bases) {
			var baseDecl = interfaces.get(base);
			if (baseDecl != null) {
				var found = findInterfaceMethod(baseDecl, name, interfaces);
				if (found != null)
					return found;
			}
		}
		return null;
	}

	static function requireObjectType(type:IrType, objects:IrVerifyObjects):IrObject {
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				var object = objects.shape(name);
				if (object == null)
					throw new InternalError('Unknown IR object "$name"');
				object;
			default: throw new InternalError("IR method receiver is not an object");
		};
	}

	static function addSignature(map:SymbolMap<IrSignature>, name:String, arguments:Array<IrType>,
			result:IrType):Void {
		var id = SymbolTable.intern(name);
		if (map.exists(id))
			throw new InternalError('Duplicate IR function "$name"');
		map.set(id, {arguments: arguments, result: result, kind: Ordinary});
	}

	/** The signature of `fn` as a check reads it. */
	public static function signatureOf(fn:IrFunction):IrSignature
		return {arguments: [for (argument in fn.arguments) argument.type], result: fn.result, kind: fn.kind};

	/** Whether two signatures read the same to a check: argument and result types and kind. */
	public static function sameSignature(before:IrSignature, after:IrSignature):Bool
		return IrDeclarationEquality.sameTypes(before.arguments, after.arguments)
			&& IrTypeIdentity.same(before.result, after.result)
			&& compiler.ir.codec.IrFunctionStateEquality.sameKind(before.kind, after.kind);

	/**
	 * What `prepare` reads of a function besides its signature, as the flags of the verification stage's summary of it
	 * (`IrVerifyStage.summarize`), so that a build reads only the functions that have one: a closure cast, a scalar function
	 * (`IrScalarArguments.PREFIX`), a function whose kind `prepare` checks against the lanes, a provider, which may be an inline
	 * enum's escape helper, and a scalar closure helper, a value array helper, a value-lane runtime helper, a Dynamic boundary
	 * helper, an enum helper and an optional or nullable helper, whose declarations `prepare` checks against their signatures, and a
	 * copy in another ABI, whose declaration it checks against its original.
	 */
	public static inline final CLOSURE_CAST = 1;

	public static inline final SCALAR_FUNCTION = 2;
	public static inline final LANE_CHECKED = 4;
	public static inline final PROVIDER = 8;
	public static inline final SCALAR_CLOSURE = 16;
	public static inline final VALUE_ARRAY_HELPER = 32;
	public static inline final VALUE_LANE_RUNTIME = 64;
	public static inline final DYNAMIC_HELPER = 128;
	public static inline final ENUM_HELPER = 256;
	public static inline final OPTIONAL_HELPER = 512;
	public static inline final ABI_COPY = 1024;

	public static function functionFlags(fn:IrFunction):Int {
		var flags = IrFunction.isScalarAbiKind(fn.kind) ? SCALAR_FUNCTION : 0;
		return flags | switch fn.kind {
			case ClosureCast(_): CLOSURE_CAST;
			case EnumTagAdapter(_, _), ValueArraySlot(_, _, _): LANE_CHECKED;
			case Provider(_,
				operation) if (isValueArrayOperation(IrProviders.base(operation))): PROVIDER | VALUE_ARRAY_HELPER;
			case Provider(_, operation) if (isDynamicOperation(IrProviders.base(operation))): PROVIDER | DYNAMIC_HELPER;
			case Provider(_,
				operation) if (isOptionalValueOperation(IrProviders.base(operation))): PROVIDER | OPTIONAL_HELPER;
			case Provider(_, _): PROVIDER;
			case ScalarClosure(_, _): SCALAR_CLOSURE;
			case ValueLaneRuntime(_): VALUE_LANE_RUNTIME;
			case EnumDynamicBox(_, _), EnumDynamicTest(_, _), EnumDynamicEquality(_), EnumDynamicUnbox(_),
				InlineEnumCase(_, _): ENUM_HELPER;
			case OptionalField(_, _, _, _), NullableScalar(_, _): OPTIONAL_HELPER;
			case ScalarArguments(_, _), OptionalScalar(_, _): ABI_COPY;
			default: 0;
		};
	}

	@:processWide("per-thread verification scratch for parallel IR verification")
	static final tlsScratch = new std.thread.ThreadLocal<IrVerifyScratch>();

	static function verifyScratch():IrVerifyScratch {
		var current = tlsScratch.value;
		if (current == null) {
			current = new IrVerifyScratch();
			tlsScratch.value = current;
		}
		return current;
	}

	static function expect(body:IrBody, value:IrValueId, type:IrType):Void {
		if (!sameType(body.valueType(value), type))
			throw new InternalError('IR value $value has the wrong type');
	}

	/** Whether two types are the same type, by `IrTypeIdentity.same`, the one structural type equality. */
	public static function isScalarWordCarrier(type:IrType):Bool
		return switch type {
			case RawPtr, TypeRef: true;
			case Abstract(sym) if (sym == IrTypeTools.NATIVE_CALLBACK): true;
			default: false;
		};

	/** Whether `IrOpcode.BitCast` may reinterpret bits from `input` to `output`. */
	public static function isValidBitCast(input:IrType, output:IrType):Bool
		return switch [input, output] {
			case [EnumTag(_), I32] | [I32, EnumTag(_)]: true;
			case [F64, I64] | [I64, F64]: true;
			case [F32, I32] | [I32, F32]: true;
			default: (isScalarWordCarrier(input) && sameType(output, I64))
				|| (sameType(input, I64) && isScalarWordCarrier(output));
		};

	public static inline function sameType(left:IrType, right:IrType):Bool
		return compiler.ir.IrTypeIdentity.same(left, right);

	static function isReference(type:IrType):Bool
		return switch type {
			case Bytes, RawPtr, ManagedBytes, Dyn, SharedRef, Nullable(_), Obj(_), Enum(_), Abstract(_), Virtual(_),
				Structure(_), Array(_), Iterator(_), Function(_, _), TypeRef: true;
			default: false;
		};

	static function isIdentityReference(type:IrType, objects:IrVerifyObjects):Bool
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				var object = objects.shape(name);
				object != null && !object.isValue;
			case Bytes, ManagedBytes, Virtual(_), Structure(_), Dyn, SharedRef, Array(_), Iterator(_): true;
			case Nullable(inner): isIdentityReference(inner, objects);
			default: false;
		};

	static function nullableOf(type:IrType):Null<IrType>
		return IrTypeTools.nullableElement(type);

	static function abiCompatible(actual:IrType, expected:IrType):Bool
		return switch expected {
			case Array(Dyn): switch actual {
					case Array(element): isReference(element) || (switch element {
							case EnumTag(_): true;
							default: false;
						});
					default: false;
				};
			case Dyn: isReference(actual);
			default: false;
		};

	/**
	 * Whether a call of the native `name` may define its result at `actual` rather than the declared `expected`: an array
	 * native of references (or of any storage) gives an element or an array at the receiver's own reference type.
	 */
	static function trustedNativeResult(name:String, actual:IrType, expected:IrType):Bool
		return name.startsWith("__array_")
			&& (name.endsWith("_ref") || name.endsWith("_any"))
			&& abiCompatible(actual, expected);

	public static function compatibleType(actual:IrType, expected:IrType,
			objects:compiler.core.Symbol.SymbolMap<IrObject>, interfaces:Map<String, IrInterface>):Bool
		return compatible(actual, expected,
			new IrVerifyObjects(new IrVerifyTable<IrObject>(IrVerifyProgram.OBJECTS, (key:String) -> {
				var id = compiler.core.Symbol.SymbolTable.known(key);
				id.isNone() ? null : objects.get(id);
			}, (key:String) -> {
			var id = compiler.core.Symbol.SymbolTable.known(key);
			!id.isNone() && objects.exists(id);
		})),
			new IrVerifyTable<IrInterface>(IrVerifyProgram.INTERFACES, (key:String) -> interfaces.get(key),
			(key:String) -> interfaces.exists(key)));

	static function compatible(actual:IrType, expected:IrType, objects:IrVerifyObjects,
			interfaces:IrVerifyTable<IrInterface>):Bool {
		if (sameType(actual, expected))
			return true;
		if (abiCompatible(actual, expected))
			return true;
		return switch actual {
			case Obj(actualNameSym): var actualName = actualNameSym.name();
				switch expected {
					case Obj(_):
						var object = objects.shape(actualName);
						if (object == null) false;
						else {
							var base = object.base;
							base != null && compatible(Obj(SymbolTable.intern(base)), expected, objects, interfaces);
						}
					case Dyn: true;
					default: false;
				};
			case Virtual(actualNameSym): var actualName = actualNameSym.name();
				switch expected {
					case Virtual(expectedNameSym): var expectedName = expectedNameSym.name();
						interfaceExtends(actualName, expectedName, interfaces);
					case Dyn: true;
					default: false;
				};
			case Array(actualElement): switch expected {
					case Array(expectedElement): (switch (expectedElement) {
							case Dyn: true;
							default: false;
						}) ? isReference(actualElement) : sameType(actualElement, expectedElement);
					case Dyn: true;
					default: false;
				};
			case Bytes, RawPtr, Function(_, _), Nullable(_), Structure(_): switch expected {
					case Dyn: true;
					default: false;
				};
			default: false;
		};
	}

	static function interfaceExtends(actual:String, expected:String, interfaces:IrVerifyTable<IrInterface>):Bool {
		if (actual == expected)
			return true;
		var declaration = interfaces.get(actual);
		if (declaration == null)
			return false;
		for (base in declaration.bases)
			if (interfaceExtends(base, expected, interfaces))
				return true;
		return false;
	}
}

/**
 * The type and definition site (block id and position) of each value of one function, by value id, in arrays that every function
 * reuses: a verification allocates no table and no record per value. `reset` clears only the ids the last function defined.
 */
/** Per-thread verification scratch owned by `IrVerifier.tlsScratch`. */
private class IrVerifyScratch {
	public final values = new IrVerifyValues();
	public final graph = new IrBodyGraph();
	public final handlerGraph = new IrBodyGraph();
	public final exact = new IrExactTypeFacts();

	public function new() {}
}

class IrVerifyValues {
	var blocks:Array<Int> = [];
	var positions:Array<Int> = [];
	var known:Array<Bool> = [];
	var defined:Array<Int> = [];
	var count = 0;

	public function new() {}

	public function reset():Void {
		for (index in 0...count)
			known[defined[index]] = false;
		count = 0;
	}

	public inline function exists(id:IrValueId):Bool
		return id.exists() && (id:Int) < known.length && known[id];

	public inline function blockOf(id:IrValueId):Int
		return blocks[id];

	public inline function positionOf(id:IrValueId):Int
		return positions[id];

	public function define(id:IrValueId, block:Int, position:Int):Void {
		if (!id.exists())
			throw new InternalError('Invalid IR value id $id');
		if (exists(id))
			throw new InternalError('Duplicate IR value $id');
		while (known.length <= (id:Int)) {
			known.push(false);
			blocks.push(0);
			positions.push(0);
		}
		known[id] = true;
		blocks[id] = block;
		positions[id] = position;
		if (count == defined.length)
			defined.push(id);
		else
			defined[count] = id;
		count++;
	}
}

/**
 * What tells an array of inline value lanes from an ordinary one in a program (its value classes, inline enums and reference
 * natives), and the check that no ordinary array operation of a function addresses one (`IrVerifier.verifyValueArraysLowered`); the
 * value array lowering checks each function it lowers, reading `key` as a fact (`IrArrayFactoryPass`).
 */
class IrValueArrayLanes {
	final valueObjects = new SymbolMap<Bool>();
	final valueEnums = new SymbolMap<Bool>();
	final ordinaryRefNatives = new SymbolMap<Bool>();

	/** By type id: 1 when a lane array, 0 when not, unset when not yet seen. */
	final lanes:Array<Int> = [];
	var frozen = false;

	public function new(program:IrProgram) {
		for (object in program.objects)
			if (object.isValue)
				valueObjects.set(SymbolTable.intern(object.name), true);
		for (declaration in program.enums)
			if (declaration.inlineStorage != null)
				valueEnums.set(SymbolTable.intern(declaration.name), true);
		for (native in program.natives)
			if (ordinaryRef(native.symbol))
				ordinaryRefNatives.set(SymbolTable.intern(native.name), true);
	}

	/** What the check depends on, as text: the value classes, the inline enums and the reference natives, each sorted. */
	public function key():String
		return sorted(valueObjects.keys()) + ";" + sorted(valueEnums.keys()) + ";" + sorted(ordinaryRefNatives.keys());

	/** Throws when an ordinary array operation of `fn` reads or writes an array of inline value lanes. */
	public function check(fn:IrFunction):Void {
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var invalid = switch body.opcode(row) {
					case IrOpcode.ArrayGet | IrOpcode.ArraySet | IrOpcode.IteratorNew: laneArray(body,
						body.operand(row, 0));
					case IrOpcode.Call:
						var name = body.symbol(row).name, found = false;
						if (IrValueArrayElementRewrite.isLogicalOperation(name))
							throw new InternalError('IR verification failed for ${fn.name}: the value array rewrite left "$name"');
						var nameId = SymbolTable.known(name);
						if (ordinaryRef(name) || (!nameId.isNone() && ordinaryRefNatives.exists(nameId))) {
							// A typed allocation is a native producer's array of the element its descriptor names, which
							// `__value_array_retype` migrates in place: typed as the lane array before it, like the native's result.
							if (body.output(row).exists() && laneArray(body, body.output(row))
								&& ((name.startsWith("__array_alloc_")
								&& name != "__array_alloc_typed_ref")
								|| name.startsWith("__array_concat_")
								|| name.startsWith("__array_splice_")))
								found = true;
							if (!found && body.operandCount(row) > 0 && laneArray(body, body.operand(row, 0)))
								found = true;
							if (!found && name.startsWith("__array_concat_")
								&& body.operandCount(row) > 1 && laneArray(body, body.operand(row, 1)))
								found = true;
						}
						found;
					default: false;
				};
				if (invalid)
					throw new InternalError('IR verification failed for ${fn.name}: ordinary array operation on inline value lanes');
				row = body.nextRow(row);
			}
		}
	}

	/** Pre-populates `lanes` up to `IrTypeIds.given()` so parallel cold workers only read it. */
	public function prepareParallel():Void {
		var total = compiler.ir.IrTypeIds.given();
		lanes.resize(total);
		for (id in 0...total)
			lanes[id] = isLaneArrayType(compiler.ir.IrTypeIds.type(id)) ? 1 : 0;
		frozen = true;
	}

	function isLaneArrayType(type:IrType):Bool
		return switch type {
			case Array(Obj(nameSym)) | Array(Nullable(Obj(nameSym))): var name = nameSym.name();
				var id = SymbolTable.known(name);
				!id.isNone() && valueObjects.exists(id);
			case Array(Enum(nameSym)) | Array(Nullable(Enum(nameSym))): var name = nameSym.name();
				var id = SymbolTable.known(name);
				!id.isNone() && valueEnums.exists(id);
			case Array(EnumTag(_)): true;
			default: false;
		};

	function laneArray(body:IrBody, value:IrValueId):Bool {
		var id = body.valueTypeId(value),
			known = id < lanes.length ? lanes[id] : -1;
		if (known < 0) {
			var result = isLaneArrayType(body.valueType(value));
			if (frozen)
				return result;
			known = result ? 1 : 0;
			while (lanes.length <= id)
				lanes.push(-1);
			lanes[id] = known;
		}
		return known == 1;
	}

	static function ordinaryRef(name:String):Bool
		return name.startsWith("__array_") && name.endsWith("_ref");

	static function sorted(keys:SymbolKeyIterator):String {
		var names = [for (id in keys) id.name()];
		std.Comparison.sort(names);
		return names.join(",");
	}
}

/** The check of each function `IrVerifier.inlineEnumChecks` gives, which reads what `context` spells besides the function. */
class IrInlineEnumChecks {
	public final context:String;
	public final check:(IrFunction) -> Void;

	public function new(context:String, @:escaping check:(IrFunction) -> Void) {
		this.context = context;
		this.check = check;
	}
}

/** The functions an edit made join and leave a prepared program (`IrVerifyFunctions.plan`), and the union of their flags. */
typedef IrVerifyEdit = {
	final joined:Array<IrFunction>;
	final left:Array<IrFunction>;
	final flags:Int;

	/** Whether no two of the functions after the edit share a name number (`IrVerifyFunctions.distinct`). */
	final distinct:Bool;
}

/**
 * What a prepared program (`IrVerifyProgram`) holds of its functions: the functions by name, the signatures checks read of them,
 * and the closure casts and lane carrier accessors among them. Each of these is one function's own, so an edit that makes
 * functions join or leave the program, or changes the signatures of some, is taken by forgetting what it held of each function that
 * left and adding each that joined (`plan`, `apply`), when the declarations are the same part by part and no function that joins or
 * leaves is one the program-level checks read by name (`declaredNames`).
 */
@:access(compiler.ir.IrVerifier)
class IrVerifyFunctions {
	/** The program's functions by name. */
	public var index(default, null):compiler.ir.pipeline.IrFunctionIndex;

	/** The program's functions, in its order: a copy, since the program's list may change after it is prepared. */
	var functions:Array<IrFunction>;

	final entryPoint:String;
	final objectList:Array<IrObject>;
	final natives:SymbolMap<IrSignature>;
	final enums:SymbolMap<IrEnum>;
	final enumList:Array<IrEnum>;
	final objectTable:IrObjectTable;
	final laneValues:IrInlineValueLayout;

	/** The signatures checks read, by `SymbolId`, made as they ask, until every one is made by the number of its name (`materialize`). */
	final made = new SymbolMap<IrSignature>();

	/**
	 * Every function's signature by the number of its name (`IrSymbol.functionKey`), once made (`materialize`): a parallel check
	 * only reads it.
	 */
	var madeByKey:Null<Array<Null<IrSignature>>> = null;

	/** By the `SymbolId` of a closure type's text, the function that casts closures to it (`IrVerifier.closureCastKey`). */
	public final closureCasts = new SymbolMap<String>();

	/** By `SymbolId`, each lane carrier accessor and whether it writes (`IrVerifier.carrierSlot`). */
	public final carrierSlots = new SymbolMap<Bool>();

	/** The names `declaredNames` gives, made on the first edit. */
	var declared:Null<SymbolMap<Bool>> = null;

	/** By the number of a name, the last plan that found a function of it held (`plan`). */
	final marks:Array<Int> = [];

	var plans = 0;

	/**
	 * Whether no two of `functions` share a name number: each is then the one the program's index holds of its name, so an edit
	 * that leaves every other in its place is planned from the functions it changed alone (`planChanged`).
	 */
	var distinct:Bool;

	public function new(program:IrProgram, functions:Array<IrFunction>, index:compiler.ir.pipeline.IrFunctionIndex,
			natives:SymbolMap<IrSignature>, enums:SymbolMap<IrEnum>,
			objectTable:IrObjectTable, eagerSignatures:Bool) {
		this.functions = functions.copy();
		this.index = index;
		this.natives = natives;
		this.enums = enums;
		this.objectTable = objectTable;
		entryPoint = program.entryPoint;
		objectList = program.objects;
		enumList = program.enums;
		laneValues = new IrInlineValueLayout(objectTable);
		distinct = distinctKeys(functions);
		// Parallel cold verification reads every signature from a table made up front, so worker threads never write a shared map.
		if (eagerSignatures)
			materialize();
	}

	/** The signature of the function or native `name`, as checks read it, or null. */
	public function signature(name:String):Null<IrSignature> {
		var nameId = SymbolTable.known(name);
		if (!nameId.isNone()) {
			var native = natives.get(nameId);
			if (native != null)
				return native;
		}
		var byKey = madeByKey;
		if (byKey != null) {
			var symbol = compiler.ir.IrSymbol.known(name);
			if (symbol == null)
				return null;
			var key = symbol.givenFunctionKey();
			return key >= 0 && key < byKey.length ? byKey[key] : null;
		}
		if (!nameId.isNone()) {
			var known = made.get(nameId);
			if (known != null)
				return known;
		}
		var fn = index.find(name);
		if (fn == null)
			return null;
		var read = IrVerifier.signatureOf(fn);
		made.set(SymbolTable.intern(name), read);
		return read;
	}

	/** Makes every function's signature, by the number of its name. */
	public function materialize():Void {
		if (madeByKey != null)
			return;
		var table:Array<Null<IrSignature>> = [];
		table.resize(compiler.ir.IrSymbol.functionKeysGiven());
		for (fn in functions)
			table[fn.symbol.functionKey()] = IrVerifier.signatureOf(fn);
		madeByKey = table;
	}

	/** Holds `fn` as the closure cast to its target type when it is one: no two functions may cast to one type. */
	public function addClosureCast(fn:IrFunction):Void {
		var key = IrVerifier.closureCastKey(fn);
		if (key == null)
			return;
		var keyId = SymbolTable.intern(key);
		if (closureCasts.exists(keyId))
			throw new InternalError('Duplicate closure cast for $key');
		closureCasts.set(keyId, fn.name);
	}

	/** Checks `fn` against the lanes (`IrVerifier.LANE_CHECKED`) and holds it when it is a lane carrier accessor. */
	public function addCarrierSlot(fn:IrFunction):Void {
		var writes = IrVerifier.carrierSlot(fn, enumList, objectTable, laneValues);
		if (writes != null)
			carrierSlots.set(SymbolTable.intern(fn.name), writes);
	}

	/**
	 * The names the program-level checks read a function by besides its own checks: the entry point, each value object's
	 * constructor, and each method, whose overrides must agree with its slot's signature. A function of one of them that joins or
	 * leaves makes the program prepared again.
	 */
	function declaredNames():SymbolMap<Bool> {
		var names = declared;
		if (names != null)
			return names;
		names = new SymbolMap<Bool>();
		names.set(SymbolTable.intern(entryPoint), true);
		for (object in objectList) {
			if (object.isValue)
				names.set(SymbolTable.intern(object.name + ".new"), true);
			for (method in object.methods)
				names.set(SymbolTable.intern(method.functionName.name), true);
		}
		declared = names;
		return names;
	}

	/**
	 * The functions of `now`, indexed by `names`, that join the program and those of the program that leave it, a function whose
	 * signature or kind changed doing both; a function whose body alone changed is the same to the program's checks. Null when
	 * the program must be prepared again: two functions share a name, a function that joins or leaves is read by name
	 * (`declaredNames`) or has a native's name, or one that joins fails its own checks or casts to a type another casts to. Holds
	 * nothing new: `apply` does.
	 */
	public function plan(now:Array<IrFunction>, names:compiler.ir.pipeline.IrFunctionIndex):Null<IrVerifyEdit> {
		// The column holds the last function of each name, so a function it does not hold shares its name with a later one.
		for (fn in now)
			if (!names.holds(fn))
				return null;
		var distinctNow = distinctKeys(now);
		var stamp = ++plans, joined:Array<IrFunction> = [], left:Array<IrFunction> = [];
		for (fn in functions) {
			var key = fn.symbol.functionKey();
			if (key >= marks.length)
				marks.resize(compiler.ir.IrSymbol.functionKeysGiven());
			marks[key] = stamp;
			var next = names.at(key);
			if (next == fn
				|| (next != null
				&& compiler.ir.reuse.IrWalkTables.sameSignature(fn, next)
				&& compiler.ir.codec.IrFunctionStateEquality.sameKind(fn.kind, next.kind)))
				continue;
			left.push(fn);
			if (next != null)
				joined.push(next);
		}
		for (fn in now) {
			var key = fn.symbol.functionKey();
			if (key >= marks.length || marks[key] != stamp)
				joined.push(fn);
		}
		return settle(joined, left, distinctNow, names);
	}

	/**
	 * `plan` for `now`, which `follows`: what this holds but at the positions `changed`, where a function of the same name number
	 * took another's place (`IrStageRun`). Only those are compared; every other is the one this holds, and the one `names` holds of
	 * its name, since no two share one.
	 */
	public function planChanged(now:Array<IrFunction>, names:compiler.ir.pipeline.IrFunctionIndex,
			changed:std.collections.ReadonlyArray<Int>):Null<IrVerifyEdit> {
		var joined:Array<IrFunction> = [], left:Array<IrFunction> = [];
		for (index in changed) {
			var fn = now[index], before = functions[index];
			if (!names.holds(fn) || fn.symbol.functionKey() != before.symbol.functionKey())
				return null;
			if (fn == before
				|| (compiler.ir.reuse.IrWalkTables.sameSignature(before, fn)
				&& compiler.ir.codec.IrFunctionStateEquality.sameKind(before.kind, fn.kind)))
				continue;
			left.push(before);
			joined.push(fn);
		}
		return settle(joined, left, true, names);
	}

	/** Whether `planChanged` may plan `now`: this holds as many functions, no two sharing a name number. */
	public inline function follows(now:Array<IrFunction>):Bool
		return distinct && now.length == functions.length;

	/** Whether no two of `list` share a name number. */
	function distinctKeys(list:Array<IrFunction>):Bool {
		var stamp = ++plans;
		for (fn in list) {
			var key = fn.symbol.functionKey();
			if (key >= marks.length)
				marks.resize(compiler.ir.IrSymbol.functionKeysGiven());
			if (marks[key] == stamp)
				return false;
			marks[key] = stamp;
		}
		return true;
	}

	/** The edit of `plan` and `planChanged` once its functions are known: null when the program must be prepared again. */
	function settle(joined:Array<IrFunction>, left:Array<IrFunction>, distinctNow:Bool,
			names:compiler.ir.pipeline.IrFunctionIndex):Null<IrVerifyEdit> {
		var flags = 0, declaredNames = declaredNames(), casts:Null<SymbolMap<Bool>> = null;
		for (fn in left) {
			var fnId = SymbolTable.known(fn.name);
			if (!fnId.isNone() && declaredNames.exists(fnId))
				return null;
			flags |= IrVerifier.functionFlags(fn);
		}
		try {
			for (fn in joined) {
				var fnId = SymbolTable.known(fn.name);
				if (!fnId.isNone() && (declaredNames.exists(fnId) || natives.exists(fnId)))
					return null;
				var own = IrVerifier.functionFlags(fn);
				flags |= own;
				var castTo = IrVerifier.closureCastKey(fn);
				if (castTo != null) {
					var castId = SymbolTable.intern(castTo);
					var holder = closureCasts.get(castId);
					if ((holder != null && !leaves(left, holder)) || (casts != null && casts.exists(castId)))
						return null;
					if (casts == null)
						casts = new SymbolMap<Bool>();
					casts.set(castId, true);
				}
				IrVerifier.checkHelper(fn, own, objectTable, enums, names);
				if (own & IrVerifier.LANE_CHECKED != 0)
					IrVerifier.carrierSlot(fn, enumList, objectTable, laneValues);
			}
		} catch (_:InternalError)
			return null;
		return {
			joined: joined,
			left: left,
			flags: flags,
			distinct: distinctNow
		};
	}

	static function leaves(left:Array<IrFunction>, name:String):Bool {
		for (fn in left)
			if (fn.name == name)
				return true;
		return false;
	}

	/**
	 * Holds `now`, indexed by `names`, after `edit`, its plan (`plan`, or `planChanged` for the positions `changed`): forgets each
	 * function that left, then adds each that joined.
	 */
	public function apply(edit:IrVerifyEdit, now:Array<IrFunction>, names:compiler.ir.pipeline.IrFunctionIndex,
			?changed:std.collections.ReadonlyArray<Int>):Void {
		var byKey = madeByKey;
		for (fn in edit.left) {
			var fnId = SymbolTable.known(fn.name);
			if (!fnId.isNone()) {
				made.remove(fnId);
				carrierSlots.remove(fnId);
			}
			var key = fn.symbol.functionKey();
			if (byKey != null && key < byKey.length)
				byKey[key] = null;
			var castTo = IrVerifier.closureCastKey(fn);
			if (castTo != null) {
				var castId = SymbolTable.known(castTo);
				if (!castId.isNone() && closureCasts.get(castId) == fn.name)
					closureCasts.remove(castId);
			}
		}
		if (changed != null)
			for (position in changed)
				functions[position] = now[position];
		else
			functions = now.copy();
		distinct = edit.distinct;
		index = names;
		for (fn in edit.joined) {
			if (byKey != null) {
				var key = fn.symbol.functionKey();
				if (key >= byKey.length)
					byKey.resize(compiler.ir.IrSymbol.functionKeysGiven());
				byKey[key] = IrVerifier.signatureOf(fn);
			}
			addClosureCast(fn);
			if (IrVerifier.functionFlags(fn) & IrVerifier.LANE_CHECKED != 0)
				addCarrierSlot(fn);
		}
	}

	/**
	 * What differs between what this holds, kept across edits (`apply`), and what `fresh` holds, prepared from the program after
	 * them, or null: a signature this made, every signature when this made them all, a closure cast or a lane carrier accessor.
	 */
	public function differenceFrom(fresh:IrVerifyFunctions):Null<String> {
		for (id => kept in made) {
			var name = id.name(), now = fresh.signature(name);
			if (now == null || !IrVerifier.sameSignature(kept, now))
				return 'the signature of $name';
		}
		var byKey = madeByKey;
		if (byKey != null) {
			fresh.materialize();
			var other = fresh.madeByKey, count = byKey.length;
			if (other != null && other.length > count)
				count = other.length;
			for (key in 0...count) {
				var kept = key < byKey.length ? byKey[key] : null,
					now = other != null && key < other.length ? other[key] : null;
				if (kept == null ? now != null : now == null || !IrVerifier.sameSignature(kept, now))
					return 'the signature of ${compiler.ir.IrSymbol.ofFunctionKey(key).name}';
			}
		}
		var castTo = firstDifferent(closureCasts, fresh.closureCasts);
		if (castTo != null)
			return 'the closure cast to $castTo';
		var slot = firstDifferent(carrierSlots, fresh.carrierSlots);
		return slot == null ? null : 'the lane carrier accessor $slot';
	}

	/** A key whose value differs between `here` and `there`, or that only one holds, or null. */
	static function firstDifferent<V>(here:SymbolMap<V>, there:SymbolMap<V>):Null<String> {
		for (key => value in here) {
			var other = there.get(key);
			if (!there.exists(key) || other == null || other != value)
				return key.name();
		}
		for (key in there.keys())
			if (!here.exists(key))
				return key.name();
		return null;
	}
}

/**
 * What the check of each function reads of the program (`IrVerifier.prepare`): its tables, each a kind of fact (`SIGNATURES` to
 * `CLOSURE_CASTS`, `CLASS_IDS`), and the inline enum check, whose context is one fact (`INLINE_ENUMS`). A check reads a table only through
 * `get` and `exists`, recorded as reads of the session's facts when a reader is given (`IrVerifyStage`).
 */
@:access(compiler.ir.IrVerifier)
class IrVerifyProgram {
	public static inline final SIGNATURES = 0;
	public static inline final OBJECTS = 1;
	public static inline final INTERFACES = 2;
	public static inline final ENUMS = 3;
	public static inline final GLOBALS = 4;
	public static inline final SCALAR_FUNCTIONS = 5;
	public static inline final CARRIER_SLOTS = 6;
	public static inline final PHYSICAL_VALUES = 7;
	public static inline final CLOSURE_CASTS = 8;
	public static inline final INLINE_ENUMS = 9;
	public static inline final CLASS_IDS = 10;

	/** A class but for its fields (`IrObjectTools.sameBesideFields`): what a check that names the fields it reads reads of it. */
	public static inline final OBJECT_SHAPES = 11;

	/** A field a class declares itself, by the class's name, `IrVerifyObjects.FIELD_OF` and the field's. */
	public static inline final OBJECT_FIELDS = 12;

	final checkBodies:Bool;

	/** Made again when a provider, which may be an inline enum's escape helper, joins or leaves (`update`). */
	public var inlineEnums(default, null):Null<IrInlineEnumChecks>;

	/** What the program holds of its functions, whose signatures `signatures` reads. */
	final held:IrVerifyFunctions;

	final signatures:IrVerifyTable<IrSignature>;
	final objects:IrVerifyTable<IrObject>;

	/** `objects`, as the checks of a function read it. */
	final objectReads:IrVerifyObjects;
	final interfaces:IrVerifyTable<IrInterface>;
	final enums:IrVerifyTable<IrEnum>;
	final globals:IrVerifyTable<IrType>;
	final scalarFunctions:IrVerifyTable<Bool>;
	final carrierSlots:IrVerifyTable<Bool>;
	final physicalValues:IrVerifyTable<Bool>;
	final closureCasts:IrVerifyTable<String>;

	/** A class's id where ids are the program's (`IrClassIdState.ofProgram`), else none: what proves an exact cast by id. */
	final classIds:IrVerifyTable<Int>;

	/** Whether the enum named has tag storage, read through `enums` so that a function's check depends on that enum's entry. */
	final isTag:(String) -> Bool;

	public function new(checkBodies:Bool, inlineEnums:Null<IrInlineEnumChecks>, held:IrVerifyFunctions,
			signatures:IrVerifyTable<IrSignature>,
			objects:IrVerifyTable<IrObject>, interfaces:IrVerifyTable<IrInterface>, enums:IrVerifyTable<IrEnum>,
			globals:IrVerifyTable<IrType>, scalarFunctions:IrVerifyTable<Bool>, carrierSlots:IrVerifyTable<Bool>,
			physicalValues:IrVerifyTable<Bool>, closureCasts:IrVerifyTable<String>, classIds:IrVerifyTable<Int>) {
		this.checkBodies = checkBodies;
		this.inlineEnums = inlineEnums;
		this.held = held;
		this.signatures = signatures;
		this.objects = objects;
		objectReads = new IrVerifyObjects(objects);
		this.interfaces = interfaces;
		this.enums = enums;
		this.globals = globals;
		this.scalarFunctions = scalarFunctions;
		this.carrierSlots = carrierSlots;
		this.physicalValues = physicalValues;
		this.closureCasts = closureCasts;
		this.classIds = classIds;
		isTag = name -> {
			var declaration = enums.get(name);
			declaration != null && IrEnumTagStorage.eligible(declaration);
		};
	}

	/** Prepares tables and per-thread reader dispatch for parallel memoized verification. */
	public function prepareParallel():Void {
		held.materialize();
		held.index.materialize();
		signatures.useTlsReader = true;
		objects.useTlsReader = true;
		interfaces.useTlsReader = true;
		enums.useTlsReader = true;
		globals.useTlsReader = true;
		scalarFunctions.useTlsReader = true;
		carrierSlots.useTlsReader = true;
		physicalValues.useTlsReader = true;
		closureCasts.useTlsReader = true;
		classIds.useTlsReader = true;
	}

	/** Whether the last `update` compared the functions that changed alone (`IrVerifyFunctions.planChanged`). */
	public var updatedByChanges(default, null) = false;

	/**
	 * Holds `functions`, the program's after an edit that left its declarations the same part by part (`IrVerifyAnswers`): `held`
	 * forgets the functions that left and adds those that joined (`IrVerifyFunctions.plan`; given the positions `changed` since the
	 * functions it holds, `planChanged`, which compares those alone), and the inline enum checks are made again when a provider
	 * joined or left. Gives the functions that joined and left, or null when it cannot, holding what it held: the program is
	 * prepared again then, which gives the same error a fresh one would.
	 */
	public function update(program:IrProgram, functions:Array<IrFunction>, names:compiler.ir.pipeline.IrFunctionIndex,
			?changed:std.collections.ReadonlyArray<Int>):Null<IrVerifyEdit> {
		// Told what changed since the functions it holds (`IrStageRun`), it compares those alone.
		var byChanges = changed != null && held.follows(functions) ? changed : null;
		var edit = byChanges != null ? held.planChanged(functions, names, byChanges) : held.plan(functions, names);
		if (edit == null)
			return null;
		var enumChecks = inlineEnums;
		if (enumChecks != null && edit.flags & IrVerifier.PROVIDER != 0)
			try {
				enumChecks = IrVerifier.inlineEnumChecks(program);
			} catch (_:InternalError)
				return null;
		held.apply(edit, functions, names, byChanges);
		updatedByChanges = byChanges != null;
		inlineEnums = enumChecks;
		readThrough(null);
		signatures.useTlsReader = false;
		objects.useTlsReader = false;
		interfaces.useTlsReader = false;
		enums.useTlsReader = false;
		globals.useTlsReader = false;
		scalarFunctions.useTlsReader = false;
		carrierSlots.useTlsReader = false;
		physicalValues.useTlsReader = false;
		closureCasts.useTlsReader = false;
		classIds.useTlsReader = false;
		return edit;
	}

	/** Records the tables' reads in `reader` from here on (`IrVerifyTable.get`). */
	public function readThrough(reader:Null<compiler.ir.reuse.IrFactReader>):Void {
		signatures.reader = reader;
		objects.reader = reader;
		interfaces.reader = reader;
		enums.reader = reader;
		globals.reader = reader;
		scalarFunctions.reader = reader;
		carrierSlots.reader = reader;
		physicalValues.reader = reader;
		closureCasts.reader = reader;
		classIds.reader = reader;
	}

	/**
	 * The function whose name's number is `key` (`IrSymbol.functionKey`), whose signature a read of the name in `SIGNATURES` gets;
	 * null for a native or no declaration.
	 */
	public function functionAt(key:Int):Null<IrFunction>
		return held.index.at(key);

	/** What a read of `key` gets in each table, as the fact's answer (`IrVerifyAnswers.settle`). */
	public function signature(key:String):Null<IrSignature>
		return signatures.answer(key);

	public function object(key:String):Null<IrObject>
		return objects.answer(key);

	/** The answer of the field fact `key` (`IrVerifyProgram.OBJECT_FIELDS`). */
	public function objectField(key:String):Null<IrObjectField> {
		var parts = key.splitOnceLast(IrVerifyObjects.FIELD_OF) ?? {before: "", after: key};
		return compiler.ir.Ir.IrObjectTools.declaredField(objects.answer(parts.before), parts.after);
	}

	public function interfaceAnswer(key:String):Null<IrInterface>
		return interfaces.answer(key);

	public function enumAnswer(key:String):Null<IrEnum>
		return enums.answer(key);

	public function global(key:String):Null<IrType>
		return globals.answer(key);

	public function classId(key:String):Null<Int>
		return classIds.answer(key);

	/** A read of `key` in `SCALAR_FUNCTIONS`, `CARRIER_SLOTS` or `PHYSICAL_VALUES`. */
	public function flag(kind:Int, key:String):Null<Bool>
		return switch kind {
			case SCALAR_FUNCTIONS: scalarFunctions.answer(key);
			case CARRIER_SLOTS: carrierSlots.answer(key);
			case _: physicalValues.answer(key);
		};

	/** A read of `key` in `CLOSURE_CASTS`, or the inline enum check's context (`INLINE_ENUMS`). */
	public function text(kind:Int, key:String):Null<String> {
		var enumChecks = inlineEnums;
		return kind == CLOSURE_CASTS ? closureCasts.answer(key) : enumChecks == null ? null : enumChecks.context;
	}

	/**
	 * What differs between this program, kept across an edit (`update`), and `fresh`, prepared from the program after it, or null:
	 * the inline enum checks' context and what each holds of the functions (`IrVerifyFunctions.differenceFrom`). The declarations'
	 * tables are made from declarations the same part by part.
	 */
	public function differenceFrom(fresh:IrVerifyProgram):Null<String> {
		var here = inlineEnums, there = fresh.inlineEnums;
		if (here == null ? there != null : there == null || here.context != there.context)
			return 'the inline enum checks read ${here == null ? "nothing" : here.context}, '
				+ 'not ${there == null ? "nothing" : there.context}';
		return held.differenceFrom(fresh.held);
	}

	/** Checks `fn` against the program. */
	public function verify(fn:IrFunction):Void {
		try {
			IrEnumTagStorage.verifyFunction(fn, isTag);
			IrVerifier.verifyFunction(fn, signatures, objectReads, interfaces, enums, globals, scalarFunctions,
				carrierSlots,
				physicalValues, closureCasts, classIds);
			if (checkBodies) {
				var layout = fn.encodedBody().layoutDifference();
				if (layout != null)
					throw new InternalError('IR body layout: $layout');
			}
		} catch (error:InternalError)
			throw new InternalError('IR verification failed for ${fn.name}: ${error.message}', error.span);
	}
}

/**
 * A program table as the function-level verifier sees it: `get` and `exists` only, each a read of the fact of the table's kind and
 * the key when a reader records them (`IrVerifyProgram.readThrough`). A table has no way to iterate, so a function's check cannot
 * read what it did not record.
 */
class IrVerifyTable<V> {
	final read:(String) -> Null<V>;
	final has:(String) -> Bool;
	final readById:Null<(SymbolId) -> Null<V>>;
	final kind:Int;

	@:processWide("per-thread IrFactReader for parallel memoized IR verification")
	public static final threadReader = new std.thread.ThreadLocal<Null<compiler.ir.reuse.IrFactReader>>();

	public var reader:Null<compiler.ir.reuse.IrFactReader> = null;
	public var useTlsReader:Bool = false;

	public function new(kind:Int, @:escaping read:(String) -> Null<V>, @:escaping has:(String) -> Bool,
			@:escaping ?readById:(SymbolId) -> Null<V>) {
		this.kind = kind;
		this.read = read;
		this.has = has;
		this.readById = readById;
	}

	public function get(key:String):Null<V> {
		var recording = useTlsReader ? threadReader.value : reader;
		if (recording != null)
			recording.read(kind, key);
		return read(key);
	}

	/** Fast `SymbolId` lookup (zero string hashing when `readById` is backed by `SymbolMap`). */
	public inline function getById(id:SymbolId):Null<V> {
		var recording = useTlsReader ? threadReader.value : reader;
		if (recording != null)
			recording.read(kind, id.name());
		var byId = readById;
		return byId != null ? byId(id) : read(id.name());
	}

	public function exists(key:String):Bool {
		var recording = useTlsReader ? threadReader.value : reader;
		if (recording != null)
			recording.read(kind, key);
		return read(key) != null || has(key);
	}

	/** What a read of `key` gets, as the fact's answer. */
	public function answer(key:String):Null<V>
		return read(key);

	/** `answer`, by the key's symbol. */
	public inline function answerById(id:SymbolId):Null<V> {
		var byId = readById;
		return byId != null ? byId(id) : read(id.name());
	}

	/** Whether the table knows `key`, as `exists` tells it, without recording a read. */
	public function knows(key:String):Bool
		return read(key) != null || has(key);

	/** The reader a read is recorded in now, or null. */
	public inline function recording():Null<compiler.ir.reuse.IrFactReader>
		return useTlsReader ? threadReader.value : reader;
}

/**
 * The program's objects as the checks of a function read them: a class but for its fields (`IrVerifyProgram.OBJECT_SHAPES`), and
 * the fields a check names, each a fact of its own (`OBJECT_FIELDS`). A function so checked is not checked again when a class it
 * uses gains a field. A check that reads a class's fields as a whole reads `whole`.
 */
class IrVerifyObjects {
	/** Between a class's name and a field's in a field fact's key: no name holds a space. */
	public static inline final FIELD_OF = " ";

	public final whole:IrVerifyTable<IrObject>;

	public function new(whole:IrVerifyTable<IrObject>)
		this.whole = whole;

	/** The class `key`, of which the caller reads no field. */
	public function shape(key:String):Null<IrObject> {
		var recording = whole.recording();
		if (recording != null)
			recording.read(IrVerifyProgram.OBJECT_SHAPES, key);
		return whole.answer(key);
	}

	/** `shape`, by the class's symbol. */
	public function shapeById(id:SymbolId):Null<IrObject> {
		var recording = whole.recording();
		if (recording != null)
			recording.read(IrVerifyProgram.OBJECT_SHAPES, id.name());
		return whole.answerById(id);
	}

	/** Whether the program declares the class `key`. */
	public function declared(key:String):Bool {
		var recording = whole.recording();
		if (recording != null)
			recording.read(IrVerifyProgram.OBJECT_SHAPES, key);
		return whole.knows(key);
	}

	/** The field `name` that `object`, read as a shape, declares itself, or null. */
	public function field(object:IrObject, name:String):Null<IrObjectField> {
		var recording = whole.recording();
		if (recording != null)
			recording.read(IrVerifyProgram.OBJECT_FIELDS, object.name + FIELD_OF + name);
		return compiler.ir.Ir.IrObjectTools.declaredField(object, name);
	}
}
