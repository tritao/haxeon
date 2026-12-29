package compiler.ffi.hxi;

import std.text.StringBuilder;
import compiler.core.InternalError;
import compiler.ffi.hxi.HxiAbi.HxiAbiValue;
import compiler.ffi.hxi.HxiAbi.HxiIntegerSign;
import compiler.ffi.hxi.HxiModel.HxiDeclaration;
import compiler.ffi.hxi.HxiModel.HxiInterface;
import compiler.ffi.hxi.HxiModel.HxiOwnership;
import compiler.ffi.hxi.HxiModel.HxiParameter;
import compiler.ffi.hxi.HxiModel.HxiType;
import compiler.ffi.hxi.HxiNativeSignature.HxiFunctionAbi;
import compiler.ir.Ir.IrCNative;
import compiler.ir.Ir.IrCNativeArgumentMode;
import compiler.ir.Ir.IrType;

/** Generates C-ABI IR natives (`IrCNative`), ABI descriptors, and low-level HXI type projections. */
class HxiCNativeEmitter {
	public static function cNatives(model:HxiInterface, ?omitted:Map<String, Bool>,
			?visibleDeclarations:Map<String, HxiDeclaration>, ?providedAbi:HxiAbi,
			?profile:HxiProjectionProfile):Array<IrCNative> {
		var library = model.library;
		if (library == null)
			return [];
		var nativeLibrary:String = library;
		if (profile == null)
			profile = HxiProjectionProfile.empty();
		var functionModule = profile.functionModule == null ? model.name : profile.functionModule,
			nativeModule = profile.packageName == null ? functionModule : profile.packageName + "." + functionModule;
		var result:Array<IrCNative> = [],
			declarations:Map<String, HxiDeclaration> = [],
			directed:Map<String, Bool> = [],
			functionParameters:Map<String, Array<HxiParameter>> = [],
			functionResultTypes:Map<String, HxiType> = [],
			aggregateDescriptors:Map<String, String> = [];
		if (visibleDeclarations != null)
			for (name => declaration in visibleDeclarations)
				declarations.set(name, declaration);
		for (declaration in model.declarations)
			switch declaration {
				case Opaque(name, _) | Alias(name, _, _) | Handle(name, _, _, _) | Structure(name, _,
					_) | Enumeration(name, _, _, _, _) | Callback(name, _, _, _, _):
					declarations.set(name, declaration);
				case Function(name, parameters, result, _, _, _, _, _):
					directed.set(name,
						HxiWrapperEmitter.hasOutput(parameters) || structureName(result, declarations) != null);
					functionParameters.set(name, parameters);
					functionResultTypes.set(name, result);
				case _:
			}
		for (declaration in model.declarations)
			switch declaration {
				case Function(name, _, resultType, _, _, _, _,
					_) if (structureName(resultType, declarations) != null):
					directed.set(name, true);
				case _:
			}
		var abi = providedAbi == null ? HxiAbi.forInterface(model, declarations) : providedAbi;
		for (fn in abi.functions())
			switch fn.result {
				case CallbackValue(_, _, _, _):
					directed.set(fn.name, true);
				case _:
			}
		for (fn in abi.functions())
			if (abi.isEnumValue(fn.result))
				directed.set(fn.name, true);
		for (fn in abi.functions())
			switch fn.semantics.result {
				case OwnedHandle(_, _) | NativeSpan(_, _):
					directed.set(fn.name, true);
				case _:
			}
		for (fn in abi.functions()) {
			if (HxiNameValidator.isOmitted(omitted, fn.name))
				continue;
			var arguments:Array<IrType> = [],
				argumentModes:Array<IrCNativeArgumentMode> = [],
				codes:Array<String> = [],
				parameters = functionParameters.get(fn.name),
				abiArguments = fn.arguments;
			if (parameters == null)
				continue;
			var supported = parameters.length == fn.arguments.length;
			var outputBufferSizes:Map<String, Bool> = [];
			for (parameter in parameters)
				switch parameter.direction {
					case OutBuffer(sizeName):
						outputBufferSizes.set(sizeName, true);
					case _:
				}
			// A callback called through its entry function and its `user_data` cross as the entry's pointer and the id.
			var entryPair = HxiCallbackEmitter.entryCallbackPair(parameters, abiArguments, abi, declarations, profile);
			for (index in 0...fn.arguments.length) {
				var argument = fn.arguments[index];
				if (entryPair != null && (index == entryPair.callback || index == entryPair.userData)) {
					arguments.push(IrType.RawPtr);
					argumentModes.push(Value);
					codes.push(abiDescriptor(argument, declarations, abi, aggregateDescriptors));
					continue;
				}
				var value = project(argument, false);
				if (value == null) {
					supported = false;
					break;
				}
				var nativeAbstract = switch argument {
					case CallbackValue(_, _, _, _): "native_callback";
					case _: value.nativePointer ? "native_pointer" : null;
				};
				arguments.push(irType(value.code, false, nativeAbstract));
				var mode = switch fn.semantics.parameters[index].kind {
					case InputValue(_):
						switch abiArguments[index] {
							case AggregateValue(_, size, alignment):
								FixedValue(size, alignment, pointerFreeValue(parameters[index].type, declarations, []));
							case PointerValue(_, _, _, structure) if (structure != null):
								// C may write through a non-const record pointer; backends that copy the record copy it back.
								var layout = abi.layout(Named(structure)),
									pointerFree = pointerFreeOutput(parameters[index].type, declarations);
								layout == null ? Value : isConstPointer(parameters[index].type)
									? FixedInput(layout.size, layout.align,
									pointerFree) : FixedInputOutput(layout.size, layout.align, pointerFree);
							case _: Value;
						}
					case InputArray(_, _): Value;
					case InputBytes(lengthName):
						var lengthIndex = parameterIndex(parameters, lengthName);
						isConstPointer(parameters[index].type)
							? BytesInput(lengthIndex) : BytesInputOutput(lengthIndex);
					case OutputBuffer(lengthName): BytesOutput(parameterIndex(parameters, lengthName));
					case OutputArray(_, _) | OutputStringArray(_): Output;
					case OutputValue(_) | OutputHandle(_, _, _):
						var info = HxiWrapperEmitter.outputInfo(parameters[index], abi, profile);
						(info.structure || info.opaquePointer) ? FixedOutput(info.size,
							info.alignment,
							info.opaquePointer || pointerFreeOutput(parameters[index].type, declarations)) : Output;
					case InOutValue(_) if (outputBufferSizes.exists(parameters[index].name)): BytesSize;
					case InOutValue(_):
						var info = HxiWrapperEmitter.outputInfo(parameters[index], abi, profile);
						(info.structure || info.opaquePointer) ? FixedInputOutput(info.size,
							info.alignment, info.opaquePointer
							|| pointerFreeOutput(parameters[index].type, declarations)) : InputOutput;
					case RetainedCallback(_): Value;
				};
				argumentModes.push(mode);
				codes.push(abiDescriptor(argument, declarations, abi, aggregateDescriptors));
			}
			var abiResult = fn.result,
				returnValue = project(abiResult, true),
				fixedResult:Null<compiler.ir.Ir.IrCNativeFixedLayout> = switch abiResult {
					case AggregateValue(_, size, alignment):
						var resultType = functionResultTypes.get(fn.name);
						if (resultType == null)
							throw new InternalError('Missing result type for "${fn.name}"');
						{
							size: size,
							alignment: alignment,
							pointerFree: pointerFreeValue(resultType, declarations, [])
						};
					case _: null;
				};
			var resultContract:{
				managedBytes:Bool,
				length:Null<String>,
				ownership:String,
				release:Null<String>
			} = switch fn.semantics.result {
				case ManagedBytes(length, _, pointerOwnership, _): {
					managedBytes: true,
					length: length,
					ownership: pointerOwnershipName(pointerOwnership),
					release: ownershipRelease(pointerOwnership)
				};
				case OwnedPointer(_, release): {
					managedBytes: false,
					length: null,
					ownership: "owned",
					release: release
				};
				case BorrowedPointer(_) | BorrowedHandle(_) | NativeSpan(_, _): {
					managedBytes: false,
					length: null,
					ownership: "borrowed",
					release: null
				};
				case PlainValue(CallbackValue(_, _, _, _)): {
					managedBytes: false,
					length: null,
					ownership: "borrowed",
					release: null
				};
				case OwnedHandle(_, _) | PlainValue(_): {
					managedBytes: false,
					length: null,
					ownership: "unspecified",
					release: null
				};
			};
			if (supported && returnValue != null)
				result.push({
					name: nativeModule + "."
						+ (entryPair != null ? "__hxi_native_" + fn.name : directed.get(fn.name) == true
						? "__hxi_raw_" + fn.name : HxiNameValidator.projectedFunctionName(fn.name, profile)),
					library: nativeLibrary,
					symbol: fn.symbol,
					signature: callSignature(codes.join(",") + ">" + abiDescriptor(fn.result, declarations, abi,
						aggregateDescriptors), fn.callConvention),
					arguments: arguments,
					argumentModes: argumentModes,
					result: (resultContract.managedBytes
						|| fixedResult != null) ? ManagedBytes : fn.semantics.result.match(NativeSpan(_, _))
						? IrType.RawPtr : irType(returnValue.code, true),
					pointerOwnership: resultContract.ownership,
					pointerRelease: resultContract.release,
					pointerLength: resultContract.length,
					pointerNullable: returnValue.nullable,
					pointerSize: Std.int(abi.pointerBits / 8),
					fixedResult: fixedResult,
					blocking: fn.blocking
				});
			var frame = supported && returnValue != null && entryPair == null
				? HxiWrapperEmitter.frameOutputs(parameters, abi, profile) : [];
			if (frame.length > 0 && returnValue != null) {
				// The HashLink variant: the frame outputs cross as pointers into the caller's frame (decision 9).
				var frameArguments = arguments.copy(), frameModes = argumentModes.copy();
				for (index in frame) {
					frameArguments[index] = IrType.RawPtr;
					frameModes[index] = Value;
				}
				result.push({
					name: nativeModule + ".__hxi_frame_" + fn.name,
					library: nativeLibrary,
					symbol: fn.symbol,
					signature: callSignature(codes.join(",") + ">" + abiDescriptor(fn.result, declarations, abi,
						aggregateDescriptors), fn.callConvention),
					arguments: frameArguments,
					argumentModes: frameModes,
					result: (resultContract.managedBytes
						|| fixedResult != null) ? ManagedBytes : fn.semantics.result.match(NativeSpan(_, _))
						? IrType.RawPtr : irType(returnValue.code, true),
					pointerOwnership: resultContract.ownership,
					pointerRelease: resultContract.release,
					pointerLength: resultContract.length,
					pointerNullable: returnValue.nullable,
					pointerSize: Std.int(abi.pointerBits / 8),
					fixedResult: fixedResult,
					blocking: fn.blocking
				});
			}
			var spanInputs = supported && returnValue != null ? HxiWrapperEmitter.spanCompanionInputs(fn.semantics)
				: null;
			if (spanInputs != null && returnValue != null)
				result.push({
					name: nativeModule + ".__hxi_span_" + fn.name,
					library: nativeLibrary,
					symbol: fn.symbol,
					signature: callSignature(codes.join(",") + ">" + abiDescriptor(fn.result, declarations, abi,
						aggregateDescriptors), fn.callConvention),
					arguments: [
						for (index in 0...arguments.length)
							spanInputs.exists(index) ? IrType.RawPtr : arguments[index]
					],
					argumentModes: [
						for (index in 0...argumentModes.length)
							spanInputs.exists(index) ? Value : argumentModes[index]
					],
					result: irType(returnValue.code, true),
					pointerOwnership: "unspecified",
					pointerRelease: null,
					pointerLength: null,
					pointerNullable: false,
					pointerSize: Std.int(abi.pointerBits / 8),
					fixedResult: null,
					blocking: fn.blocking
				});
		}
		return result;
	}

