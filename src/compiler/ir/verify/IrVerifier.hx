package compiler.ir.verify;

import compiler.ir.cfg.IrGraph;
import compiler.ir.cfg.IrReducibility;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrObjectTable;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrOperands;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.model.IrTypeTools;
import compiler.ir.model.IrValueId;
import compiler.ir.model.TypeKey;
import compiler.ir.names.IrReceiverCheck;
import compiler.ir.names.IrReferenceIdentity;
import compiler.ir.passes.arrays.IrArrayFactory;
import compiler.ir.passes.enums.IrEnumDynamicDispatch;
import compiler.ir.passes.enums.IrEnumTagStorage;
import compiler.ir.passes.enums.IrInlineEnumLayout;
import compiler.ir.passes.enums.IrInlineEnumStorage;
import compiler.ir.passes.objects.IrTypedInterfaceDispatch;
import compiler.ir.passes.scalars.IrHlScalarRef;
import compiler.ir.passes.scalars.IrScalarArguments;
import compiler.ir.passes.scalars.IrScalarWordBits;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.passes.values.IrValueLaneReference;

import compiler.core.InternalError;
import compiler.ir.model.Ir;
import compiler.ir.model.Ir.IrInterface;
import compiler.ir.model.Ir.IrEnum;
import compiler.ir.model.Ir.IrCNativeArgumentMode;
import compiler.ir.model.IrFunction.IrFunctionKind;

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

	/** A producer boundary must not pass typed enum conversions to a backend without resolution. */
	public static function verifyResolvedEnumOperations(functions:Array<IrFunction>):Void {
		for (fn in functions)
			for (block in fn.blocks)
				for (located in block.instructions)
					switch located.value {
						case Intrinsic(_, InlineEnumBox(_) | InlineEnumUnbox(_) | EnumTagBox(_) | EnumTagUnbox(_), _):
							throw new InternalError('IR verification failed for ${fn.name}: unresolved typed enum conversion');
						default:
					}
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
		var selected:Map<String, IrEnum> = [
			for (declaration in program.enums)
				if (declaration.inlineStorage != null) declaration.name => declaration
		];
		if (!selected.keys().hasNext())
			return null;
		function forbidden(type:IrType):Null<String>
			return switch type {
				case Enum(name): selected.exists(name) ? name : null;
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
		var escapes:Map<String, Bool> = [],
			nativeSymbols = [for (native in program.natives) native.name => native.symbol];
		var selectedTypes = [
			for (name => declaration in selected)
				TypeKey.of(Enum(name)).toString() => declaration
		];
		// The escape helpers are providers: with the functions' flags (`functionFlags`), only those are read.
		var functions = program.functions;
		for (position in 0...functions.length) {
			if (flags != null && flags[position] & PROVIDER == 0)
				continue;
			var fn = functions[position];
			switch fn.kind {
				case Provider(subject, operation):
					var declaration = selectedTypes.get(subject.toString());
					if (declaration != null) {
						var box = operation == compiler.core.Provides.ProviderOperations
							.detailed(compiler.core.Provides.ProviderOperation.InlineEnumHelper, "box"),
							unbox = operation == compiler.core.Provides.ProviderOperations
								.detailed(compiler.core.Provides.ProviderOperation.InlineEnumHelper, "unbox"),
							storage:IrType = Obj(declaration.inlineStorage);
						if ((box || unbox)
							&& fn.arguments.length == 1
							&& sameType(fn.arguments[0].type, box ? storage : Dyn)
							&& sameType(fn.result, box ? Dyn : storage))
							escapes.set(fn.name, true);
					}
				default:
			}
		}

		for (object in program.objects)
			for (field in object.fields)
				if (fails(field.type))
					check(field.type, 'field ${object.name}.${field.name}');
		for (field in program.staticFields)
			if (fails(field.type))
				check(field.type, 'static field ${field.name}');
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
		var selectedNames = [for (name in selected.keys()) name],
			escapeNames = [for (name in escapes.keys()) name];
		selectedNames.sort(Reflect.compare);
		escapeNames.sort(Reflect.compare);
		var context = selectedNames.join(",")
			+ "|"
			+ escapeNames.join(",")
			+ "|"
			+ [for (native in program.natives) native.name + "=" + native.symbol].join(",");
		return new IrInlineEnumChecks(context, function(fn:IrFunction):Void {
			var original = IrTypedInterfaceDispatch.originalEntryName(fn.name);
			if (escapes.exists(original))
				return;
			for (argument in fn.arguments)
				if (fails(argument.type))
					check(argument.type, 'argument ${fn.name}');
			if (fails(fn.result))
				check(fn.result, 'result ${fn.name}');
			var descriptors:Null<Map<Int, IrType>> = null;
			for (block in fn.blocks)
				for (located in block.instructions)
					switch located.value {
						case TypeValue(out, type) if (forbidden(type) != null):
							if (descriptors == null)
								descriptors = [];
							descriptors.set(out.id, type);
						default:
					}
			var anyDescriptors = descriptors != null;
			function descriptorUse(value:IrValue, instruction:Null<IrInstruction>):Void {
				var type = descriptors.get(value.id);
				if (type == null)
					return;
				var valid = false;
				if (instruction != null)
					switch instruction {
						case Call(out, callee, arguments):
							var symbol = nativeSymbols.get(callee.name);
							if (symbol == null)
								symbol = callee.name;
							if (arguments.length > 1 && arguments[1].id == value.id) {
								if (symbol == "__value_array_alloc" || symbol == "__value_array_retype"
									|| symbol == "__array_alloc_typed_ref")
									valid = switch out.type {
										case Array(element): sameType(element, type);
										default: false;
									};
								else if (symbol == "__std_is_exact_type"
									&& StringTools.startsWith(original, "$value-array:bridge:")) {
									var bridge = "$value-array:bridge:" + haxe.crypto.Base64
										.encode(compiler.ir.codec.IrTypeCodec.encode(type)) + ":accepts";
									valid = original == bridge && fn.arguments.length == 1
										&& sameType(fn.arguments[0].type, Dyn) && sameType(fn.result, Bool);
								} else if ((symbol == "__std_is_exact_type" || symbol == "__std_is_of_type")
									&& logicalEnumDescriptorFunction(original))
									valid = switch type {
										case Enum(name): var expected = original == IrEnumDynamicDispatch.EQUAL
											|| original == IrEnumDynamicDispatch.REFLECT ? 2 : 1,
											allDynamic = fn.arguments.length == expected;
											for (argument in fn.arguments) if (!sameType(argument.type,
												Dyn)) allDynamic = false;
											selected.exists(name) && allDynamic && sameType(fn.result, Bool);
										default: false;
									};
							}
						default:
					}
				if (!valid)
					check(type, 'non-array descriptor use ${fn.name}');
			}
			for (binding in fn.debugBindings) {
				if (fails(binding.value.type))
					check(binding.value.type, 'debug binding ${fn.name}');
				if (anyDescriptors)
					descriptorUse(binding.value, null);
			}
			for (block in fn.blocks) {
				for (located in block.instructions) {
					var instruction = located.value,
						out = IrOperands.output(instruction);
					if (out != null && fails(out.type))
						check(out.type, 'instruction output ${fn.name}');
					for (inputIndex in 0...IrOperands.count(instruction)) {
						var input = IrOperands.at(instruction, inputIndex);
						if (fails(input.type))
							check(input.type, 'instruction operand ${fn.name}');
						if (anyDescriptors)
							descriptorUse(input, instruction);
					}
					switch instruction {
						case Phi(_, inputs):
							for (input in inputs) {
								if (fails(input.value.type))
									check(input.value.type, 'phi input ${fn.name}');
								if (anyDescriptors)
									descriptorUse(input.value, null);
							}
						case MakeEnum(_, name, _, _) if (selected.exists(name)):
							check(Enum(name), 'boxed constructor ${fn.name}');
						default:
					}
				}
				if (block.terminator != null)
					switch block.terminator.value {
						case Return(value), Throw(value), Rethrow(value), Branch(value, _, _), Switch(value, _, _):
							if (fails(value.type))
								check(value.type, 'terminator ${fn.name}');
							if (anyDescriptors)
								descriptorUse(value, null);
						default:
					}
			}
		});
	}

	static function logicalEnumDescriptorFunction(name:String):Bool
		return name == IrEnumDynamicDispatch.EQUAL
			|| name == IrEnumDynamicDispatch.REFLECT
			|| StringTools.startsWith(name, "$enum-dynamic-test:");

	public static function verify(program:IrProgram):Void {
		verifySelected(program, null);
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
	 * round-trip through an `IrBody` (docs/design/IR_CORE_COLUMNS.md).
	 */
	public static function prepare(program:IrProgram, checkBodies:Bool, ?flags:Array<Int>,
			?names:compiler.ir.pipeline.IrFunctionIndex):IrVerifyProgram {
		var functions = program.functions,
			flagsOf = flags != null ? flags : [for (fn in functions) functionFlags(fn)],
			functionsByName = names != null ? names : new compiler.ir.pipeline.IrFunctionIndex("verifier", functions),
			index = IrProgramIndex.of(program);
		// The column holds the last function of each name, so a function it does not hold shares its name with a later one.
		for (fn in functions)
			if (!functionsByName.holds(fn))
				throw new InternalError('Duplicate IR function "${fn.name}"');
		var natives:Map<String, IrSignature> = [];
		for (native in program.natives)
			addSignature(natives, native.name, native.arguments, native.result);
		for (native in program.cNatives)
			verifyCNative(native);
		for (native in program.cNatives)
			addSignature(natives, native.name, native.arguments, native.result);
		for (name in natives.keys())
			if (functionsByName.find(name) != null)
				throw new InternalError('Duplicate IR function "$name"');
		// The signatures of functions are read from them as checks ask, each made once.
		var made:Map<String, IrSignature> = [];
		function signature(name:String):Null<IrSignature> {
			var native = natives.get(name);
			if (native != null)
				return native;
			var known = made.get(name);
			if (known != null)
				return known;
			var fn = functionsByName.find(name);
			if (fn == null)
				return null;
			var read = signatureOf(fn);
			made.set(name, read);
			return read;
		}
		var closureCasts:Map<String, String> = [];
		for (position in 0...functions.length)
			if (flagsOf[position] & CLOSURE_CAST != 0)
				switch functions[position].kind {
					case ClosureCast(target):
						var key = Std.string(target);
						if (closureCasts.exists(key))
							throw new InternalError('Duplicate closure cast for $key');
						closureCasts.set(key, functions[position].name);
					default:
				}
		var objects = index.objectsByName();
		var physicalValues:Map<String, Bool> = [];
		for (object in program.objects) {
			if (objects.get(object.name) != object)
				throw new InternalError('Duplicate IR object "${object.name}"');
			for (field in object.fields)
				if (field.scalarStorage != null && !validScalarStorage(field.type, field.scalarStorage))
					throw new InternalError('Invalid scalar storage for "${object.name}.${field.name}"');
				else if (field.nullableScalarStorage != null
					&& !validNullableScalarStorage(field.type, field.nullableScalarStorage))
					throw new InternalError('Invalid nullable scalar storage for "${object.name}.${field.name}"');
		}
		for (object in program.objects)
			if (object.isValue) {
				var name = object.name + ".new",
					constructor = signature(name),
					fn = functionsByName.find(name);
				if (constructor != null && !sameType(constructor.result, Obj(object.name)))
					throw new InternalError('IR value constructor "$name" must return its value');
				if (constructor != null && fn != null && fn.arguments.length > 0 && fn.arguments[0].name == "this")
					throw new InternalError('IR value constructor "$name" must not take a receiver');
			}
		// A method slot has one physical signature, its topmost declaration's. An override in it with another one is handed
		// values it does not expect when called through the slot (IrOverrideBridges gives such overrides a bridge). Calls are
		// checked against their receiver's own entry, so with every entry agreeing with its slot, calls agree with it too.
		for (object in program.objects)
			if (object.base != null)
				for (method in object.methods) {
					var own = signature(method.functionName.name),
						slot = slotSignature(objects, object.base, method.name, signature);
					if (own != null && slot != null && !sameSlotSignature(own, slot))
						throw new InternalError('IR override "${method.functionName}" of slot "${method.name}" takes ${own.arguments.slice(1)} and returns ${own.result}, but the slot takes ${slot.arguments.slice(1)} and returns ${slot.result}');
				}
		// Private enum records and values containing opaque references need logical escape adapters.
		for (object in program.objects)
			if (object.isValue && StringTools.startsWith(object.name, IrInlineEnumLayout.VALUE_PREFIX))
				physicalValues.set(object.name, true);
		var physicalTable = new IrVerifyTable<Bool>(IrVerifyProgram.PHYSICAL_VALUES,
			(key:String) -> physicalValues.get(key),
			(key:String) -> physicalValues.exists(key));
		var changed = true;
		while (changed) {
			changed = false;
			for (object in program.objects)
				if (object.isValue && !physicalValues.exists(object.name))
					for (field in object.fields)
						if (requiresLogicalValueAdapter(field.type, physicalTable)) {
							physicalValues.set(object.name, true);
							changed = true;
							break;
						}
		}
		var interfaces = index.interfacesByName();
		for (interfaceDecl in program.interfaces)
			if (interfaces.get(interfaceDecl.name) != interfaceDecl)
				throw new InternalError('Duplicate IR interface "${interfaceDecl.name}"');
		var objectTable = IrObjectTable.of(objects), enums = index.enumsByName();
		for (enumDecl in program.enums) {
			if (enums.get(enumDecl.name) != enumDecl)
				throw new InternalError('Duplicate IR enum "${enumDecl.name}"');
			IrInlineEnumStorage.validate(enumDecl, objectTable);
		}
		var inlineEnums = inlineEnumChecks(program, flagsOf);
		IrEnumTagStorage.verify(program);
		var globals = index.staticFieldsByName();
		for (field in program.staticFields)
			if (globals.get(field.name) != field)
				throw new InternalError('Duplicate IR static field "${field.name}"');
		// Carrier results are permitted only for an actual reference leaf in a lane array.
		var carrierSlots:Map<String, Bool> = [];
		var laneValues = new IrInlineValueLayout(objectTable);
		for (position in 0...functions.length) {
			if (flagsOf[position] & LANE_CHECKED == 0)
				continue;
			var fn = functions[position];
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
				continue;
			var fieldFound = false;
			var stored = switch access.element {
				case Enum(name), Nullable(Enum(name)):
					var resolved = IrInlineEnumStorage.resolve(program.enums, objectTable, name);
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
			carrierSlots.set(fn.name, access.write);
		}
		if (signature(program.entryPoint) == null)
			throw new InternalError('Unknown IR entry point "${program.entryPoint}"');
		return new IrVerifyProgram(checkBodies, inlineEnums, functionsByName,
			new IrVerifyTable<IrSignature>(IrVerifyProgram.SIGNATURES, signature, (key:String) -> false),
			new IrVerifyTable<IrObject>(IrVerifyProgram.OBJECTS, (key:String) -> objects.get(key),
			(key:String) -> objects.exists(key)),
			new IrVerifyTable<IrInterface>(IrVerifyProgram.INTERFACES, (key:String) -> interfaces.get(key),
			(key:String) -> interfaces.exists(key)),
			new IrVerifyTable<IrEnum>(IrVerifyProgram.ENUMS, (key:String) -> enums.get(key),
			(key:String) -> enums.exists(key)),
			new IrVerifyTable<IrType>(IrVerifyProgram.GLOBALS, (key:String) -> {
				var field = globals.get(key);
				field == null ? null : field.type;
			}, (key:String) -> globals.exists(key)),
				new IrVerifyTable<Bool>(IrVerifyProgram.SCALAR_FUNCTIONS,
				(key:String) -> StringTools.startsWith(key, IrScalarArguments.PREFIX)
				&& functionsByName.find(key) != null ? true : null,
				(key:String) -> false),
				new IrVerifyTable<Bool>(IrVerifyProgram.CARRIER_SLOTS, (key:String) -> carrierSlots.get(key),
				(key:String) -> carrierSlots.exists(key)),
				new IrVerifyTable<Bool>(IrVerifyProgram.PHYSICAL_VALUES, (key:String) -> physicalValues.get(key),
				(key:String) -> physicalValues.exists(key)),
				new IrVerifyTable<String>(IrVerifyProgram.CLOSURE_CASTS, (key:String) -> closureCasts.get(key),
				(key:String) -> closureCasts.exists(key)));
	}

	static function validScalarStorage(type:IrType, storage:IrScalarStorage):Bool {
		var size = storage.size;
		return switch type {
			case I32: size == 1 || size == 2 || size == 4;
			case EnumTag(_): size == 4;
			case I64: size == 1 || size == 2 || size == 4 || size == 8;
			case F32: size == 4;
			case F64: size == 8;
			case Bool: size == 1;
			case RawPtr: size == 4 || size == 8;
			default: false;
		};
	}

	static function validNullableScalarStorage(type:IrType, storage:IrScalarStorage):Bool
		return switch type {
			case Nullable(I32): storage.size == 1 || storage.size == 2;
			case Nullable(I64): storage.size == 1 || storage.size == 2 || storage.size == 4;
			default: false;
		};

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

	static function validAggregateLayout(size:Int, alignment:Int):Bool
		return size > 0 && size <= 0x10000000 && alignment > 0 && alignment <= 0x10000
			&& (alignment & (alignment - 1)) == 0;

	@:allow(compiler.ir.verify.IrVerifyProgram)
	static function verifyFunction(fn:IrFunction, signatures:IrVerifyTable<{
		arguments:Array<IrType>,
		result:IrType,
		kind:IrFunctionKind
	}>,
			objects:IrVerifyTable<IrObject>, interfaces:IrVerifyTable<IrInterface>, enums:IrVerifyTable<IrEnum>,
			globals:IrVerifyTable<IrType>,
			scalarFunctions:IrVerifyTable<Bool>, carrierSlots:IrVerifyTable<Bool>, physicalValues:IrVerifyTable<Bool>,
			closureCasts:IrVerifyTable<String>):Void {
		if (IrHlScalarRef.element(fn.result) != null || IrHlScalarRef.isArea(fn.result))
			throw new InternalError("A scalar stack reference cannot be returned");
		if (IrValueLaneReference.isCarrier(fn.result)
			&& !(carrierSlots.exists(fn.name) && carrierSlots.get(fn.name) == false))
			throw new InternalError("A value lane reference cannot be returned");
		for (arg in fn.arguments)
			if ((IrHlScalarRef.element(arg.type) != null || IrHlScalarRef.isArea(arg.type))
				&& !StringTools.startsWith(fn.name, IrScalarArguments.PREFIX))
				throw new InternalError("A scalar stack reference cannot cross an ordinary function boundary");
			else if (IrValueLaneReference.isCarrier(arg.type)
				&& !StringTools.startsWith(fn.name, IrScalarArguments.PREFIX)
				&& !(carrierSlots.exists(fn.name) && carrierSlots.get(fn.name) == true))
				throw new InternalError("A value lane reference cannot cross an ordinary function boundary");
		var graph = new IrGraph(fn), values = scratchValues;
		IrReducibility.verify(fn, graph);
		values.reset();
		// Lane and scalar stack references are rare. A function whose arguments and outputs have none of those types has no operand of
		// those types either (an operand has the type of its definition, checked below), so the operand scans for them are skipped.
		var lanes = false, scalarRefs = false, made = 0, limit = 0;
		for (argument in fn.arguments) {
			lanes = lanes || IrValueLaneReference.isCarrier(argument.type);
			scalarRefs = scalarRefs || IrHlScalarRef.element(argument.type) != null
				|| IrHlScalarRef.isArea(argument.type);
			made++;
			if (argument.id >= limit)
				limit = argument.id + 1;
		}
		for (block in fn.blocks)
			for (located in block.instructions) {
				var produced = IrOperands.output(located.value);
				if (produced != null) {
					lanes = lanes || IrValueLaneReference.isCarrier(produced.type);
					scalarRefs = scalarRefs || IrHlScalarRef.element(produced.type) != null
						|| IrHlScalarRef.isArea(produced.type);
					made++;
					if (produced.id >= limit)
						limit = produced.id + 1;
				}
			}
		for (binding in fn.debugBindings) {
			made++;
			if (binding.value.id >= limit)
				limit = binding.value.id + 1;
		}
		// Every table indexed by value id is sized to the highest id, so ids stay near the count of values: a pass numbers new values
		// from `IrFunction.nextValueId` (or `IrBuilder.freshValue`), and only the values it later drops leave gaps.
		if (limit > SPARSE_VALUE_SLACK + SPARSE_VALUE_FACTOR * made)
			throw new InternalError('IR function ${fn.name} numbers a value ${limit - 1} but names only $made values: '
				+ 'value ids must be dense, numbered from IrFunction.nextValueId');
		for (argument in fn.arguments)
			values.define(argument, fn.blocks[0].id, -1);
		for (id in graph.order) {
			var block = graph.block(id), ordinary = false;
			for (position in 0...block.instructions.length) {
				var instruction = block.instructions[position].value;
				verifyScalarReferenceUse(instruction, scalarFunctions, carrierSlots, physicalValues, fn, signatures,
					closureCasts, lanes, scalarRefs);
				switch instruction {
					case Phi(_, _):
						if (ordinary)
							throw new InternalError("IR phis must precede ordinary instructions");
					case BeginTry(_, _, _):
						ordinary = true;
						if (position != block.instructions.length - 1)
							throw new InternalError("IR trap entry must end its block");
					default:
						ordinary = true;
				}
				var output = IrOperands.output(instruction);
				if (output != null)
					values.define(output, id, position);
			}
		}
		// A binding whose value was dropped keeps its id, which no new value may take (`IrFunction.nextValueId`): the debugger would
		// show the binding's local holding that other value.
		for (binding in fn.debugBindings) {
			var bound = binding.value;
			if (values.exists(bound.id)
				&& (values.nameOf(bound.id) != bound.name || !sameType(values.get(bound.id), bound.type)))
				throw new InternalError('Debug binding ${binding.name} names value ${bound.id}, which is another value here');
		}
		for (id in graph.order) {
			var block = graph.block(id);
			for (position in 0...block.instructions.length) {
				var instruction = block.instructions[position].value;
				for (valueIndex in 0...IrOperands.count(instruction)) {
					var value = IrOperands.at(instruction, valueIndex);
					verifyUse(value, id, position, values, graph);
				}
				switch instruction {
					case Phi(out, inputs):
						var expected = graph.predecessorCount(id);
						// A phi needs a predecessor to take each input from.
						if (expected == 0 || inputs.length != expected)
							throw new InternalError('Phi ${out.id} does not cover every predecessor');
						for (position in 0...inputs.length) {
							var input = inputs[position], repeated = false;
							for (earlier in 0...position)
								if (inputs[earlier].block == input.block)
									repeated = true;
							if (!graph.hasEdge(input.block, id) || repeated)
								throw new InternalError('Invalid phi predecessor ${input.block}');
							verifyUse(input.value, input.block, graph.block(input.block).instructions.length, values,
								graph);
							if (!sameType(input.value.type, out.type))
								throw new InternalError('Wrong phi input type for ${out.id}');
						}
					default:
				}
				verifyInstruction(instruction, values, signatures, objects, interfaces, enums, globals);
			}
			var terminator = block.terminator;
			if (terminator == null)
				throw new InternalError('Reachable IR block $id has no terminator');
			switch terminator.value {
				case Unreachable:
				// No value and no successor: nothing to check beyond the block ending here.
				case Return(value):
					verifyUse(value, id, block.instructions.length, values, graph);
					if (!sameType(value.type, fn.result))
						throw new InternalError('Wrong return type in ${fn.name}');
				case Throw(value), Rethrow(value):
					verifyUse(value, id, block.instructions.length, values, graph);
					if ((switch (value.type) {
						case Dyn: false;
						default: true;
					}))
						throw new InternalError("IR throw value is not Dyn");
				case Branch(condition, _, _):
					verifyUse(condition, id, block.instructions.length, values, graph);
					if ((switch (condition.type) {
						case Bool: false;
						default: true;
					}))
						throw new InternalError("IR branch condition is not Bool");
				case Switch(value, targets, _):
					verifyUse(value, id, block.instructions.length, values, graph);
					if ((switch (value.type) {
						case I32: false;
						default: true;
					}))
						throw new InternalError("IR switch value is not I32");
					if (targets.length == 0)
						throw new InternalError("IR switch has no targets");
				case Jump(_):
			}
		}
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
			case Obj(name): values.exists(name);
			case Nullable(element), Array(element), Iterator(element): requiresLogicalValueAdapter(element, values);
			case Function(arguments, result):
				var found = requiresLogicalValueAdapter(result, values);
				for (argument in arguments)
					if (requiresLogicalValueAdapter(argument, values))
						found = true;
				found;
			default: IrValueLaneReference.isCarrier(type);
		};

	/** A generated adapter may cast its erased receiver only at its declared semantic signature. */
	static function isGeneratedClosureAdapterCast(fn:IrFunction, output:IrValue, input:IrValue,
			signatures:IrVerifyTable<{
				arguments:Array<IrType>,
				result:IrType,
				kind:IrFunctionKind
			}>, closureCasts:IrVerifyTable<String>):Bool {
		var source:IrType, target:IrType;
		switch fn.kind {
			case ClosureAdapter(s, t):
				source = s;
				target = t;
			default:
				return false;
		}
		if (!sameType(input.type, Dyn)
			|| fn.arguments.length == 0
			|| !sameType(fn.arguments[0].type, Dyn)
			|| !sameType(output.type, source))
			return false;
		var actualTarget:IrType = Function([for (index in 1...fn.arguments.length) fn.arguments[index].type],
			fn.result);
		if (!sameType(target, actualTarget))
			return false;
		var castName = closureCasts.get(Std.string(source));
		if (castName == null)
			return false;
		var castSignature = signatures.get(castName);
		if (castSignature == null
			|| castSignature.arguments.length != 1
			|| !sameType(castSignature.arguments[0], Dyn)
			|| !sameType(castSignature.result, Dyn))
			return false;
		for (block in fn.blocks)
			for (located in block.instructions)
				switch located.value {
					case CallClosure(_, closure, _) if (closure.id == output.id):
						return true;
					default:
				}
		return false;
	}

	static function isGeneratedClosureAdapterValue(fn:IrFunction, value:IrValue,
			signatures:IrVerifyTable<{
				arguments:Array<IrType>,
				result:IrType,
				kind:IrFunctionKind
			}>):Bool {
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
			|| !sameType(target, value.type))
			return false;
		var targetArguments = switch target {
			case Function(arguments, _): arguments;
			default: return false;
		}, targetResult = switch target {
			case Function(_, result): result;
			default: return false;
		};
		for (block in fn.blocks)
			for (located in block.instructions)
				switch located.value {
					case InstanceClosure(output, name,
						receiver) if (output.id == value.id && receiver.id == fn.arguments[0].id):
						var adapter = signatures.get(name.name);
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
					default:
				}
		return false;
	}

	static function verifyScalarReferenceUse(instruction:IrInstruction, scalarFunctions:IrVerifyTable<Bool>,
			carrierSlots:IrVerifyTable<Bool>,
			physicalValues:IrVerifyTable<Bool>, fn:IrFunction, signatures:IrVerifyTable<{
				arguments:Array<IrType>,
				result:IrType,
				kind:IrFunctionKind
			}>, closureCasts:IrVerifyTable<String>, lanes:Bool, scalarRefs:Bool):Void {
		switch instruction {
			case ToDyn(output, value)
				if (sameType(output.type, Dyn)
				&& !IrValueLaneReference.isCarrier(value.type)
				&& requiresLogicalValueAdapter(value.type, physicalValues)
				&& !isGeneratedClosureAdapterValue(fn, value, signatures)):
				throw new InternalError("Inline value storage requires a logical Dynamic adapter");
			case SafeCast(output, value)
				if (sameType(output.type, Dyn)
				&& !IrValueLaneReference.isCarrier(value.type)
				&& requiresLogicalValueAdapter(value.type, physicalValues)
				|| sameType(value.type, Dyn)
				&& !IrValueLaneReference.isCarrier(output.type)
				&& requiresLogicalValueAdapter(output.type, physicalValues)
				&& !isGeneratedClosureAdapterCast(fn, output, value, signatures, closureCasts)):
				throw new InternalError("Inline value storage requires a logical cast adapter");
			default:
		}

		switch instruction {
			case StaticClosure(output, name), InstanceClosure(output, name, _)
				if (IrScalarArguments.isPrivateClosureType(output.type) && !scalarFunctions.exists(name.name)):
				throw new InternalError("A scalar closure must target a verified scalar function");
			case ToDyn(_, value) if (IrScalarArguments.isPrivateClosureType(value.type)):
				throw new InternalError("A scalar closure cannot cross a Dynamic boundary without an adapter");
			case SafeCast(output, value) if (IrScalarArguments.isPrivateClosureType(output.type)
				|| IrScalarArguments.isPrivateClosureType(value.type)):
				throw new InternalError("A scalar closure cannot cross a cast boundary without an adapter");
			default:
		}
		var output = IrOperands.output(instruction);
		if (output != null && IrValueLaneReference.isCarrier(output.type))
			switch instruction {
				case Call(_, name,
					_) if (name.name == IrValueLaneReference.PACK || name.name == IrValueLaneReference.READ):
				case ConstNull(_), FieldGet(_, _, _), Phi(_, _):
				case Call(_, name,
					_) if (name.name == IrHlScalarRef.LOAD || name.name == IrHlScalarRef.AREA_LOAD
					|| carrierSlots.exists(name.name) && carrierSlots.get(name.name) == false):
				default:
					throw new InternalError("Only a value lane operation can create a lane reference");
			}
		if (lanes)
			for (inputIndex in 0...IrOperands.count(instruction)) {
				var input = IrOperands.at(instruction, inputIndex);
				if (IrValueLaneReference.isCarrier(input.type))
					switch instruction {
						case FieldSet(_, _, value) if (value.id == input.id):
						case Phi(_, _):
						case Call(_, name, _) if (scalarFunctions.exists(name.name) || carrierSlots.exists(name.name)
							&& carrierSlots.get(name.name) == true):
						case Call(_, name, args)
							if ((name.name == IrHlScalarRef.STORE && args.length == 2 && args[1].id == input.id)
							|| (name.name == IrHlScalarRef.AREA_STORE && args.length == 3 && args[2].id == input.id)
							|| (name.name == IrHlScalarRef.ADDRESS && args.length == 1 && args[0].id == input.id)):
						case CallClosure(_, closure, args)
							if (IrScalarArguments.isPrivateClosureType(closure.type)
							&& scalarClosureArgument(closure.type, args, input)):
						case Call(_, name, args) if (name.name == IrValueLaneReference.UNPACK && args.length == 1
							&& args[0].id == input.id):
						case Call(_, name,
							args) if (name.name == IrValueLaneReference.WRITE && args.length == 4
							&& args[3].id == input.id):
						default:
							throw new InternalError("A value lane reference cannot escape its operation");
					}
			}
		if (output != null && IrHlScalarRef.element(output.type) != null)
			switch instruction {
				case Call(_, name, _) if (name.name == IrHlScalarRef.ADDRESS):
				default:
					throw new InternalError("Only a scalar address operation can create a stack reference");
			}
		if (output != null && IrHlScalarRef.isArea(output.type))
			switch instruction {
				case Call(_, name, args) if (name.name == IrHlScalarRef.RESULT_AREA && args.length == 1):
				default:
					throw new InternalError("Only a result area operation can create a result area");
			}
		if (scalarRefs)
			for (inputIndex in 0...IrOperands.count(instruction)) {
				var input = IrOperands.at(instruction, inputIndex);
				if (IrHlScalarRef.element(input.type) != null)
					switch instruction {
						case Call(_, name,
							args) if ((name.name == IrHlScalarRef.LOAD || name.name == IrHlScalarRef.STORE)
							&& args.length > 0
							&& args[0].id == input.id):
						case Call(_, name, _) if (scalarFunctions.exists(name.name)):
						case CallClosure(_, closure, args) if (scalarClosureArgument(closure.type, args, input)):
						default:
							throw new InternalError("A scalar stack reference cannot escape its call");
					}
						else if (IrHlScalarRef.isArea(input.type))
						switch instruction {
							case Call(_, name, args)
								if ((name.name == IrHlScalarRef.AREA_LOAD && args.length == 2
								|| name.name == IrHlScalarRef.AREA_STORE && args.length == 3)
								&& args[0].id == input.id):
							case Call(_, name, _) if (scalarFunctions.exists(name.name)):
							case CallClosure(_, closure, args) if (scalarClosureArgument(closure.type, args, input)):
							default:
								throw new InternalError("A result area cannot escape its call");
						}
			}
		switch instruction {
			case Phi(_, inputs):
				for (input in inputs)
					if (IrHlScalarRef.element(input.value.type) != null || IrHlScalarRef.isArea(input.value.type))
						throw new InternalError("A scalar stack reference cannot be merged");
			default:
		}
	}

	static function scalarClosureArgument(type:IrType, arguments:Array<IrValue>, input:IrValue):Bool
		return switch type {
			case Function(expected, _):
				var found = false;
				for (index in 0...arguments.length)
					if (arguments[index].id == input.id && index < expected.length
						&& sameType(expected[index], input.type))
						found = true;
				found;
			default: false;
		};

	static function verifyUse(value:IrValue, block:Int, position:Int, values:IrVerifyValues, graph:IrGraph):Void {
		require(values, value);
		if (!values.exists(value.id))
			throw new InternalError('Unknown IR definition ${value.id}');
		var definitionBlock = values.blockOf(value.id),
			definitionPosition = values.positionOf(value.id);
		if (definitionBlock == block ? definitionPosition >= position : !graph.dominates(definitionBlock, block))
			throw new InternalError('IR value ${value.id} does not dominate its use in block $block');
	}

	static function verifyInstruction(instruction:IrInstruction, values:IrVerifyValues,
			signatures:IrVerifyTable<{arguments:Array<IrType>, result:IrType, kind:IrFunctionKind}>,
			objects:IrVerifyTable<IrObject>,
			interfaces:IrVerifyTable<IrInterface>, enums:IrVerifyTable<IrEnum>, globals:IrVerifyTable<IrType>):Void
		switch instruction {
			case Phi(_, _):
			case ConstVoid(out):
				expect(out, Void);
			case ConstInt(out, _):
				switch out.type {
					case I32, I64:
					default: throw new InternalError('IR integer constant ${out.id} must produce I32 or I64');
				}
			case ConstFloat(out, _):
				if ((switch (out.type) {
					case F64: false;
					default: true;
				}) && (switch (out.type) {
					case F32: false;
					default: true;
				}))
					throw new InternalError('IR float constant ${out.id} must produce F32 or F64');
			case ConstString(out, _):
				expect(out, Bytes);
			case StaticDataAddress(out, bytes):
				expect(out, I32);
				if (bytes.length == 0 || (bytes.length & 3) != 0)
					throw new InternalError("IR static data must contain complete 32-bit words");
				for (byte in bytes)
					if (byte < 0 || byte > 255)
						throw new InternalError("IR static data contains a value outside the byte range");
			case PointerOffset(out, pointer, byteOffset):
				require(values, pointer);
				require(values, byteOffset);
				expect(pointer, RawPtr);
				expect(byteOffset, I32);
				expect(out, RawPtr);
			case MemoryLoad(_, pointer, size, _):
				require(values, pointer);
				expect(pointer, RawPtr);
				if (size != 1 && size != 2 && size != 4 && size != 8)
					throw new InternalError('Unsupported IR memory load size $size');
			case MemoryStore(pointer, value, size):
				require(values, pointer);
				require(values, value);
				expect(pointer, RawPtr);
				if (size != 1 && size != 2 && size != 4 && size != 8)
					throw new InternalError('Unsupported IR memory store size $size');
			case ConstBool(out, _):
				expect(out, Bool);
			case ConstNull(out):
				switch out.type {
					case Obj(name) if (StringTools.startsWith(name, IrInlineEnumLayout.VALUE_PREFIX)):
						var declaration = enums.get(name.substr(IrInlineEnumLayout.VALUE_PREFIX.length));
						if (declaration != null && declaration.inlineStorage == name)
							throw new InternalError("IR inline enum null must use a tag-zero packet");
					default:
				}
				if (!isReference(out.type) && !(switch out.type {
					case EnumTag(_): true;
					default: false;
				}))
					throw new InternalError('IR null constant must produce a reference value');
			case TypeValue(out, _):
				expect(out, TypeRef);
			case ToDyn(out, value):
				require(values, value);
				// Boxing a primitive may keep it on record as a nullable of its own type.
				if ((switch (out.type) {
					case Dyn: false;
					default: true;
				}) && !(nullableOf(out.type) != null && sameType(nullableOf(out.type), value.type)))
					throw new InternalError('IR dynamic conversion must produce Dyn or the nullable of its input');
			case IntToFloat(out, value):
				require(values, value);
				if ((switch (value.type) {
					case I32: false;
					default: true;
				}) || (switch (out.type) {
					case F64: false;
					default: true;
				}))
					throw new InternalError("IR Int-to-Float conversion requires I32 input and F64 output");
			case IntToInt64(out, value):
				require(values, value);
				if ((switch (value.type) {
					case I32: false;
					default: true;
				}) || (switch (out.type) {
					case I64: false;
					default: true;
				}))
					throw new InternalError("IR Int-to-Int64 conversion requires I32 input and I64 output");
			case Int64ToInt(out, value):
				require(values, value);
				if (!sameType(value.type, I64) || !sameType(out.type, I32))
					throw new InternalError("IR Int64-to-Int conversion requires I64 input and I32 output");
			case Int64ToFloat(out, value):
				require(values, value);
				if (!sameType(value.type, I64) || !sameType(out.type, F64))
					throw new InternalError("IR Int64-to-Float conversion requires I64 input and F64 output");
			case FloatToInt(out, value):
				require(values, value);
				if ((switch (value.type) {
					case F64: false;
					default: true;
				}) || (switch (out.type) {
					case I32: false;
					default: true;
				}))
					throw new InternalError("IR Float-to-Int conversion requires F64 input and I32 output");
			case FloatToFloat(out, value):
				require(values, value);
				if (!(((switch (value.type) {
					case F64: true;
					default: false;
				}) && (switch (out.type) {
					case F32: true;
					default: false;
				})) || ((switch (value.type) {
					case F32: true;
					default: false;
				}) && (switch (out.type) {
					case F64: true;
					default: false;
				}))))
					throw new InternalError("IR Float-to-Float conversion requires F64/F32 or F32/F64 types");
			case SafeCast(_, value):
				require(values, value);
				if (!IrTypeTools.isDynamic(value.type))
					throw new InternalError('IR safe cast source must be Dyn or a nullable primitive');
			case BeginTry(_, _, _):
			case EndTry(_, _):
			case Catch(out):
				if ((switch (out.type) {
					case Dyn: false;
					default: true;
				}))
					throw new InternalError('IR catch value must be Dyn');
			case GlobalGet(out, name):
				if (!globals.exists(name))
					throw new InternalError('Unknown IR static field "$name"');
				var type = globals.get(name);
				if (!sameType(out.type, type))
					throw new InternalError('Mismatched IR static field "$name" (declared=${Std.string(type)}, actual=${Std.string(out.type)})');
			case GlobalSet(name, value):
				if (!globals.exists(name))
					throw new InternalError('Unknown IR static field "$name"');
				var type = globals.get(name);
				if (!sameType(value.type, type))
					throw new InternalError('Mismatched IR static field "$name" (declared=${Std.string(type)}, actual=${Std.string(value.type)})');
				require(values, value);
			case Add(out, a, b), Sub(out, a, b), Mul(out, a, b), Div(out, a, b):
				if (!sameType(out.type, a.type)
					|| !sameType(a.type, b.type)
					|| (!sameType(a.type, I32) && !sameType(a.type, I64) && !sameType(a.type, F32)
					&& !sameType(a.type, F64)))
					throw new InternalError("IR arithmetic requires matching numeric values");
				require(values, a);
				require(values, b);
			case Mod(out, a, b):
				if (!sameType(out.type, a.type) || !sameType(a.type, b.type) || ((switch (a.type) {
					case I32: false;
					default: true;
				}) && (switch (a.type) {
					case I64: false;
					default: true;
				})))
					throw new InternalError("IR modulo requires matching integer values");
				require(values, a);
				require(values, b);
			case BitAnd(out, a, b), BitXor(out, a, b), BitOr(out, a, b):
				if (!sameType(out.type, a.type) || !sameType(a.type, b.type) || ((switch (a.type) {
					case I32: false;
					default: true;
				}) && (switch (a.type) {
					case I64: false;
					default: true;
				})))
					throw new InternalError("IR bitwise operation requires matching integer values");
				require(values, a);
				require(values, b);
			case ShiftLeft(out, a, b), ShiftRight(out, a, b), UnsignedShiftRight(out, a, b):
				if (!sameType(out.type, a.type) || ((switch (a.type) {
					case I32: false;
					default: true;
				}) && (switch (a.type) {
					case I64: false;
					default: true;
				})) || (switch (b.type) {
					case I32: false;
					default: true;
				}))
					throw new InternalError("IR shift requires an Int or Int64 value and an Int count");
				require(values, a);
				require(values, b);
			case Less(out, a, b), LessEqual(out, a, b):
				expect(out, Bool);
				if (!sameType(a.type, b.type) || ((switch (a.type) {
					case I32: false;
					default: true;
				}) && (switch (a.type) {
					case I64: false;
					default: true;
				}) && (switch (a.type) {
					case F32: false;
					default: true;
				}) && (switch (a.type) {
					case F64: false;
					default: true;
				})))
					throw new InternalError('IR ordered comparison requires matching numeric values');
				require(values, a);
				require(values, b);
			case Equal(out, a, b):
				expect(out, Bool);
				require(values, a);
				require(values, b);
				if (!sameType(a.type, b.type)
					|| (!sameType(a.type, I32) && !sameType(a.type, I64) && !sameType(a.type, F32)
					&& !sameType(a.type, F64) && !sameType(a.type, Bool)
					&& !isReference(a.type) && !(switch a.type {
						case EnumTag(_): true;
						default: false;
					})))
						throw new InternalError('IR equality requires matching primitive or reference values');
			case Intrinsic(out, operation, args):
				if (args.length != 1)
					throw new InternalError("IR enum Dynamic intrinsic requires one argument");
				require(values, args[0]);
				switch operation {
					case EnumDynamicBox(type):
						switch type {
							case Enum(_):
							default: throw new InternalError("IR enum Dynamic box requires an enum type");
						}
						if (!sameType(args[0].type, type)
							|| !sameType(out.type, Dyn))
							throw new InternalError("Invalid IR enum Dynamic box signature");
					case EnumDynamicView(type):
						switch type {
							case Enum(_):
							default: throw new InternalError("IR enum Dynamic view requires an enum type");
						}
						if (!sameType(args[0].type, Array(Dyn))
							|| !sameType(out.type, Array(Dyn)))
							throw new InternalError("Invalid IR enum Dynamic view signature");
					case EnumTagBox(type):
						switch type {
							case EnumTag(_):
							default: throw new InternalError("IR enum tag box requires a tag type");
						}
						if (!sameType(args[0].type, type)
							|| !sameType(out.type, Dyn)) throw new InternalError("Invalid IR enum tag box signature");
					case EnumTagUnbox(type):
						switch type {
							case EnumTag(_):
							default: throw new InternalError("IR enum tag unbox requires a tag type");
						}
						if (!sameType(args[0].type, Dyn)
							|| !sameType(out.type, type))
							throw new InternalError("Invalid IR enum tag unbox signature");
					case InlineEnumBox(type):
						var storage = inlineEnumStorage(type, enums);
						if (!sameType(args[0].type, storage)
							|| !sameType(out.type, Dyn))
							throw new InternalError("Invalid IR inline enum box signature");
					case InlineEnumUnbox(type):
						var storage = inlineEnumStorage(type, enums);
						if (!sameType(args[0].type, Dyn)
							|| !sameType(out.type, storage))
							throw new InternalError("Invalid IR inline enum unbox signature");
				}
			case Call(_, _, _), CNativeCall(_, _, _):
				// A call names its target with a symbol and a C native with its name; both are verified by name.
				var out:IrValue, name:String, args:Array<IrValue>;
				switch instruction {
					case Call(callOut, target, callArgs): out = callOut;
						name = target.name;
						args = callArgs;
					case CNativeCall(callOut, nativeName, callArgs): out = callOut;
						name = nativeName;
						args = callArgs;
					default: throw new InternalError("Unreachable");
				}
				if (name == IrArrayFactory.NAME) {
					switch instruction {
						case CNativeCall(_, _, _): throw new InternalError("Array factory is not a C native");
						default:
					}
					if (args.length != 1 || !sameType(args[0].type, I32) || !(switch out.type {
						case Array(_): true;
						default: false;
					}))
						throw new InternalError("Invalid typed array factory signature");
					require(values, args[0]);
					return;
				}
				if (IrScalarWordBits.matches(name)) {
					switch instruction {
						case CNativeCall(_, _, _): throw new InternalError("Scalar word transport is not a C native");
						default:
					}
					if (args.length != 1 || !IrScalarWordBits.valid(name, args[0].type, out.type))
						throw new InternalError("Invalid scalar word transport signature");
					require(values, args[0]);
					return;
				}
				if (name == IrValueLaneReference.PACK || name == IrValueLaneReference.UNPACK) {
					switch instruction {
						case CNativeCall(_, _, _): throw new InternalError("A lane reference cast is not a C native");
						default:
					}
					if (args.length != 1)
						throw new InternalError('Wrong lane reference cast arity');
					require(values, args[0]);
					if (name == IrValueLaneReference.PACK ? !IrValueLaneReference.isCarrier(out.type)
						|| !IrValueLaneReference.canCarry(args[0].type) : !IrValueLaneReference.isCarrier(args[0].type)
						|| !IrValueLaneReference.canCarry(out.type))
						throw new InternalError('Invalid lane reference cast');
					return;
				}
				if (name == IrReferenceIdentity.NAME) {
					switch instruction {
						case CNativeCall(_, _, _): throw new InternalError("Reference identity is not a C native");
						default:
					}
					if (args.length != 2 || (switch out.type {
						case Bool: false;
						default: true;
					}))
						throw new InternalError("Invalid reference identity signature");
					for (arg in args) {
						require(values, arg);
						var valid = switch arg.type {
							case Obj(name): var object = objects.get(name);
								object != null && !object.isValue;
							// Managed references retain identity at erased boundaries; the operation never creates a box.
							case Bytes, ManagedBytes, Virtual(_), Dyn, Array(_), Iterator(_): true;
							case Nullable(inner): isIdentityReference(inner, objects);
							default: false;
						};
						if (!valid)
							throw new InternalError('Reference identity requires class or interface references, got ${Std.string(arg.type)}');
					}
					return;
				}
				if (name == IrReceiverCheck.NAME) {
					switch instruction {
						case CNativeCall(_, _, _): throw new InternalError("A receiver check is not a C native");
						default:
					}
					if (args.length != 1 || (switch (out.type) {
						case Void: false;
						default: true;
					}) || (!isReference(args[0].type) && !(switch args[0].type {
						case EnumTag(_): true;
						default: false;
					})))
						throw new InternalError("Invalid receiver check");
					require(values, args[0]);
					return;
				}
				if (name == IrHlScalarRef.ADDRESS || name == IrHlScalarRef.LOAD || name == IrHlScalarRef.STORE) {
					switch instruction {
						case CNativeCall(_, _,
							_): throw new InternalError("A scalar reference intrinsic is not a C native");
						default:
					}
					var expected = name == IrHlScalarRef.STORE ? 2 : 1;
					if (args.length != expected)
						throw new InternalError('Wrong scalar reference intrinsic arity for $name');
					for (arg in args)
						require(values, arg);
					var element = IrHlScalarRef.element(name == IrHlScalarRef.ADDRESS ? out.type : args[0].type);
					if (element == null
						|| (switch (element) {
							case Void: true;
							default: false;
						})
							|| IrHlScalarRef.element(element) != null
							|| !sameType(name == IrHlScalarRef.ADDRESS ? args[0].type : name == IrHlScalarRef.LOAD
							? out.type : args[1].type, element)
							|| (name == IrHlScalarRef.STORE && (switch (out.type) {
						case Void: false;
						default: true;
					})))
						throw new InternalError('Invalid scalar reference intrinsic type for $name');
					return;
				}
				if (name == IrHlScalarRef.FRAME_BYTES) {
					if (args.length != 1 || !sameType(args[0].type, I32) || !sameType(out.type, RawPtr))
						throw new InternalError("Invalid frame bytes intrinsic");
					require(values, args[0]);
					return;
				}
				if (name == IrHlScalarRef.RESULT_AREA || name == IrHlScalarRef.AREA_STORE
					|| name == IrHlScalarRef.AREA_LOAD) {
					switch instruction {
						case CNativeCall(_, _,
							_): throw new InternalError("A result area intrinsic is not a C native");
						default:
					}
					for (arg in args)
						require(values, arg);
					var expected = name == IrHlScalarRef.RESULT_AREA ? 1 : name == IrHlScalarRef.AREA_STORE ? 3 : 2;
					if (args.length != expected)
						throw new InternalError('Wrong result area intrinsic arity for $name');
					var valid = sameType(args[name == IrHlScalarRef.RESULT_AREA ? 0 : 1].type, I32)
						&& (name == IrHlScalarRef.RESULT_AREA
						? IrHlScalarRef.isArea(out.type) : IrHlScalarRef.isArea(args[0].type))
						&& (name != IrHlScalarRef.AREA_STORE || sameType(out.type, Void))
						&& (name != IrHlScalarRef.AREA_LOAD || !sameType(out.type, Void));
					if (!valid)
						throw new InternalError('Invalid result area intrinsic type for $name');
					return;
				}
				var signature = signatures.get(name);
				if (signature == null)
					throw new InternalError('Unknown IR call "$name"');
				if (args.length != signature.arguments.length)
					throw new InternalError('Wrong IR argument count for "$name"');
				for (i in 0...args.length) {
					require(values, args[i]);
					if (!compatible(args[i].type, signature.arguments[i], objects, interfaces))
						throw new InternalError('Wrong IR argument type for "$name" at argument $i: got ${args[i].type}, expected ${signature.arguments[i]}');
				}
				if (!sameType(out.type, signature.result) && !trustedNativeResult(name, out.type, signature.result))
					throw new InternalError('Wrong IR result type for "$name"');
			case StaticClosure(out, name):
				var signature = signatures.get(name.name);
				if (signature == null)
					throw new InternalError('Unknown IR closure target "$name"');
				if (!sameType(out.type, Function(signature.arguments, signature.result)))
					throw new InternalError('Wrong IR closure type for "$name"');
			case InstanceClosure(out, name, receiver):
				var signature = signatures.get(name.name);
				if (signature == null)
					throw new InternalError('Unknown or receiver-less IR closure target "$name"');
				if (signature.arguments.length == 0)
					throw new InternalError('Unknown or receiver-less IR closure target "$name"');
				require(values, receiver);
				if (!compatible(receiver.type, signature.arguments[0], objects, interfaces))
					throw new InternalError('Wrong IR instance closure receiver type');
				var closureType:IrType = Function(signature.arguments.slice(1), signature.result);
				if (!sameType(out.type, closureType))
					throw new InternalError('Wrong IR instance closure type for "$name"');
			case CallClosure(out, closure, args) if (sameType(closure.type, Dyn)):
				// A call through a Dynamic value: the arguments and the result are Dynamic too.
				require(values, closure);
				for (argument in args) {
					require(values, argument);
					if (!IrTypeTools.compatible(Dyn, argument.type))
						throw new InternalError('IR dynamic closure call argument must be Dynamic');
				}
				if (!sameType(out.type, Dyn))
					throw new InternalError('IR dynamic closure call must produce a Dynamic value');
			case CallClosure(out, closure, args):
				require(values, closure);
				var functionType = switch closure.type {
					case Function(arguments, result): {arguments: arguments, result: result};
					default: throw new InternalError('IR closure value ${closure.id} is not callable');
				};
				if (args.length != functionType.arguments.length)
					throw new InternalError('Wrong IR closure argument count');
				for (i in 0...args.length) {
					require(values, args[i]);
					if (!sameType(args[i].type, functionType.arguments[i]))
						throw new InternalError('Wrong IR closure argument type');
				}
				if (!sameType(out.type, functionType.result))
					throw new InternalError('Wrong IR closure result type');
			case Upcast(out, value):
				require(values, value);
				switch out.type {
					case Obj(_) if (compatible(value.type, out.type, objects, interfaces)
						&& !sameType(value.type, out.type)):
					default: throw new InternalError('IR upcast from ${value.type} to ${out.type} is not to a base class');
				}
			case ClassId(out, value):
				require(values, value);
				if (!sameType(out.type, I32))
					throw new InternalError('IR class id must be an I32, not ${out.type}');
				switch value.type {
					case Obj(_), Virtual(_):
					default: throw new InternalError('IR class id of ${value.type} is not of an object or an interface value');
				}
			case ToVirtual(out, value):
				require(values, value);
				switch out.type {
					case Virtual(_):
					default: throw new InternalError('IR virtual conversion must produce a virtual value');
				}
			case MethodCall(out, object, methodName, args, _):
				var signature = methodSignature(object.type, methodName, signatures, objects, interfaces);
				if (signature == null || signature.arguments.length != args.length + 1)
					throw new InternalError('Unknown or mismatched IR method "$methodName"');
				if (!compatible(object.type, signature.arguments[0], objects, interfaces))
					throw new InternalError('Wrong IR method receiver type for "$methodName": got ${object.type}, expected ${signature.arguments[0]}');
				for (i in 0...args.length) {
					require(values, args[i]);
					if (!compatible(args[i].type, signature.arguments[i + 1], objects, interfaces))
						throw new InternalError('Wrong IR method argument type for "$methodName" at argument ${i + 1}: got ${args[i].type}, expected ${signature.arguments[i + 1]}');
				}
				if (!sameType(out.type, signature.result))
					throw new InternalError('Wrong IR method result type for "$methodName": got ${out.type}, expected ${signature.result}');
			case NewObject(out, typeName):
				var object:IrObject = objects.get(typeName);
				if (object == null || !isObjectType(out.type, typeName))
					throw new InternalError('Unknown or mismatched IR object "$typeName"');
				if (object.isValue)
					throw new InternalError('IR object allocation cannot initialize value "$typeName"');
			case ValueInit(out):
				var typeName = compiler.ir.model.IrTypeTools.valueObjectName(out.type);
				var object = objects.get(typeName);
				if (object == null || !object.isValue || !isObjectType(out.type, typeName))
					throw new InternalError('Unknown or mismatched IR value "$typeName"');
			case FieldGet(out, object, fieldName):
				if (fieldName == IrReceiverCheck.CHECK_FIELD) {
					requireObject(object, values, objects);
					expect(out, I32);
				} else {
					var objectType = requireObject(object, values, objects),
						field = findField(objectType, fieldName, objects);
					if (field == null || !sameType(out.type, field.type))
						throw new InternalError('Unknown or mismatched IR field "${objectType.name}.$fieldName": output=${out.type}, declared=${field == null ? "missing" : Std.string(field.type)}');
				}
			case FieldSet(object, fieldName, value):
				var objectType = requireObject(object, values, objects),
					field = findField(objectType, fieldName, objects);
				if (field == null)
					throw new InternalError('Unknown IR field "${objectType.name}.$fieldName"');
				if (!sameType(field.type, value.type))
					throw new InternalError('Mismatched IR field "${objectType.name}.$fieldName": got ${value.type}, expected ${field.type}');
				require(values, value);
			case ArrayGet(out, array, index):
				require(values, array);
				require(values, index);
				expect(index, I32);
				switch array.type {
					case Array(element):
						if (!sameType(out.type, element))
							throw new InternalError('IR array read has the wrong element type');
					default: throw new InternalError('IR array read requires an Array value');
				}
			case ArraySet(array, index, value):
				require(values, array);
				require(values, index);
				require(values, value);
				expect(index, I32);
				switch array.type {
					case Array(element):
						if (!sameType(value.type, element))
							throw new InternalError('IR array write has the wrong element type');
					default: throw new InternalError('IR array write requires an Array value');
				}
			case ArraySize(out, array):
				require(values, array);
				switch array.type {
					case Array(_):
					default: throw new InternalError('IR array size requires an Array value');
				}
				expect(out, I32);
			case IteratorNew(out, array):
				require(values, array);
				switch array.type {
					case Array(element): expect(out, Iterator(element));
					default: throw new InternalError('IR iterator creation requires an Array value');
				}
			case IteratorHasNext(out, iterator):
				require(values, iterator);
				switch iterator.type {
					case Iterator(_):
					default: throw new InternalError('IR hasNext requires an Iterator value');
				}
				expect(out, Bool);
			case IteratorNext(out, iterator):
				require(values, iterator);
				switch iterator.type {
					case Iterator(element): expect(out, element);
					default: throw new InternalError('IR next requires an Iterator value');
				}
				if ((switch (out.type) {
					case Void: true;
					default: false;
				}))
					throw new InternalError('IR iterator next cannot produce Void');
			case MakeEnum(out, typeName, constructor, arguments):
				if (!isEnumType(out.type, typeName, enums))
					throw new InternalError('Unknown or mismatched IR enum "$typeName"');
				var enumDecl = enums.get(typeName);
				if (enumDecl == null)
					throw new InternalError('Invalid IR enum constructor "$typeName"');
				if (constructor < 0 || constructor >= enumDecl.cases.length)
					throw new InternalError('Invalid IR enum constructor "$typeName"');
				var constructorDecl = enumDecl.cases[constructor];
				if (constructorDecl.params.length != arguments.length)
					throw new InternalError('Invalid IR enum constructor "$typeName"');
				for (i in 0...arguments.length) {
					require(values, arguments[i]);
					if (!sameType(arguments[i].type, constructorDecl.params[i]))
						throw new InternalError('Wrong IR enum payload type for "$typeName"');
				}
			case EnumIndex(out, value):
				expect(out, I32);
				require(values, value);
				switch value.type {
					case Enum(_), EnumTag(_):
					default: throw new InternalError('IR enum index requires an enum value');
				}
			case EnumField(out, value, constructor, field):
				require(values, value);
				var typeName = switch value.type {
					case Enum(name): name;
					default: throw new InternalError('IR enum field requires an enum value');
				};
				var enumDecl = enums.get(typeName);
				if (enumDecl == null)
					throw new InternalError('Invalid IR enum field constructor');
				if (constructor < 0 || constructor >= enumDecl.cases.length)
					throw new InternalError('Invalid IR enum field constructor');
				var constructorDecl = enumDecl.cases[constructor];
				if (field < 0 || field >= constructorDecl.params.length
					|| !sameType(out.type, constructorDecl.params[field]))
					throw new InternalError('Invalid IR enum field');
		}

	static function requireObject(value:IrValue, values:IrVerifyValues, objects:IrVerifyTable<IrObject>):IrObject {
		require(values, value);
		return switch value.type {
			case Obj(name):
				var object = objects.get(name);
				if (object == null)
					throw new InternalError('Unknown IR object "$name"');
				object;
			default: throw new InternalError('IR value ${value.id} is not an object');
		};
	}

	static function isObjectType(type:IrType, name:String):Bool
		return switch type {
			case Obj(value): value == name;
			default: false;
		};

	static function inlineEnumStorage(type:IrType, enums:IrVerifyTable<IrEnum>):IrType {
		var name = switch type {
			case Enum(name): name;
			default: throw new InternalError("IR inline enum intrinsic requires a nominal enum type");
		};
		var declaration = enums.get(name);
		if (declaration == null || declaration.inlineStorage == null)
			throw new InternalError("IR inline enum intrinsic requires declared inline storage");
		return Obj(declaration.inlineStorage);
	}

	static function isEnumType(type:IrType, name:String, enums:IrVerifyTable<IrEnum>):Bool
		return switch type {
			case Enum(value): value == name && enums.exists(name);
			case EnumTag(value): value == name && enums.exists(name);
			default: false;
		};

	static function findField(object:IrObject, name:String, objects:IrVerifyTable<IrObject>):Null<IrObjectField> {
		for (field in object.fields)
			if (field.name == name)
				return field;
		var baseName = object.base;
		if (baseName != null && objects.exists(baseName)) {
			var base = objects.get(baseName);
			if (base != null)
				return findField(base, name, objects);
		}
		return null;
	}

	/** The signature of the topmost declaration of `name` at or above `objectName`: the physical signature of its slot. */
	static function slotSignature(objects:Map<String, IrObject>, objectName:String, name:String,
			signature:String->Null<IrSignature>):Null<IrSignature> {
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

	static function findMethodFunction(object:IrObject, name:String, objects:IrVerifyTable<IrObject>):Null<String> {
		for (method in object.methods)
			if (method.name == name)
				return method.functionName.name;
		var baseName = object.base;
		if (baseName == null || !objects.exists(baseName))
			return null;
		var base = objects.get(baseName);
		return base == null ? null : findMethodFunction(base, name, objects);
	}

	static function methodSignature(type:IrType, name:String,
			signatures:IrVerifyTable<{arguments:Array<IrType>, result:IrType, kind:IrFunctionKind}>,
			objects:IrVerifyTable<IrObject>,
			interfaces:IrVerifyTable<IrInterface>):Null<{
				arguments:Array<IrType>,
				result:IrType,
				kind:IrFunctionKind
			}> {
		return switch type {
			case Obj(_):
				var object = requireObjectType(type, objects),
					functionName = findMethodFunction(object, name, objects);
				if (functionName == null || !signatures.exists(functionName)) null;
				else signatures.get(functionName);
			case Virtual(interfaceName):
				var interfaceDecl = interfaces.get(interfaceName);
				if (interfaceDecl == null) null;
				else {
					var method = findInterfaceMethod(interfaceDecl, name, interfaces);
					if (method == null)
						null;
					else {
						var arguments:Array<IrType> = [Virtual(interfaceName)];
						arguments = arguments.concat(method.arguments);
						{
							arguments:arguments, result:method.result, kind:Ordinary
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

	static function requireObjectType(type:IrType, objects:IrVerifyTable<IrObject>):IrObject {
		return switch type {
			case Obj(name):
				var object = objects.get(name);
				if (object == null)
					throw new InternalError('Unknown IR object "$name"');
				object;
			default: throw new InternalError("IR method receiver is not an object");
		};
	}

	static function addSignature(map:Map<String, IrSignature>, name:String, arguments:Array<IrType>,
			result:IrType):Void {
		if (map.exists(name))
			throw new InternalError('Duplicate IR function "$name"');
		map.set(name, {arguments: arguments, result: result, kind: Ordinary});
	}

	/** The signature of `fn` as a check reads it. */
	public static function signatureOf(fn:IrFunction):IrSignature
		return {arguments: [for (argument in fn.arguments) argument.type], result: fn.result, kind: fn.kind};

	/**
	 * What `prepare` reads of a function besides its signature, as the flags of the verification stage's summary of it
	 * (`IrVerifyStage.summarize`), so that a build reads only the functions that have one: a closure cast, a scalar function
	 * (`IrScalarArguments.PREFIX`), a function whose kind `prepare` checks against the lanes, and a provider, which may be an inline
	 * enum's escape helper.
	 */
	public static inline final CLOSURE_CAST = 1;

	public static inline final SCALAR_FUNCTION = 2;
	public static inline final LANE_CHECKED = 4;
	public static inline final PROVIDER = 8;

	public static function functionFlags(fn:IrFunction):Int {
		var flags = StringTools.startsWith(fn.name, IrScalarArguments.PREFIX) ? SCALAR_FUNCTION : 0;
		return flags | switch fn.kind {
			case ClosureCast(_): CLOSURE_CAST;
			case EnumTagAdapter(_, _), ValueArraySlot(_, _, _): LANE_CHECKED;
			case Provider(_, _): PROVIDER;
			default: 0;
		};
	}

	/** The one table of value types and definition sites, cleared and reused by every function (`IrVerifyValues`). */
	static final scratchValues = new IrVerifyValues();

	/** How sparse a function's value ids may be: ids below this many per value named, plus the slack, after passes drop values. */
	static inline final SPARSE_VALUE_FACTOR = 8;

	static inline final SPARSE_VALUE_SLACK = 1024;

	static function require(values:IrVerifyValues, value:IrValue):Void {
		if (!values.exists(value.id))
			throw new InternalError('IR value ${value.id} is used before definition');
		if (!sameType(values.get(value.id), value.type))
			throw new InternalError('IR value ${value.id} disagrees with its definition type');
	}

	static function expect(value:IrValue, type:IrType):Void {
		if (!sameType(value.type, type))
			throw new InternalError('IR value ${value.id} has the wrong type');
	}

	/** Whether two types are the same type, by `IrTypeIdentity.same`, the one structural type equality. */
	public static inline function sameType(left:IrType, right:IrType):Bool
		return compiler.ir.model.IrTypeIdentity.same(left, right);

	static function isReference(type:IrType):Bool
		return switch type {
			case Bytes, RawPtr, ManagedBytes, Dyn, Nullable(_), Obj(_), Enum(_), Abstract(_), Virtual(_), Array(_),
				Iterator(_), Function(_, _): true;
			default: false;
		};

	static function isIdentityReference(type:IrType, objects:IrVerifyTable<IrObject>):Bool
		return switch type {
			case Obj(name): var object = objects.get(name);
				object != null && !object.isValue;
			case Bytes, ManagedBytes, Virtual(_), Dyn, Array(_), Iterator(_): true;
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

	static function trustedNativeResult(name:String, actual:IrType, expected:IrType):Bool
		return (StringTools.startsWith(name, "__array_")
			&& StringTools.endsWith(name, "_ref")
			|| StringTools.startsWith(name, "__map_")
			&& (name.indexOf("_ref_values") >= 0 || name.indexOf("_ref_handles") >= 0 || name.indexOf("_ref_get") >= 0))
			&& abiCompatible(actual, expected);

	public static function compatibleType(actual:IrType, expected:IrType, objects:Map<String, IrObject>,
			interfaces:Map<String, IrInterface>):Bool
		return compatible(actual, expected,
			new IrVerifyTable<IrObject>(IrVerifyProgram.OBJECTS, (key:String) -> objects.get(key),
			(key:String) -> objects.exists(key)),
			new IrVerifyTable<IrInterface>(IrVerifyProgram.INTERFACES, (key:String) -> interfaces.get(key),
			(key:String) -> interfaces.exists(key)));

	static function compatible(actual:IrType, expected:IrType, objects:IrVerifyTable<IrObject>,
			interfaces:IrVerifyTable<IrInterface>):Bool {
		if (sameType(actual, expected))
			return true;
		if (abiCompatible(actual, expected))
			return true;
		return switch actual {
			case Obj(actualName): switch expected {
					case Obj(_):
						var object = objects.get(actualName);
						if (object == null) false;
						else {
							var base = object.base;
							base != null && compatible(Obj(base), expected, objects, interfaces);
						}
					case Dyn: true;
					default: false;
				};
			case Virtual(actualName): switch expected {
					case Virtual(expectedName): interfaceExtends(actualName, expectedName, interfaces);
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
			case Bytes, RawPtr, Function(_, _), Nullable(_): switch expected {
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
class IrVerifyValues {
	var types:Array<Null<IrType>> = [];
	var names:Array<String> = [];
	var blocks:Array<Int> = [];
	var positions:Array<Int> = [];
	var defined:Array<Int> = [];
	var count = 0;

	public function new() {}

	public function reset():Void {
		for (index in 0...count)
			types[defined[index]] = null;
		count = 0;
	}

	public inline function exists(id:Int):Bool
		return id >= 0 && id < types.length && types[id] != null;

	public inline function get(id:Int):IrType
		return types[id];

	public inline function nameOf(id:Int):String
		return names[id];

	public inline function blockOf(id:Int):Int
		return blocks[id];

	public inline function positionOf(id:Int):Int
		return positions[id];

	public function define(value:IrValue, block:Int, position:Int):Void {
		var id = value.id;
		if (id < 0)
			throw new InternalError('Invalid IR value id $id');
		if (exists(id))
			throw new InternalError('Duplicate IR value $id');
		while (types.length <= id) {
			types.push(null);
			names.push(null);
			blocks.push(0);
			positions.push(0);
		}
		types[id] = value.type;
		names[id] = value.name;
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
@:nullSafety(Strict)
class IrValueArrayLanes {
	final valueObjects:Map<String, Bool>;
	final valueEnums:Map<String, Bool>;
	final ordinaryRefNatives:Map<String, Bool> = [];

	/** By type id: 1 when a lane array, 0 when not, unset when not yet seen. */
	final lanes:Array<Int> = [];

	public function new(program:IrProgram) {
		valueObjects = [for (object in program.objects) if (object.isValue) object.name => true];
		valueEnums =
			[for (declaration in program.enums) if (declaration.inlineStorage != null) declaration.name => true];
		for (native in program.natives)
			if (ordinaryRef(native.symbol))
				ordinaryRefNatives.set(native.name, true);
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
						if (ordinaryRef(name) || ordinaryRefNatives.exists(name))
							for (index in 0...body.operandCount(row))
								if (laneArray(body, body.operand(row, index)))
									found = true;
						found;
					default: false;
				};
				if (invalid)
					throw new InternalError('IR verification failed for ${fn.name}: ordinary array operation on inline value lanes');
				row = body.nextRow(row);
			}
		}
	}

	function laneArray(body:IrBody, value:IrValueId):Bool {
		var id = body.valueTypeId(value),
			known = id < lanes.length ? lanes[id] : -1;
		if (known < 0) {
			known = switch body.valueType(value) {
				case Array(Obj(name)) | Array(Nullable(Obj(name))): valueObjects.exists(name) ? 1 : 0;
				case Array(Enum(name)) | Array(Nullable(Enum(name))): valueEnums.exists(name) ? 1 : 0;
				case Array(EnumTag(_)): 1;
				default: 0;
			};
			while (lanes.length <= id)
				lanes.push(-1);
			lanes[id] = known;
		}
		return known == 1;
	}

	static function ordinaryRef(name:String):Bool
		return StringTools.startsWith(name, "__array_") && StringTools.endsWith(name, "_ref");

	static function sorted(keys:Iterator<String>):String {
		var names = [for (name in keys) name];
		names.sort(Reflect.compare);
		return names.join(",");
	}
}

/** The check of each function `IrVerifier.inlineEnumChecks` gives, which reads what `context` spells besides the function. */
class IrInlineEnumChecks {
	public final context:String;
	public final check:IrFunction->Void;

	public function new(context:String, @:escaping check:IrFunction->Void) {
		this.context = context;
		this.check = check;
	}
}

/**
 * What the check of each function reads of the program (`IrVerifier.prepare`): its tables, each a kind of fact (`SIGNATURES` to
 * `CLOSURE_CASTS`), and the inline enum check, whose context is one fact (`INLINE_ENUMS`). A check reads a table only through
 * `get` and `exists`, recorded as reads of the session's facts when a reader is given (`IrVerifyStage`).
 */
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

	final checkBodies:Bool;

	public final inlineEnums:Null<IrInlineEnumChecks>;

	/** The program's functions by name, whose signatures `signatures` reads. */
	final functions:compiler.ir.pipeline.IrFunctionIndex;

	final signatures:IrVerifyTable<{arguments:Array<IrType>, result:IrType, kind:IrFunctionKind}>;
	final objects:IrVerifyTable<IrObject>;
	final interfaces:IrVerifyTable<IrInterface>;
	final enums:IrVerifyTable<IrEnum>;
	final globals:IrVerifyTable<IrType>;
	final scalarFunctions:IrVerifyTable<Bool>;
	final carrierSlots:IrVerifyTable<Bool>;
	final physicalValues:IrVerifyTable<Bool>;
	final closureCasts:IrVerifyTable<String>;

	/** Whether the enum named has tag storage, read through `enums` so that a function's check depends on that enum's entry. */
	final isTag:String->Bool;

	public function new(checkBodies:Bool, inlineEnums:Null<IrInlineEnumChecks>,
			functions:compiler.ir.pipeline.IrFunctionIndex,
			signatures:IrVerifyTable<{arguments:Array<IrType>, result:IrType, kind:IrFunctionKind}>,
			objects:IrVerifyTable<IrObject>, interfaces:IrVerifyTable<IrInterface>, enums:IrVerifyTable<IrEnum>,
			globals:IrVerifyTable<IrType>, scalarFunctions:IrVerifyTable<Bool>, carrierSlots:IrVerifyTable<Bool>,
			physicalValues:IrVerifyTable<Bool>, closureCasts:IrVerifyTable<String>) {
		this.checkBodies = checkBodies;
		this.inlineEnums = inlineEnums;
		this.functions = functions;
		this.signatures = signatures;
		this.objects = objects;
		this.interfaces = interfaces;
		this.enums = enums;
		this.globals = globals;
		this.scalarFunctions = scalarFunctions;
		this.carrierSlots = carrierSlots;
		this.physicalValues = physicalValues;
		this.closureCasts = closureCasts;
		isTag = name -> {
			var declaration = enums.get(name);
			declaration != null && IrEnumTagStorage.eligible(declaration);
		};
	}

	/** Records the tables' reads in `reader` from here on (`IrVerifyTable.get`). */
	public function readThrough(reader:compiler.ir.reuse.IrFactReader):Void {
		signatures.reader = reader;
		objects.reader = reader;
		interfaces.reader = reader;
		enums.reader = reader;
		globals.reader = reader;
		scalarFunctions.reader = reader;
		carrierSlots.reader = reader;
		physicalValues.reader = reader;
		closureCasts.reader = reader;
	}

	/**
	 * The function whose name's number is `key` (`IrSymbol.functionKey`), whose signature a read of the name in `SIGNATURES` gets;
	 * null for a native or no declaration.
	 */
	public function functionAt(key:Int):Null<IrFunction>
		return functions.at(key);

	/** What a read of `key` in the table of `kind` gets, or the inline enum check's context. */
	public function answer(kind:Int, key:String):Dynamic {
		var enumChecks = inlineEnums;
		return switch kind {
			case SIGNATURES: signatures.answer(key);
			case OBJECTS: objects.answer(key);
			case INTERFACES: interfaces.answer(key);
			case ENUMS: enums.answer(key);
			case GLOBALS: globals.answer(key);
			case SCALAR_FUNCTIONS: scalarFunctions.answer(key);
			case CARRIER_SLOTS: carrierSlots.answer(key);
			case PHYSICAL_VALUES: physicalValues.answer(key);
			case CLOSURE_CASTS: closureCasts.answer(key);
			case _: enumChecks == null ? null : enumChecks.context;
		};
	}

	/** Checks `fn` against the program. */
	public function verify(fn:IrFunction):Void {
		try {
			IrEnumTagStorage.verifyFunction(fn, isTag);
			IrVerifier.verifyFunction(fn, signatures, objects, interfaces, enums, globals, scalarFunctions,
				carrierSlots,
				physicalValues, closureCasts);
			if (checkBodies) {
				var difference = IrBody.roundTripDifference(fn);
				if (difference != null)
					throw new InternalError('IR body round trip: $difference');
			}
			// The verification read the decoding of a function that is a body: only the body stays.
			if (fn.body != null)
				fn.releaseDecoded();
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
	final read:String->Null<V>;
	final has:String->Bool;
	final kind:Int;

	public var reader:Null<compiler.ir.reuse.IrFactReader> = null;

	public function new(kind:Int, @:escaping read:String->Null<V>, @:escaping has:String->Bool) {
		this.kind = kind;
		this.read = read;
		this.has = has;
	}

	public function get(key:String):Null<V> {
		var recording = reader;
		if (recording != null)
			recording.read(kind, key);
		return read(key);
	}

	public function exists(key:String):Bool {
		var recording = reader;
		if (recording != null)
			recording.read(kind, key);
		return read(key) != null || has(key);
	}

	/** What a read of `key` gets, as the fact's answer. */
	public function answer(key:String):Dynamic
		return read(key);
}