	/** Returns the runtime signature descriptor used by dynamic native calls. */
	public static function nativeSignature(model:HxiInterface, functionAbi:HxiFunctionAbi):String {
		var declarations:Map<String, HxiDeclaration> = [];
		for (declaration in model.declarations)
			declarations.set(HxiNameValidator.declarationName(declaration), declaration);
		var abi = HxiAbi.forInterface(model),
			aggregateDescriptors:Map<String, String> = [],
			arguments = [
				for (argument in functionAbi.arguments)
					abiDescriptor(argument, declarations, abi, aggregateDescriptors)
			],
			result = abiDescriptor(functionAbi.result, declarations, abi, aggregateDescriptors);
		return callSignature(arguments.join(",") + ">" + result, functionAbi.callConvention);
	}

	/** The binding of a C function's extern: its library, symbol and signature, and `@:nonBlocking` unless it is `blocking`. */
	public static function emitCNative(output:StringBuilder, library:String, symbol:String, signature:String,
			blocking:Bool):Void {
		output.append('@:cNative("${HxiNameValidator.escape(library)}", "${HxiNameValidator.escape(symbol)}", "$signature")\n');
		if (!blocking)
			output.append('@:nonBlocking\n');
	}

	public static function project(value:HxiAbiValue, allowVoid:Bool, ?profile:HxiProjectionProfile):Null<{
		haxeType:String,
		code:Int,
		nativePointer:Bool,
		nullable:Bool
	}>
		return switch value {
			case VoidValue: allowVoid ? {
				haxeType: "Void",
				code: 0,
				nativePointer: false,
				nullable: false
			} : null;
			case IntegerValue(64, sign): {
				haxeType: "Int64",
				code: sign == Unsigned ? 8 : 7,
				nativePointer: false,
				nullable: false
			};
			case IntegerValue(bits, sign) if (bits <= 32):
				var unsigned = sign == Unsigned || sign == PlainChar;
				{haxeType: "Int",
					nativePointer: false,
					nullable: false,
					code: switch bits {
						case 8: unsigned ? 2 : 1;
						case 16: unsigned ? 4 : 3;
						default: unsigned ? 6 : 5;
					}
				};
			case EnumerationValue(name, bits, sign) if (bits <= 32 || bits == 64):
				var unsigned = sign == Unsigned || sign == PlainChar;
				{haxeType: HxiNameValidator.projectedTypeReferenceName(HxiNameValidator.enumTypeName(name, profile),
					profile),
					nativePointer: false,
					nullable: false,
					code: switch bits {
						case 8: unsigned ? 2 : 1;
						case 16: unsigned ? 4 : 3;
						case 64: sign == Unsigned ? 8 : 7;
						default: unsigned ? 6 : 5;
					}
				};
			case CallbackValue(name, _, _, nullable): {
				haxeType: HxiNameValidator.projectedTypeReferenceName(nullable
					? 'Null<${HxiNameValidator.projectedTypeName(name, profile)}Callback>'
					: HxiNameValidator.projectedTypeName(name, profile) + "Callback", profile),
				code: 11,
				nativePointer: true,
				nullable: false
			};
			case AggregateValue(name, _, _): {
				haxeType: HxiNameValidator.projectedTypeReferenceName(HxiNameValidator.projectedTypeName(name, profile),
					profile),
				code: 12,
				nativePointer: false,
				nullable: false
			};
			case HandleValue(name): {
				haxeType: HxiNameValidator.projectedTypeReferenceName(HxiNameValidator.projectedTypeName(name, profile),
					profile),
				code: 6,
				nativePointer: false,
				nullable: false
			};
			case Boolean32Value: {
				haxeType: "Bool",
				code: 15,
				nativePointer: false,
				nullable: false
			};
			case Utf8Value(nullable): {
				haxeType: nullable ? "Null<String>" : "String",
				code: 13,
				nativePointer: false,
				nullable: nullable
			};
			case FloatValue(32): {
				haxeType: "Float",
				code: 9,
				nativePointer: false,
				nullable: false
			};
			case FloatValue(64): {
				haxeType: "Float",
				code: 10,
				nativePointer: false,
				nullable: false
			};
			case PointerValue(_, nullable, opaquePointee, structure): {
				haxeType: opaquePointee != null ? HxiNameValidator.projectedTypeReferenceName(nullable
					? 'Null<${HxiNameValidator.projectedTypeName(opaquePointee, profile)}>'
					: HxiNameValidator.projectedTypeName(opaquePointee, profile),
					profile) : structure != null ? HxiNameValidator.projectedTypeReferenceName(nullable
					? 'Null<${HxiNameValidator.projectedTypeName(structure, profile)}>'
					: HxiNameValidator.projectedTypeName(structure, profile),
					profile) : (nullable ? "Null<std.bytes.Bytes>" : "std.bytes.Bytes"),
				code: 11,
				nativePointer: opaquePointee != null,
				nullable: nullable
			};
			case _: null;
		};

	public static function pointerOwnershipName(value:HxiOwnership):String
		return switch value {
			case Unspecified: "unspecified";
			case Borrowed: "borrowed";
			case Owned(_): "owned";
		};

	public static function ownershipRelease(value:HxiOwnership):Null<String>
		return switch value {
			case Owned(release): release;
			case Borrowed | Unspecified: null;
		};

	public static function pointerFreeOutput(type:compiler.ffi.hxi.HxiModel.HxiType,
			declarations:Map<String, HxiDeclaration>):Bool {
		var pointee = switch type {
			case Pointer(value) | Nullable(Pointer(value)): value;
			case _: return false;
		};
		return pointerFreeValue(pointee, declarations, []);
	}

	public static function pointerFreeValue(type:compiler.ffi.hxi.HxiModel.HxiType,
			declarations:Map<String, HxiDeclaration>, visiting:Map<String, Bool>):Bool {
		return switch type {
			case Const(element) | Nullable(element): pointerFreeValue(element, declarations, visiting);
			case Array(element, _): pointerFreeValue(element, declarations, visiting);
			case Pointer(_): false;
			case Primitive(name): name != "utf8" && name != "void" && name != "c_void";
			case Named(name):
				if (visiting.exists(name)) false;
				else {
					visiting.set(name, true);
					var result = switch declarations.get(name) {
						case Alias(_, target, _): pointerFreeValue(target, declarations, visiting);
						case Structure(_, fields, _): {
							var result = true;
							for (field in fields)
								if (!pointerFreeValue(field.type, declarations, visiting))
									result = false;
							result;
						}
						case Handle(_, _, _, _) | Enumeration(_, _, _, _, _): true;
						case _: false;
					};
					visiting.remove(name);
					result;
				}
		};
	}

	public static function callSignature(signature:String, convention:String):String
		return convention == "cdecl" ? signature : signature + "@" + convention;

	static function parameterIndex(parameters:Array<HxiParameter>, name:String):Int {
		for (index in 0...parameters.length)
			if (parameters[index].name == name)
				return index;
		throw new InternalError('Unknown HXI argument length parameter "$name"');
	}

	static function isConstPointer(type:compiler.ffi.hxi.HxiModel.HxiType):Bool
		return switch type {
			case Pointer(Const(_)): true;
			case Const(element) | Nullable(element): isConstPointer(element);
			case _: false;
		};

	public static function abiDescriptor(value:HxiAbiValue, declarations:Map<String, HxiDeclaration>, abi:HxiAbi,
			aggregateDescriptors:Null<Map<String, String>> = null):String
		return switch value {
			case AggregateValue(name, size, align): aggregateDescriptor(name, size, align, declarations, abi,
				aggregateDescriptors);
			case VoidValue: "0";
			case IntegerValue(64, sign) | EnumerationValue(_, 64, sign): sign == Unsigned ? "8" : "7";
			case IntegerValue(bits, sign) | EnumerationValue(_, bits, sign): Std.string(switch bits {
					case 8: sign == Signed ? 1 : 2;
					case 16: sign == Signed ? 3 : 4;
					case _: sign == Signed ? 5 : 6;
				});
			case HandleValue(_): "6";
			case Boolean32Value: "6";
			case FloatValue(32): "9";
			case FloatValue(64): "10";
			case FloatValue(bits): throw new InternalError('Unsupported $bits-bit floating-point ABI value');
			case PointerValue(_, _, _, _) | CallbackValue(_, _, _, _): "11";
			case Utf8Value(nullable): nullable ? "14" : "13";
			case _: throw new InternalError("Unsupported HXI ABI value");
		};

	public static function aggregateDescriptor(name:String, size:Int, align:Int,
			declarations:Map<String, HxiDeclaration>, abi:HxiAbi,
			aggregateDescriptors:Null<Map<String, String>>):String {
		var cached = aggregateDescriptors == null ? null : aggregateDescriptors.get(name);
		if (cached != null)
			return cached;
		var descriptor = switch declarations.get(name) {
			case Structure(_, fields, _):
				var offsets = abi.structLayout(name).offsets, cursor = 0, naturalAlign = 1, elements:Array<String> = [];
				for (index in 0...fields.length) {
					var field = fields[index],
						layout = abiLayout(field.type, declarations, abi),
						offset = offsets[index];
					appendPadding(elements, offset - cursor);
					elements = elements.concat(fieldDescriptors(field.type, declarations, abi, aggregateDescriptors));
					cursor = offset + layout.size;
					naturalAlign = Std.int(Math.max(naturalAlign, layout.align));
				}
				appendPadding(elements, size - cursor);
				if (cursor > size || naturalAlign != align || ((cursor + naturalAlign - 1) & -naturalAlign) != size)
					throw new InternalError('HXI structure "$name" cannot be passed by value because its layout is incompatible with the declared alignment');
				if (elements.length == 0)
					throw new InternalError('HXI structure "$name" cannot be passed by value because it has no ABI elements');
				'{$size;$align;${elements.join(",")}}';
			case _: throw new InternalError('Missing HXI structure "$name"');
		};
		if (aggregateDescriptors != null)
			aggregateDescriptors.set(name, descriptor);
		return descriptor;
	}

	static function appendPadding(elements:Array<String>, length:Int):Void {
		if (length < 0)
			return;
		for (_ in 0...length)
			elements.push("2");
	}

	static function abiLayout(type:compiler.ffi.hxi.HxiModel.HxiType, declarations:Map<String, HxiDeclaration>,
			abi:HxiAbi):{
				size:Int,
				align:Int
			} {
		var layout = abi.layout(type);
		if (layout == null)
			throw new InternalError('HXI type $type has no fixed ABI layout');
		return {size: layout.size, align: layout.align};
	}

	static function fieldDescriptors(type:compiler.ffi.hxi.HxiModel.HxiType, declarations:Map<String, HxiDeclaration>,
			abi:HxiAbi,
			aggregateDescriptors:Null<Map<String, String>> = null):Array<String>
		return switch type {
			case Const(element): fieldDescriptors(element, declarations, abi, aggregateDescriptors);
			case Array(element, length): [
				for (_ in 0...length)
					for (entry in fieldDescriptors(element, declarations, abi, aggregateDescriptors))
					entry
			];
			case Named(name):
				switch declarations.get(name) {
					case Alias(_, target, _): fieldDescriptors(target, declarations, abi, aggregateDescriptors);
					case Structure(_, _,
						_): [abiDescriptor(abi.classify(type), declarations, abi, aggregateDescriptors)];
					case _: [abiDescriptor(abi.classify(type), declarations, abi, aggregateDescriptors)];
				}
			case _: [abiDescriptor(abi.classify(type), declarations, abi, aggregateDescriptors)];
		};

	public static function structAccess(code:Int):Null<String>
		return switch code {
			case 1: "I8";
			case 2: "U8";
			case 3: "I16";
			case 4: "U16";
			case 5 | 6: "I32";
			case 15: "I32";
			case 7 | 8: "I64";
			case 9: "F32";
			case 10: "F64";
			case _: null;
		};

	public static function structSize(code:Int):Int
		return switch code {
			case 1 | 2: 1;
			case 3 | 4: 2;
			case 5 | 6 | 9 | 15: 4;
			case 7 | 8 | 10: 8;
			case _: 0;
		};

	public static function structAccessHaxeType(access:String):String
		return switch access {
			case "I64": "Int64";
			case "F32" | "F64": "Float";
			case _: "Int";
		};

	/**
		`value` as a literal of a 64-bit value: decimal, which reads as an `Int64` beyond the `Int` range and widens to one
		within it, except the least value, whose magnitude no decimal literal reaches.
	 **/
	public static function int64Literal(value:haxe.Int64):String
		return haxe.Int64.compare(value, haxe.Int64.make(0x80000000, 0)) == 0
			? "0x8000000000000000" : haxe.Int64.toStr(value);

	public static function int64PartAsInt(value:haxe.Int64):String {
		if (haxe.Int64.compare(value, haxe.Int64.parseString("2147483647")) > 0)
			value = haxe.Int64.sub(value, haxe.Int64.parseString("4294967296"));
		return haxe.Int64.toStr(value);
	}

	/**
		Exact union of consecutive declared codes; gaps remain rejected. `wide` codes are 64-bit, tested against an `Int64`; the
		others are the `Int` their low 32 bits make.
	 **/
	public static function nativeEnumCodeGuard(values:Array<String>, wide:Bool):String {
		var codes:Array<haxe.Int64> = [], seen:Map<String, Bool> = [];
		for (value in values) {
			var parsed = haxe.Int64.parseString(value),
				code = wide ? parsed : haxe.Int64.ofInt(haxe.Int64.toInt(parsed)),
				key = haxe.Int64.toStr(code);
			if (!seen.exists(key)) {
				seen.set(key, true);
				codes.push(code);
			}
		}
		codes.sort(haxe.Int64.compare);
		var greatest = wide ? haxe.Int64.make(0x7FFFFFFF, 0xFFFFFFFF) : haxe.Int64.ofInt(0x7FFFFFFF),
			one = haxe.Int64.ofInt(1);
		function literal(code:haxe.Int64):String
			return wide ? int64Literal(code) : haxe.Int64.toStr(code);
		var ranges:Array<String> = [], index = 0;
		while (index < codes.length) {
			var first = codes[index++], last = first;
			while (index < codes.length && haxe.Int64.compare(last, greatest) != 0
				&& haxe.Int64.compare(codes[index], haxe.Int64.add(last, one)) == 0)
				last = codes[index++];
			ranges.push(haxe.Int64.compare(first, last) == 0 ? 'value == ${literal(first)}'
				: '(value >= ${literal(first)} && value <= ${literal(last)})');
		}
		return ranges.length == 0 ? "false" : ranges.join(" || ");
	}

	public static function nativeEnumDecoder(value:HxiAbiValue, abi:HxiAbi,
			profile:Null<HxiProjectionProfile>):Null<String>
		return switch value {
			case EnumerationValue(_, _, _) if (!abi.isFlagsValue(value)):
				var projected = project(value, false, profile);
				if (projected == null) throw new InternalError("Missing native enum decoder type");
				var qualified = projected.haxeType.splitOnceLast("."),
					owner = qualified == null ? "" : qualified.before,
					name = qualified == null ? projected.haxeType : qualified.after,
					module = qualified == null
						? (profile == null ? null : profile.typeModule != null
						? profile.typeModule : profile.functionModule)
						: compiler.core.QualifiedName.last(owner);
				if (module == null) module = abi.interfaceName;
				if (module == null) throw new InternalError("Missing native enum owning module");
				(owner.isEmpty() ? "" : owner + ".") + HxiNameValidator.upperFirst(module) + "EnumDecoders.decode"
					+ name;
			default: null;
		};

	/**
		The native integer `raw` as the type `value` projects to: flags masked to their declared bits, a closed enum checked by
		its decoder, a plain integer itself.
	 **/
	public static function nativeIntegerRead(value:HxiAbiValue, raw:String, abi:HxiAbi,
			profile:Null<HxiProjectionProfile>):String {
		var mask = nativeFlagsMask(value, abi);
		if (mask != null) {
			var projected = project(value, false, profile);
			if (projected == null)
				throw new InternalError("Missing native flags projection");
			return nativeFlagsRead(projected.haxeType, raw, mask);
		}
		var decoder = nativeEnumDecoder(value, abi, profile);
		return decoder == null ? raw : '$decoder($raw)';
	}

	/** Native reads discard bits outside the imported schema; source fromRaw stays strict. */
	public static function nativeFlagsRead(type:String, value:String, mask:String):String
		return '$type.fromRaw(($value) & $mask)';

	public static function nativeFlagsMask(value:HxiAbiValue, abi:HxiAbi):Null<String> {
		if (!abi.isFlagsValue(value))
			return null;
		return switch value {
			case EnumerationValue(name, bits, _):
				var mask = abi.flagsMask(name);
				bits <= 32 ? int64PartAsInt(mask) : int64Literal(mask);
			default: throw new InternalError("Native flags ABI disappeared");
		};
	}

	public static function isHandleAbi(value:HxiAbiValue):Bool
		return switch value {
			case HandleValue(_): true;
			case _: false;
		};

	public static function arrayType(type:compiler.ffi.hxi.HxiModel.HxiType,
			declarations:Map<String, HxiDeclaration>):Null<{
				element:compiler.ffi.hxi.HxiModel.HxiType,
				length:Int
			}>
		return switch type {
			case Const(element): arrayType(element, declarations);
			case Array(element, length): {element: element, length: length};
			case Named(name):
				switch declarations.get(name) {
					case Alias(_, target, _): arrayType(target, declarations);
					case _: null;
				}
			case _: null;
		};

	public static function isConstFieldType(type:HxiType, declarations:Map<String, HxiDeclaration>):Bool
		return switch type {
			case Const(_): true;
			case Named(name):
				switch declarations.get(name) {
					case Alias(_, target, _): isConstFieldType(target, declarations);
					case _: false;
				}
			case _: false;
		};

	/** The struct a by-value type names, through constness and aliases. */
	public static function structureName(type:compiler.ffi.hxi.HxiModel.HxiType,
			declarations:Map<String, HxiDeclaration>):Null<String>
		return switch type {
			case Const(element): structureName(element, declarations);
			case Named(name):
				switch declarations.get(name) {
					case Alias(_, target, _): structureName(target, declarations);
					case Structure(_, _, _): name;
					case _: null;
				}
			case _: null;
		};

	public static function structureType(type:compiler.ffi.hxi.HxiModel.HxiType,
			declarations:Map<String, HxiDeclaration>, profile:Null<HxiProjectionProfile>, abi:HxiAbi):Null<{
				name:String,
				size:Int
			}> {
		var name = structureName(type, declarations);
		return name == null ? null : {
			name: HxiNameValidator.projectedTypeReferenceName(HxiNameValidator.projectedTypeName(name, profile),
				profile),
			size: abi.structLayout(name).size
		};
	}

	public static function structurePointerType(type:compiler.ffi.hxi.HxiModel.HxiType,
			declarations:Map<String, HxiDeclaration>,
			profile:Null<HxiProjectionProfile>):Null<String>
		return switch type {
			case Nullable(element) | Const(element): structurePointerType(element, declarations, profile);
			case Pointer(element):
				var structure = structureName(element, declarations);
				structure == null
					? null : HxiNameValidator.projectedTypeReferenceName(HxiNameValidator.projectedTypeName(structure,
					profile), profile);
			case Named(name):
				switch declarations.get(name) {
					case Alias(_, target, _): structurePointerType(target, declarations, profile);
					case _: null;
				}
			case _: null;
		};

	public static function utf8ArrayPointer(type:compiler.ffi.hxi.HxiModel.HxiType):Bool
		return switch type {
			case Const(element) | Nullable(element): utf8ArrayPointer(element);
			case Pointer(element): utf8ArrayElement(element);
			case _: false;
		};

	public static inline function utf8PointerArray(type:compiler.ffi.hxi.HxiModel.HxiType):Bool
		return utf8ArrayPointer(type);

	static function utf8ArrayElement(type:compiler.ffi.hxi.HxiModel.HxiType):Bool
		return switch type {
			case Const(element): utf8ArrayElement(element);
			case Primitive("utf8"): true;
			case _: false;
		};

	static function irType(code:Int, result:Bool = false, nativeAbstract:Null<String> = null):IrType
		return switch code {
			case 0: Void;
			case 15: Bool;
			case 7 | 8: I64;
			case 9 | 10: F64;
			case 11: result ? Abstract(compiler.ir.IrTypeTools.NATIVE_POINTER) : nativeAbstract == null
				? ManagedBytes : Abstract(compiler.core.Symbol.SymbolTable.intern(nativeAbstract));
			case 12: ManagedBytes;
			case 13: Bytes;
			default: I32;
		};
}
