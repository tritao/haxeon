package compiler.ffi;

import compiler.core.InternalError;
import compiler.ffi.HxiAbi.HxiAbiValue;
import compiler.ffi.HxiAbi.HxiIntegerSign;
import compiler.ffi.HxiModel.HxiInterface;
import compiler.ffi.HxiModel.HxiDocumentation;
import compiler.ffi.HxiModel.HxiDeclaration;
import compiler.ffi.HxiModel.HxiField;
import compiler.ffi.HxiModel.HxiEnumValue;
import compiler.ir.model.Ir.IrCNative;
import compiler.ir.model.Ir.IrCNativeArgumentMode;
import compiler.ir.model.Ir.IrType;
import compiler.ffi.HxiModel.HxiOwnership;
import compiler.ffi.HxiModel.HxiHandleDisposition;
import compiler.ffi.HxiModel.HxiParameter;
import compiler.ffi.HxiModel.HxiParameterDirection;
import compiler.ffi.HxiModel.HxiType;
import compiler.ffi.HxiProjectionProfile.HxiResultErrorProjection;
import compiler.ffi.HaxeProjectionModel.ProjectedOutputStrategy;
import compiler.ffi.HaxeProjectionModel.ProjectedHandleKind;
import compiler.ffi.HaxeProjectionModel.ProjectedEnum;
import compiler.ffi.HaxeProjectionModel.ProjectedCheckedFunction;
import compiler.ffi.HxiSemantics.HxiSemanticParameterKind;
import compiler.ffi.HxiSemantics.HxiSemanticResultKind;
import compiler.ffi.HxiNativeSignature.HxiFunctionAbi;
import compiler.ffi.HxiProjectedModule;

/** An element read through a native array projection. */
private typedef ProjectedArrayElement = {
	final haxeType:String;
	final code:Int;
	final size:Int;
	final structure:Bool;
	final flagsMask:Null<String>;
	final enumDecoder:Null<String>;
}

/** An output sized by an @inout count: bytes, UTF-8 strings or typed elements. */
typedef QueriedOutput = {
	final name:String;
	final count:String;
	final initialCapacity:Int;
	final stride:Int;
	final buffer:Bool;
	final strings:Bool;
	final element:Null<ProjectedArrayElement>;
}

/** Projects bridgeable HXI functions into a synthetic, source-visible module. */
class HxiHaxeEmitter {
	public static function declarationName(declaration:HxiDeclaration):String
		return switch declaration {
			case Opaque(name, _) | Alias(name, _, _) | Handle(name, _, _, _) | Constant(name, _, _) | Structure(name, _,
				_) | Enumeration(name, _, _, _, _) | Callback(name, _, _, _, _) | Function(name, _, _, _, _, _, _,
				_): name;
		};

	static function projectedEnumValueName(value:ProjectedEnum, nativeName:String):String {
		var projected = Lambda.find(value.values, entry -> entry.nativeName == nativeName);
		return projected == null
			? throw new InternalError('Missing projected enum value "${value.nativeName}.$nativeName"')
			: projected.name;
	}

	public static function functionNameForSymbol(declarations:Array<HxiDeclaration>, symbol:String):String {
		return switch functionDeclarationForSymbol(declarations, symbol) {
			case Function(name, _, _, _, _, _, _, _): name;
			case _: throw new InternalError('Native symbol "$symbol" is not an HXI function');
		};
	}

	static function functionDeclarationForSymbol(declarations:Array<HxiDeclaration>, symbol:String):HxiDeclaration {
		for (declaration in declarations)
			switch declaration {
				case Function(name, _, _, declaredSymbol, _, _, _,
					_) if ((declaredSymbol == null ? name : declaredSymbol) == symbol):
					return declaration;
				case _:
			}
		throw new InternalError('Missing HXI function for native symbol "$symbol"');
	}

	public static function sortedKeys<T>(values:Map<String, T>):Array<String> {
		var result = [for (name in values.keys()) name];
		result.sort(Reflect.compare);
		return result;
	}

	public static function isProjectedType(declaration:HxiDeclaration):Bool
		return switch declaration {
			case Opaque(_, _) | Handle(_, _, _, _) | Structure(_, _, _) | Enumeration(_, _, _, _, _) | Callback(_,
				_, _, _, _): true;
			case _: false;
		};

	public static function isEnumeration(declaration:HxiDeclaration):Bool
		return switch declaration {
			case Enumeration(_, _, _, _, _): true;
			case _: false;
		};

	public static function isFunction(declaration:HxiDeclaration):Bool
		return switch declaration {
			case Function(_, _, _, _, _, _, _, _): true;
			case _: false;
		};

	public static function isConstant(declaration:HxiDeclaration):Bool
		return switch declaration {
			case Constant(_, _, _): true;
			case _: false;
		};

	public static function validateTypePath(path:String, entry:String, projected:String, isLocal:Bool):Void {
		var parts:Array<String> = projected == null ? [] : projected.split(".");
		if (parts.length == 0 || (isLocal && parts.length != 1))
			profileError(path, '$entry must be an unqualified type name for a declaration emitted by this interface');
		for (part in parts)
			if (!isHaxeTypeIdentifier(part))
				profileError(path, '$entry projects to invalid Haxe type name "$projected"');
	}

	/** A function named by its full path (`pack.Type.function`), as a result policy's `failure` is. */
	public static function validateFunctionPath(path:String, entry:String, projected:String):Void {
		var parts:Array<String> = projected == null ? [] : projected.split(".");
		if (parts.length < 2)
			profileError(path, '$entry must name a function by its type or module, as "pack.Type.function"');
		for (part in parts)
			if (!isHaxeIdentifier(part))
				profileError(path, '$entry names invalid Haxe function path "$projected"');
	}

	public static function validateIdentifier(path:String, entry:String, projected:String):Void
		if (!isHaxeIdentifier(projected) || isHaxeBuiltinTypeName(projected))
			profileError(path, '$entry projects to invalid Haxe identifier "$projected"');

	public static function validateEnumValueIdentifier(path:String, entry:String, projected:String):Void
		if (!isHaxeIdentifier(projected))
			profileError(path, '$entry projects to invalid Haxe identifier "$projected"');

	static function isHaxeIdentifier(value:String):Bool {
		if (value == null || value.length == 0)
			return false;
		for (index in 0...value.length) {
			var code = value.charCodeAt(index),
				letter = code >= "a".code && code <= "z".code || code >= "A".code && code <= "Z".code;
			if (index == 0) {
				if (!letter && code != "_".code)
					return false;
			} else if (!letter && (code < "0".code || code > "9".code) && code != "_".code)
				return false;
		}
		return !isHaxeKeyword(value);
	}

	static function isHaxeKeyword(value:String):Bool
		return switch value {
			case "abstract" | "break" | "case" | "cast" | "catch" | "class" | "continue" | "default" | "do" | "dynamic"
				| "else" | "enum" | "extends" | "extern" | "false" | "final" | "for" | "from" | "function" | "if"
				| "implements" | "import" | "in" | "inline" | "interface" | "macro" | "new" | "null" | "operator"
				| "overload" | "override" | "package" | "private" | "public" | "return" | "static" | "super" | "switch"
				| "this" | "throw" | "to" | "true" | "try" | "typedef" | "untyped" | "using" | "var" | "while": true;
			case _: false;
		};

	static function isHaxeBuiltinTypeName(value:String):Bool
		return switch value {
			case "Bool" | "Float" | "Int" | "String" | "Void": true;
			case _: false;
		};

	static function isHaxeTypeIdentifier(value:String):Bool
		return isHaxeIdentifier(value) && !isHaxeBuiltinTypeName(value);

	public static function addProjectedName(path:String, scope:String, projected:String, origin:String,
			names:Map<String, String>,
			allowBuiltinTypeName:Bool = false):Void {
		if (allowBuiltinTypeName)
			validateEnumValueIdentifier(path, '$scope.$origin', projected);
		else
			validateIdentifier(path, '$scope.$origin', projected);
		var previous = names.get(projected);
		if (previous != null)
			profileError(path, '$scope collision: $origin and $previous both project to "$projected"');
		names.set(projected, origin);
	}

	@:noReturn
	public static function profileError(path:String, message:String):Void
		throw new InternalError('Invalid Haxe projection profile "$path": $message');

	public static function cNatives(model:HxiInterface, ?omitted:Map<String, Bool>,
			?visibleDeclarations:Map<String, HxiDeclaration>, ?providedAbi:HxiAbi,
			?profile:HxiProjectionProfile):Array<IrCNative> {
		var library = model.library;
		if (library == null)
			return [];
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
					directed.set(name, hasOutput(parameters) || structureName(result, declarations) != null);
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
			if (isOmitted(omitted, fn.name))
				continue;
			var arguments:Array<IrType> = [],
				argumentModes:Array<IrCNativeArgumentMode> = [],
				codes:Array<String> = [],
				parameters = functionParameters.get(fn.name),
				abiArguments = fn.arguments,
				supported = parameters != null && parameters.length == fn.arguments.length;
			var outputBufferSizes:Map<String, Bool> = [];
			if (parameters != null)
				for (parameter in parameters)
					switch parameter.direction {
						case OutBuffer(sizeName):
							outputBufferSizes.set(sizeName, true);
						case _:
					}
			// A callback called through its entry function and its `user_data` cross as the entry's pointer and the id.
			var entryPair = parameters == null ? null : entryCallbackPair(parameters, abiArguments, abi, declarations,
				profile);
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
						var info = outputInfo(parameters[index], abi, profile);
						(info.structure || info.opaquePointer) ? FixedOutput(info.size,
							info.alignment,
							info.opaquePointer || pointerFreeOutput(parameters[index].type, declarations)) : Output;
					case InOutValue(_) if (outputBufferSizes.exists(parameters[index].name)): BytesSize;
					case InOutValue(_):
						var info = outputInfo(parameters[index], abi, profile);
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
				fixedResult:Null<compiler.ir.model.Ir.IrCNativeFixedLayout> = switch abiResult {
					case AggregateValue(_, size, alignment): {
						size: size,
						alignment: alignment,
						pointerFree: pointerFreeValue(functionResultTypes.get(fn.name), declarations, [])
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
						? "__hxi_raw_" + fn.name : projectedFunctionName(fn.name, profile)),
					library: library,
					symbol: fn.symbol,
					signature: callSignature(codes.join(",") + ">" + abiDescriptor(fn.result, declarations, abi,
						aggregateDescriptors), fn.callConvention),
					arguments: arguments,
					argumentModes: argumentModes,
					result: resultContract.managedBytes
						|| fixedResult != null ? ManagedBytes : fn.semantics.result.match(NativeSpan(_, _))
						? IrType.RawPtr : irType(returnValue.code, true),
					pointerOwnership: resultContract.ownership,
					pointerRelease: resultContract.release,
					pointerLength: resultContract.length,
					pointerNullable: returnValue.nullable,
					pointerSize: Std.int(abi.pointerBits / 8),
					fixedResult: fixedResult,
					blocking: fn.blocking
				});
			var frame = supported && returnValue != null && entryPair == null && parameters != null
				? frameOutputs(parameters, abi, profile) : [];
			if (frame.length > 0 && returnValue != null) {
				// The HashLink variant: the frame outputs cross as pointers into the caller's frame (decision 9).
				var frameArguments = arguments.copy(), frameModes = argumentModes.copy();
				for (index in frame) {
					frameArguments[index] = IrType.RawPtr;
					frameModes[index] = Value;
				}
				result.push({
					name: nativeModule + ".__hxi_frame_" + fn.name,
					library: library,
					symbol: fn.symbol,
					signature: callSignature(codes.join(",") + ">" + abiDescriptor(fn.result, declarations, abi,
						aggregateDescriptors), fn.callConvention),
					arguments: frameArguments,
					argumentModes: frameModes,
					result: resultContract.managedBytes
						|| fixedResult != null ? ManagedBytes : fn.semantics.result.match(NativeSpan(_, _))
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
			var spanInputs = supported && returnValue != null ? spanCompanionInputs(fn.semantics) : null;
			if (spanInputs != null && returnValue != null)
				result.push({
					name: nativeModule + ".__hxi_span_" + fn.name,
					library: library,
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

	public static function emit(plan:HaxeProjectionModel):String
		return sourceRaw(plan);

	public static function emitModules(plan:HaxeProjectionModel):Array<HxiProjectedModule> {
		var model = plan.source,
			profile = plan.profile,
			packagePrefix = profile == null || profile.packageName == null ? "" : profile.packageName + ".",
			functionModule = profile == null || profile.functionModule == null ? model.name : profile.functionModule,
			typeModule = profile == null ? null : profile.typeModule,
			constantModule = profile == null ? null : profile.constantModule,
			result:Array<HxiProjectedModule> = [];
		var splitTypes = typeModule != null && typeModule != functionModule,
			splitConstants = constantModule != null && constantModule != functionModule;
		result.push({
			path: packagePrefix + functionModule,
			source: sourceRaw(plan, splitTypes ? "functions" : "all"),
			origins: HxiSourceOrigins.forModule(plan, splitTypes ? "functions" : "all")
		});
		if (splitTypes)
			result.push({
				path: packagePrefix + typeModule,
				source: sourceRaw(plan, "types"),
				origins: HxiSourceOrigins.forModule(plan, "types")
			});
		if (splitConstants)
			result.push({
				path: packagePrefix + constantModule,
				source: sourceRaw(plan, "constants"),
				origins: HxiSourceOrigins.forModule(plan, "constants")
			});
		return result;
	}

	static function sourceRaw(plan:HaxeProjectionModel, ?moduleKind:String):String {
		var model = plan.source,
			omitted = plan.omitted,
			visibleDeclarations = plan.visibleDeclarations,
			abi = plan.abi,
			profile = plan.profile,
			functionModule = profile == null || profile.functionModule == null ? model.name : profile.functionModule;
		var library = model.library;
		if (library == null)
			return "";
		var splitTypes = profile != null
			&& profile.typeModule != null
			&& profile.functionModule != null
			&& profile.typeModule != profile.functionModule,
			splitConstants = profile != null
				&& profile.constantModule != null
				&& profile.functionModule != null
				&& profile.constantModule != profile.functionModule,
			emitFunctions = moduleKind == null || moduleKind == "all" || moduleKind == "functions",
			emitTypes = moduleKind == null || moduleKind == "all" || moduleKind == "types" || moduleKind == "functions"
				&& !splitTypes,
			emitConstants = moduleKind == null || moduleKind == "all" || moduleKind == "constants"
				|| moduleKind == "functions" && !splitConstants;
		// On Wasm, native code calls a callback through an exported entry function, named as a module-level function.
		var callbackEntryModule = (profile == null || profile.packageName == null ? "" : profile.packageName + ".")
			+ functionModule;
		var callbackErrorType = profile != null
			&& profile.callbackErrorType != null ? profile.callbackErrorType : "HxiCallbackError",
			pointerCloseHelper = '__hxi_${model.name}_native_pointer_close',
			pointerIsClosedHelper = '__hxi_${model.name}_native_pointer_is_closed',
			pointerOwnedSlotHelper = '__hxi_${model.name}_native_pointer_owned_from_slot',
			output = new StringBuf(),
			aggregateDescriptors:Map<String, String> = [];
		var structAccesses:Map<String, {type:String, setterType:String}> = [],
			declarations:Map<String, HxiDeclaration> = [],
			opaqueDeclarations:Array<HxiDeclaration> = [],
			functions:Map<String, HxiDeclaration> = [],
			constants:Array<{
				name:String,
				value:String
			}> = [],
			callbackDeclarations:Array<HxiDeclaration> = [],
			enumDeclarations:Array<HxiDeclaration> = [],
			handleDeclarations:Array<HxiDeclaration> = [],
			structureDeclarations:Array<HxiDeclaration> = [],
			functionDeclarations:Array<HxiDeclaration> = [];
		var usesNestedStructures = false,
			usesPointerFields = false,
			usesOwnedPointerSlots = false,
			usesUtf8Fields = false,
			usesUtf8StringCopies = false,
			usesBorrowedBuffers = false,
			hasCallbacks = false;
		var pointerSize = Std.int(abi.pointerBits / 8);
		if (visibleDeclarations != null)
			for (name => declaration in visibleDeclarations)
				declarations.set(name, declaration);
		for (declaration in model.declarations) {
			switch declaration {
				case Opaque(name, _):
					declarations.set(name, declaration);
					if (!isOmitted(omitted, name))
						opaqueDeclarations.push(declaration);
				case Alias(name, _, _):
					declarations.set(name, declaration);
				case Function(name, _, _, _, _, _, _, _):
					functions.set(name, declaration);
					if (!isOmitted(omitted, name))
						functionDeclarations.push(declaration);
				case Callback(name, _, _, _, _):
					declarations.set(name, declaration);
					if (!isOmitted(omitted, name)) {
						callbackDeclarations.push(declaration);
						hasCallbacks = true;
					}
				case Constant(name, value, _):
					if (!isOmitted(omitted, name))
						constants.push({name: name, value: value});
				case Enumeration(name, _, _, _, _):
					declarations.set(name, declaration);
					if (!isOmitted(omitted, name))
						enumDeclarations.push(declaration);
				case Handle(name, _, _, _):
					declarations.set(name, declaration);
					if (!isOmitted(omitted, name))
						handleDeclarations.push(declaration);
				case Structure(name, _, _):
					declarations.set(name, declaration);
					if (!isOmitted(omitted, name))
						structureDeclarations.push(declaration);
				case _:
			}
		}
		if (profile != null && profile.packageName != null)
			output.add('package ${profile.packageName};\n\n');
		output.add('// Generated semantic projection of ${model.name}. Do not edit.\n');
		for (dependency in model.dependencies) {
			var projectedDependency = profile == null ? null : profile.dependencyModules.get(dependency);
			output.add(projectedDependency == null
				? 'import $dependency;\n' : 'import $projectedDependency as $dependency;\n');
		}
		if (profile != null)
			for (dependency in sortedKeys(profile.dependencyTypeModules))
				output.add('import ${profile.dependencyTypeModules.get(dependency)};\n');
		if (emitFunctions && splitTypes)
			output.add('import ${profile.packageName}.${profile.typeModule};\n');
		if (moduleKind == "types" && splitTypes)
			output.add('import ${profile.packageName}.${profile.functionModule} as ${model.name};\n');
		if (emitFunctions && profile != null && profile.packageName != null && !splitTypes)
			output.add('class ${profile.functionModule} {}\n');
		if (moduleKind == "types" && splitTypes)
			output.add('class ${profile.typeModule} {}\n');
		if (emitConstants && constants.length != 0) {
			output.add('class ${upperFirst(model.name)}Constants {\n');
			for (constant in constants) {
				emitDocumentation(output, model, constant.name, "\t");
				output.add('\tpublic static inline final ${projectedConstantName(constant.name, profile)}:Int = ${constant.value};\n');
			}
			output.add('}\n');
		}
		if (emitFunctions)
			for (declaration in enumDeclarations)
				switch declaration {
					case Enumeration(name, representation, true, _, _):
						var value = abi.classify(Named(name)),
							projected = project(value, false, profile),
							mask = nativeFlagsMask(value, abi);
						if (projected == null || mask == null)
							throw new InternalError("Missing native flags projection");
						var layout = abi.layout(representation);
						if (layout == null)
							throw new InternalError("Missing native flags layout");
						var wide = layout.size == 8,
							rawType = wide ? "haxe.Int64" : "Int";
						output.add('/** Native boundary: discard bits not declared by this interface; fromRaw remains strict. */\n');
						output.add('@:pure inline function __hxi_flags_from_native_$name(value:$rawType):${projected.haxeType} return ${nativeFlagsRead(projected.haxeType, "value", mask, wide)};\n');
					default:
				}
		var emittedEnumDecoders = false, enumDecoderModule = functionModule;
		var typeModule = profile.typeModule;
		if (splitTypes && typeModule != null) enumDecoderModule = typeModule;
		if (emitTypes)
			for (declaration in plan.enums)
				if (!declaration.flags) {
					if (!emittedEnumDecoders) {
						output.add('class ${upperFirst(enumDecoderModule)}EnumDecoders {\n');
						emittedEnumDecoders = true;
					}
					var projected = projectedTypeReferenceName(declaration.name, profile);
					var guard = nativeEnumCodeGuard([for (value in declaration.values) value.value]);
					output.add('public static function decode${declaration.name}(value:Int):$projected {\n');
					output.add('if ($guard) return cast value;\n');
					output.add('throw "Unknown native enum ${declaration.nativeName} value"; }\n');
				}
		if (emittedEnumDecoders) output.add('}\n');
		if (emitFunctions && hasCallbacks)
			output.add('function __hxi_callback_error_from_native(value:Int):$callbackErrorType return switch value { case 0 | 1 | 2 | 3 | 4 | 5: cast value; default: throw "Unknown native callback error kind"; };\n');
		if (emitTypes && hasCallbacks)
			output.add('enum $callbackErrorType:Int { None = 0; Exception = 1; WrongThread = 2; PointerContract = 3; AggregateContract = 4; StringContract = 5; }\n');
		if (emitTypes)
			for (declaration in opaqueDeclarations)
				switch declaration {
					case Opaque(name, _):
						var projectedHandle = Lambda.find(plan.handles,
							handle -> handle.nativeName == name && handle.kind == OpaqueHandle);
						if (projectedHandle == null)
							throw new InternalError('Missing projected opaque handle "$name"');
						var projectedName = projectedHandle.name;
						emitDocumentation(output, model, name);
						output.add('abstract $projectedName(hl.Abstract<"native_pointer">) {\n');
						output.add('\tpublic inline function isClosed():Bool return ${model.name}.$pointerIsClosedHelper(cast this);\n');
						output.add('}\n');
						var ownedName = projectedHandle.ownedName;
						output.add('abstract $ownedName(hl.Abstract<"native_pointer">) {\n');
						output.add('\tpublic inline function borrow():$projectedName return cast this;\n');
						output.add('\tpublic inline function close():Bool return ${model.name}.$pointerCloseHelper(cast this);\n');
						output.add('\tpublic inline function isClosed():Bool return ${model.name}.$pointerIsClosedHelper(cast this);\n');
						output.add('}\n');
					case _:
				}
		if (emitFunctions && opaqueDeclarations.length != 0) {
			output.add('@:hlNative("haxeon_runtime", "native_pointer_close") extern function $pointerCloseHelper(pointer:hl.Abstract<"native_pointer">):Bool;\n');
			output.add('@:hlNative("haxeon_runtime", "native_pointer_is_closed") extern function $pointerIsClosedHelper(pointer:hl.Abstract<"native_pointer">):Bool;\n');
		}
		if (emitTypes)
			for (callbackDeclaration in callbackDeclarations)
				switch callbackDeclaration {
					case Callback(name, parameters, result, callConvention, _):
						var projectedCallback = Lambda.find(plan.callbacks, callback -> callback.nativeName == name);
						if (projectedCallback == null)
							throw new InternalError('Missing projected callback "$name"');
						var projectedName = projectedCallback.name;
						var argumentTypes:Array<String> = [],
							codes:Array<String> = [],
							pointerSizes:Array<String> = [],
							pointerNullable:Array<String> = [],
							supported = true;
						for (parameter in parameters) {
							var classified = abi.classify(parameter.type),
								value = callbackProject(classified, profile);
							if (value == null) {
								supported = false;
								break;
							}
							argumentTypes.push('${parameter.name}:${value.haxeType}');
							codes.push(abiDescriptor(classified, declarations, abi, aggregateDescriptors));
							switch classified {
								case PointerValue(_, nullable, _, structure):
									var structureDeclaration = structure == null ? null : declarations.get(structure),
										size = switch structureDeclaration {
											case Structure(_, _, _): abi.structLayout(structure).size;
											case _: 0;
										};
									pointerSizes.push(Std.string(size));
									pointerNullable.push(nullable ? "1" : "0");
								case Utf8Value(nullable):
									pointerSizes.push("0");
									pointerNullable.push(nullable ? "1" : "0");
								case _:
									pointerSizes.push("0");
									pointerNullable.push("0");
							}
						}
						var classifiedResult = abi.classify(result, true),
							returnValue = project(classifiedResult, true, profile);
						if (!supported || returnValue == null)
							continue;
						var signature = callSignature(codes.join(",") + ">" + abiDescriptor(classifiedResult,
							declarations, abi, aggregateDescriptors),
							callConvention);
						var nativeArguments:Array<String> = [], checks = false;
						for (parameter in parameters) {
							var classified = abi.classify(parameter.type),
								decoder = nativeEnumDecoder(classified, abi, profile);
							if (decoder == null) nativeArguments.push(parameter.name);
							else {
								checks = true;
								nativeArguments.push('$decoder(${parameter.name}.rawValue)');
							}
						}
						var registeredCallback = checks
							? '(function(${argumentTypes.join(", ")}):${returnValue.haxeType} { ${returnValue.haxeType == "Void" ? "" : "return "}callback(${nativeArguments.join(", ")}); })'
							: "callback";
						emitDocumentation(output, model, name);
						var nativeEntry = nativeCallbackEntry(projectedName, name, parameters, result, abi,
							declarations,
							profile),
							userData = userDataIndex(parameters, declarations);
						var wasmEntry = callbackEntry(projectedName, name, parameters, result, abi, declarations,
							aggregateDescriptors, profile, nativeEntry == null ? -1 : userData);
						if (nativeEntry != null) {
							// The closure does not see `user_data`, which carries its id; it captures what it needs instead.
							var closureArguments =
								[for (index in 0...argumentTypes.length) if (index != userData) argumentTypes[index]];
							output.add('typedef $projectedName = (${closureArguments.join(", ")})->${returnValue.haxeType};\n');
							emitEntryCallback(output, model.name, projectedName, name, callbackErrorType,
								callbackEntryModule,
								wasmEntry == null ? null : wasmEntry.signature);
							continue;
						}
						output.add('typedef $projectedName = (${argumentTypes.join(", ")})->${returnValue.haxeType};\n');
						output.add('abstract ${projectedName}Callback(hl.Abstract<"native_callback">) {\n');
						output.add('#if wasm\n');
						if (wasmEntry == null)
							output.add('\tpublic inline function new(callback:$projectedName) this = throw "HXI callback $name has arguments Wasm cannot pass";\n');
						else
							output.add('\tpublic inline function new(callback:$projectedName) this = haxeon.wasm.Callbacks.create("$callbackEntryModule.__hxi_callback_entry_$name", "${wasmEntry.signature}", callback);\n');
						output.add('\tpublic inline function close():Bool return haxeon.wasm.Callbacks.close(cast this);\n');
						output.add('\tpublic inline function errorKind():$callbackErrorType return ${model.name}.__hxi_callback_error_from_native(haxeon.wasm.Callbacks.errorKind(cast this));\n');
						output.add('\tpublic inline function takeError():Null<std.bytes.Bytes> return haxeon.wasm.Callbacks.takeError(cast this);\n');
						output.add('#else\n');
						output.add('\tpublic inline function new(callback:$projectedName) this = ${model.name}.__hxi_callback_create(std.bytes.Bytes.ofString("$signature"), std.bytes.Bytes.ofString("${pointerSizes.join(",")}"), std.bytes.Bytes.ofString("${pointerNullable.join(",")}"), $registeredCallback);\n');
						output.add('\tpublic inline function close():Bool return ${model.name}.__hxi_callback_close_$name(this);\n');
						output.add('\tpublic inline function errorKind():$callbackErrorType return ${model.name}.__hxi_callback_error_from_native(${model.name}.__hxi_callback_error_kind_$name(this));\n');
						output.add('\tpublic inline function takeError():Null<std.bytes.Bytes> return ${model.name}.__hxi_callback_take_error_$name(this);\n');
						output.add('#end\n');
						output.add('\tpublic static inline function fromNative(pointer:hl.Abstract<"native_pointer">):${projectedName}Callback return cast ${model.name}.__hxi_callback_from_pointer_$name(std.bytes.Bytes.ofString("$signature"), std.bytes.Bytes.ofString("${pointerSizes.join(",")}"), std.bytes.Bytes.ofString("${pointerNullable.join(",")}"), pointer);\n');
						var callbackNames = [for (parameter in parameters) parameter.name],
							invokeArguments = callbackNames.length == 0 ? "" : ", " + callbackNames.join(", ");
						if (returnValue.haxeType == "Void")
							output.add('\tpublic inline function call(${argumentTypes.join(", ")}):Void { ${model.name}.__hxi_callback_invoke_$name(this$invokeArguments); }\n');
						else if (nativeEnumDecoder(classifiedResult, abi, profile) != null)
							output.add('\tpublic inline function call(${argumentTypes.join(", ")}):${returnValue.haxeType} return ${nativeEnumDecoder(classifiedResult, abi, profile)}(cast ${model.name}.__hxi_callback_invoke_$name(this$invokeArguments));\n');
						else
							output.add('\tpublic inline function call(${argumentTypes.join(", ")}):${returnValue.haxeType} return cast ${model.name}.__hxi_callback_invoke_$name(this$invokeArguments);\n');
						output.add('}\n');
					case _:
				}
		if (emitFunctions && callbackDeclarations.length != 0) {
			output.add('#if wasm\n');
			output.add('@:hlNative("haxeon_runtime", "structFromLinear") extern function __hxi_struct_from_linear(pointer:Int, size:Int):std.bytes.Bytes;\n');
			output.add('@:hlNative("haxeon_runtime", "structToLinear") extern function __hxi_struct_to_linear(bytes:std.bytes.Bytes, pointer:Int, size:Int):Void;\n');
			output.add('@:hlNative("haxeon_runtime", "nativePointerFromAddress") extern function __hxi_native_pointer_from_address(address:Int):hl.Abstract<"native_pointer">;\n');
			for (callbackDeclaration in callbackDeclarations)
				switch callbackDeclaration {
					case Callback(name, parameters, result, _, _):
						var projectedCallback = Lambda.find(plan.callbacks, callback -> callback.nativeName == name);
						var entry = projectedCallback == null ? null : callbackEntry(projectedCallback.name, name,
							parameters, result, abi, declarations,
							aggregateDescriptors, profile, nativeCallbackEntry(projectedCallback.name, name, parameters,
							result, abi, declarations, profile) == null ? -1 : userDataIndex(parameters, declarations));
						if (entry != null)
							output.add(entry.source);
					case _:
				}
			output.add('#end\n');
		}
		if (emitFunctions) {
			var entries:Array<String> = [];
			for (callbackDeclaration in callbackDeclarations)
				switch callbackDeclaration {
					case Callback(name, parameters, result, _, _):
						var projectedCallback = Lambda.find(plan.callbacks, callback -> callback.nativeName == name);
						if (projectedCallback == null)
							continue;
						var entry = nativeCallbackEntry(projectedCallback.name, name, parameters, result, abi,
							declarations,
							profile);
						if (entry == null)
							continue;
						entries.push('final __hxi_callbacks_$name = new runtime.native.CallbackTable<${projectedCallback.name}>();\n');
						entries.push('final __hxi_callback_pointer_$name:runtime.memory.RawPtr<Dynamic> = __hxi_native_function_pointer(__hxi_callback_entry_$name);\n');
						entries.push(entry);
					case _:
				}
			if (entries.length != 0) {
				output.add('#if wasm\n');
				output.add('@:hlNative("haxeon_runtime", "nativeCallbackPointer") extern function __hxi_callback_pointer(callback:hl.Abstract<"native_callback">):runtime.memory.RawPtr<Dynamic>;\n');
				output.add('#else\n');
				output.add('@:hlNative("haxeon_runtime", "nativeFunctionPointer") extern function __hxi_native_function_pointer(entry:Dynamic):runtime.memory.RawPtr<Dynamic>;\n');
				output.add('@:hlNative("haxeon_runtime", "wordPointer") extern function __hxi_word_pointer(value:Int):runtime.memory.RawPtr<Dynamic>;\n');
				output.add('@:hlNative("haxeon_runtime", "pointerWord") extern function __hxi_pointer_word(pointer:runtime.memory.RawPtr<Dynamic>):Int;\n');
				output.add('@:hlNative("haxeon_runtime", "callbackEnter") extern function __hxi_callback_enter(owner:runtime.memory.RawPtr<Dynamic>):Int;\n');
				output.add('@:hlNative("haxeon_runtime", "callbackLeave") extern function __hxi_callback_leave(levels:Int):Void;\n');
				for (entry in entries)
					output.add(entry);
				output.add('#end\n');
			}
		}
		if (emitFunctions)
			for (callbackDeclaration in callbackDeclarations)
				switch callbackDeclaration {
					case Callback(name, parameters, result, _, _):
						var projectedCallback = Lambda.find(plan.callbacks, callback -> callback.nativeName == name);
						if (projectedCallback != null
							&& nativeCallbackEntry(projectedCallback.name, name, parameters, result,
							abi, declarations, profile) == null) {
							output.add('@:hlNative("haxeon_runtime", "native_callback_close") extern function __hxi_callback_close_$name(callback:hl.Abstract<"native_callback">):Bool;\n');
							output.add('@:hlNative("haxeon_runtime", "native_callback_from_pointer") extern function __hxi_callback_from_pointer_$name(signature:std.bytes.Bytes, pointerSizes:std.bytes.Bytes, pointerNullable:std.bytes.Bytes, pointer:hl.Abstract<"native_pointer">):hl.Abstract<"native_callback">;\n');
							var invokeParameters = [for (index in 0...parameters.length) 'arg$index:Dynamic'];
							output.add('@:hlNative("haxeon_runtime", "native_callback_invoke_${parameters.length}") extern function __hxi_callback_invoke_$name(callback:hl.Abstract<"native_callback">${invokeParameters.length == 0 ? "" : ", " + invokeParameters.join(", ")}):Dynamic;\n');
							output.add('@:hlNative("haxeon_runtime", "native_callback_error_kind") extern function __hxi_callback_error_kind_$name(callback:hl.Abstract<"native_callback">):Int;\n');
							output.add('@:hlNative("haxeon_runtime", "native_callback_take_error") extern function __hxi_callback_take_error_$name(callback:hl.Abstract<"native_callback">):Null<std.bytes.Bytes>;\n');
						}
					case _:
				}
		if (emitTypes)
			for (declaration in enumDeclarations)
				switch declaration {
					case Enumeration(name, representation, flags, values, _):
						var projectedEnum = Lambda.find(plan.enums, value -> value.nativeName == name);
						if (projectedEnum == null)
							throw new InternalError('Missing projected enum "$name"');
						var underlying = project(abi.classify(representation), false, profile);
						if (underlying == null)
							continue;
						var projectedName = projectedEnum.name,
							bits = switch abi.classify(representation) {
								case IntegerValue(valueBits, _): valueBits;
								case _: 0;
							};
						emitDocumentation(output, model, name);
						if (flags && bits == 64) {
							output.add('abstract $projectedName(haxe.Int64) from haxe.Int64 to haxe.Int64 {\n');
							for (value in values) {
								emitDocumentation(output, model, '$name.${value.name}', "\t");
								var projectedValue = projectedEnumValueName(projectedEnum, value.name),
									methodName = lowerFirst(projectedValue),
									low = haxe.Int64.and(value.value, haxe.Int64.parseString("4294967295")),
									high = haxe.Int64.ushr(value.value, 32),
									highLiteral = int64PartAsInt(high),
									lowLiteral = int64PartAsInt(low);
								output.add('\tpublic static inline function $methodName():$projectedName return cast haxe.Int64.make($highLiteral, $lowLiteral);\n');
							}
							output.add('\tpublic inline function contains(flag:$projectedName):Bool return haxe.Int64.compare(haxe.Int64.and(this, flag), flag) == 0;\n');
							output.add('\tpublic inline function with(flag:$projectedName):$projectedName return cast haxe.Int64.or(this, flag);\n');
							output.add('\tpublic inline function without(flag:$projectedName):$projectedName return cast haxe.Int64.and(this, haxe.Int64.xor(flag, -1));\n');
							output.add('\tpublic var rawValue(get, never):haxe.Int64;\n\tinline function get_rawValue():haxe.Int64 return this;\n');
							output.add('}\n');
						} else {
							// A closed set of codes is a raw-value enum; combinable bits stay Flags.
							var rawEnum = !flags && underlying.haxeType == "Int";
							output.add(flags
								? 'enum abstract $projectedName(${underlying.haxeType}) implements Flags {\n'
								: rawEnum ? 'enum $projectedName:Int {\n'
								: 'enum abstract $projectedName(${underlying.haxeType}) {\n');
							for (value in values) {
								emitDocumentation(output, model, '$name.${value.name}', "\t");
								var projectedValue = projectedEnumValueName(projectedEnum, value.name),
									literalValue = flags
										&& bits == 32
										&& haxe.Int64.compare(value.value,
										haxe.Int64.parseString("2147483647")) > 0 ? haxe.Int64.sub(value.value,
										haxe.Int64.parseString("4294967296")) : value.value,
									literal = haxe.Int64.toStr(literalValue);
								output.add(rawEnum
									? '\t$projectedValue = $literal;\n' : '\tvar $projectedValue = $literal;\n');
							}
							output.add('}\n');
						}
					case _:
				}
		if (emitTypes)
			for (declaration in handleDeclarations)
				switch declaration {
					case Handle(name, _, _, _):
						var projectedHandle = Lambda.find(plan.handles,
							handle -> handle.nativeName == name && handle.kind == ValueHandle);
						if (projectedHandle == null)
							throw new InternalError('Missing projected value handle "$name"');
						var projectedName = projectedHandle.name;
						emitDocumentation(output, model, name);
						// Keep handles nominal at the Haxe boundary. Explicit construction and
						// rawValue provide deliberate escape hatches without allowing two
						// unrelated resource handles to flow through their shared Int ABI.
						output.add('abstract $projectedName(Int) {\n');
						output.add('\tpublic inline function new(value:Int = 0) this = value;\n');
						output.add('\tpublic static inline function invalid():$projectedName return new $projectedName();\n');
						output.add('\tpublic inline function isValid():Bool return cast(this, Int) != 0;\n');
						output.add('\tpublic var rawValue(get, never):Int;\n\tinline function get_rawValue():Int return cast this;\n');
						output.add('}\n');
						if (projectedHandle.owned != null) {
							var ownedName = projectedHandle.owned.name,
								destroySymbol = projectedHandle.owned.destroy;
							var destroyFunction = functionDeclarationForSymbol(model.declarations, destroySymbol),
								destroyName = switch destroyFunction {
									case Function(value, _, _, _, _, _, _, _): value;
									case _: throw new InternalError('Native symbol "$destroySymbol" is not an HXI function');
								},
									destroyResult = switch destroyFunction {
								case Function(_, _, value, _, _, _, _, _): value;
								case _: throw new InternalError('Native symbol "$destroySymbol" is not an HXI function');
							},
								closeResultValue = switch abi.classify(destroyResult, true) {
								case VoidValue: null;
								case value:
									var projected = project(value, true, profile);
									if (projected == null)
										throw new InternalError('Unsupported destroy result for handle "$name"');
									projected.haxeType;
							},
								destroyFunctionName = projectedFunctionName(destroyName, profile),
								closeReturnType = closeResultValue == null ? "Bool" : 'Null<$closeResultValue>';
							output.add('class $ownedName {\n');
							output.add('\tprivate var __handle:$projectedName;\n');
							output.add('\tprivate var __closed:Bool = false;\n');
							output.add('\tprivate function new(handle:$projectedName) this.__handle = handle;\n');
							output.add('\tpublic static function adopt(handle:$projectedName):$ownedName return new $ownedName(handle);\n');
							output.add('\tpublic function borrow():$projectedName return this.__handle;\n');
							output.add('\tpublic var rawValue(get, never):Int;\n\tfunction get_rawValue():Int return this.__handle.rawValue;\n');
							output.add('\tpublic function isClosed():Bool return this.__closed;\n');
							output.add('\tpublic function close():$closeReturnType {\n');
							output.add('\t\tif (this.__closed) return ${closeResultValue == null ? "false" : "null"};\n');
							output.add('\t\tthis.__closed = true;\n');
							output.add('\t\tvar __value = this.__handle;\n');
							output.add('\t\tthis.__handle = $projectedName.invalid();\n');
							if (closeResultValue == null) {
								output.add('\t\tif (__value.isValid()) ${model.name}.$destroyFunctionName(__value);\n');
								output.add('\t\treturn true;\n');
							} else {
								output.add('\t\tif (__value.isValid()) return ${model.name}.$destroyFunctionName(__value);\n');
								output.add('\t\treturn null;\n');
							}
							output.add('\t}\n');
							output.add('}\n');
						}
					case _:
				}
		var structureOutput = output;
		if (!emitTypes)
			output = new StringBuf();
		for (declaration in structureDeclarations)
			switch declaration {
				case Structure(name, fields, _):
					var size = abi.structLayout(name).size,
						projectedStruct = Lambda.find(plan.structures, value -> value.nativeName == name);
					if (projectedStruct == null)
						throw new InternalError('Missing projected structure "$name"');
					var fieldNames = [for (field in projectedStruct.fields) field.name],
						projectedName = projectedStruct.name,
						rootSlots = Std.int(Math.ceil(size / pointerSize)),
						pointerFree = pointerFreeValue(Named(name), declarations, []);
					emitDocumentation(output, model, name);
					output.add('/** Managed storage; this struct value may be retained and reused across native calls. Native pointers derived from it are call-scoped. */\n');
					output.add('abstract $projectedName(std.bytes.Bytes) from std.bytes.Bytes to std.bytes.Bytes {\n');
					output.add('\tpublic static inline function byteSize():Int return $size;\n');
					if (pointerFree) {
						// The managed bytes own numeric storage; only pointer-bearing records need extra roots.
						output.add('\tpublic static inline function __hxi_attach(bytes:std.bytes.Bytes):$projectedName return cast bytes;\n');
						output.add('\tpublic static function arrayOf(values:Array<$projectedName>):$projectedName { var bytes = ${model.name}.__hxi_struct_alloc(values.length * $size); for (index in 0...values.length) ${model.name}.__hxi_struct_copy(bytes, index * $size, values[index], $size); return cast bytes; }\n');
					} else {
						// The roots, which keep alive what the pointer fields borrow, are made when the first is stored (ADR 0017).
						output.add('\tpublic static function __hxi_attach(bytes:std.bytes.Bytes):$projectedName return cast ${model.name}.__hxi_struct_storage(bytes);\n');
						output.add('\tpublic static function arrayOf(values:Array<$projectedName>):$projectedName { var storage = ${model.name}.__hxi_struct_alloc(values.length * $size); var bytes = ${model.name}.__hxi_struct_storage(storage); for (index in 0...values.length) { ${model.name}.__hxi_struct_copy(storage, index * $size, values[index], $size); ${model.name}.__hxi_struct_move_roots(values[index], 1, bytes, index * $rootSlots + 1, $rootSlots, values.length * $rootSlots + 1); } return cast bytes; }\n');
					}
					usesNestedStructures = true;
					var sizeField = Lambda.find(fields, field -> field.structSize),
						sizeInitialization = sizeField == null ? ""
							: ' ${model.name}.__hxi_struct_setI32(bytes, ${abi.fieldOffset(name, sizeField.name)}, $size);';
					var retainStorage = pointerFree ? ' this = bytes;'
						: ' this = ${model.name}.__hxi_struct_storage(bytes);';
					output.add('\tpublic inline function new() { var bytes = std.bytes.Bytes.alloc($size); for (index in 0...$size) bytes.set(index, 0);$sizeInitialization$retainStorage }\n');
					for (field in fields) {
						var projectedField = Lambda.find(projectedStruct.fields,
							value -> value.nativeName == field.name);
						if (projectedField == null)
							throw new InternalError('Missing projected field "$name.${field.name}"');
						var fieldName = projectedField.name,
							fieldOffset = abi.fieldOffset(name, field.name);
						if (field.lengthField != null) {
							var pointed = structurePointerType(field.type, declarations, profile);
							if (pointed != null) {
								usesPointerFields = true;
								var lengthField = Lambda.find(fields, candidate -> candidate.name == field.lengthField);
								if (lengthField == null)
									throw new InternalError('Missing length field "${field.lengthField}"');
								var lengthValue = abi.classify(lengthField.type),
									lengthAccess = switch lengthValue {
										case IntegerValue(64, _): "I64";
										case IntegerValue(_, _): "I32";
										case _: throw new InternalError('Invalid length field "${lengthField.name}"');
									},
										lengthExpression = lengthAccess == "I64"
										? "haxe.Int64.ofInt(values.length)" : "values.length",
										rootSlot = Std.int(fieldOffset / pointerSize) + 1;
								emitDocumentation(output, model, '$name.${field.name}', "\t");
								output.add('\tpublic function set_$fieldName(values:Array<$pointed>):Void { var bytes = $pointed.arrayOf(values); ${model.name}.__hxi_struct_roots(this, ${rootSlots + 1})[$rootSlot] = bytes; ${model.name}.__hxi_struct_set_borrowed_bytes(this, $fieldOffset, bytes); ${model.name}.__hxi_struct_set$lengthAccess(this, ${abi.fieldOffset(name, lengthField.name)}, $lengthExpression); }\n');
								var pointedStruct = Lambda.find(plan.structures, value -> value.name == pointed);
								if (pointedStruct != null
									&& pointerFreeValue(Named(pointedStruct.nativeName), declarations, [])) {
									var packedLength = lengthAccess == "I64"
										? "haxe.Int64.ofInt(values.length)" : "values.length";
									output.add('\tpublic function set_${fieldName}_packed(values:${pointed}Buffer):Void { var bytes = values.__hxi_bytes(); ${model.name}.__hxi_struct_roots(this, ${rootSlots + 1})[$rootSlot] = bytes; ${model.name}.__hxi_struct_set_borrowed_bytes(this, $fieldOffset, bytes); ${model.name}.__hxi_struct_set$lengthAccess(this, ${abi.fieldOffset(name, lengthField.name)}, $packedLength); }\n');
								}
								continue;
							}
							var lengthField = Lambda.find(fields, candidate -> candidate.name == field.lengthField);
							if (lengthField == null)
								throw new InternalError('Missing length field "${field.lengthField}"');
							var lengthValue = abi.classify(lengthField.type),
								lengthBytes = switch lengthValue {
									case IntegerValue(bits, _): Std.int(bits / 8);
									case _: throw new InternalError('Invalid length field "${lengthField.name}"');
								};
							var utf8Array = utf8PointerArray(field.type);
							if (utf8Array) {
								usesUtf8Fields = true;
								usesUtf8StringCopies = true;
								usesPointerFields = true;
								var lengthAccess = lengthBytes == 8 ? "I64" : "I32",
									lengthExpression = lengthBytes == 8
										? "haxe.Int64.ofInt(values.length)" : "values.length",
									countExpression = lengthBytes == 8
										? 'haxe.Int64.toInt(${model.name}.__hxi_struct_getI64(this, ${abi.fieldOffset(name, lengthField.name)}))'
										: '${model.name}.__hxi_struct_getI32(this, ${abi.fieldOffset(name, lengthField.name)})',
									rootSlot = Std.int(fieldOffset / pointerSize) + 1;
								emitDocumentation(output, model, '$name.${field.name}', "\t");
								output.add('\tpublic function get_$fieldName():Array<String> { var __roots = ${model.name}.__hxi_struct_get_roots(this); var bytes = __roots == null ? null : __roots[$rootSlot]; var count = $countExpression; var values:Array<String> = []; if (bytes != null) for (index in 0...count) values.push(${model.name}.__hxi_struct_get_utf8(bytes, index * $pointerSize, false)); return values; }\n');
								output.add('\tpublic function set_$fieldName(values:Array<String>):Void { var bytes = ${model.name}.__hxi_struct_storage(${model.name}.__hxi_struct_alloc(values.length * $pointerSize)); var roots = ${model.name}.__hxi_struct_roots(bytes, values.length + 1); for (index in 0...values.length) { var __text = ${model.name}.__hxi_struct_utf8_copy(values[index]); ${model.name}.__hxi_struct_set_borrowed_bytes(bytes, index * $pointerSize, __text); roots[index + 1] = __text; } ${model.name}.__hxi_struct_roots(this, ${rootSlots + 1})[$rootSlot] = bytes; ${model.name}.__hxi_struct_set_borrowed_bytes(this, $fieldOffset, bytes); ${model.name}.__hxi_struct_set$lengthAccess(this, ${abi.fieldOffset(name, lengthField.name)}, $lengthExpression); }\n');
								continue;
							}
							usesBorrowedBuffers = true;
							usesPointerFields = true;
							var lengthAccess = lengthBytes == 8 ? "I64" : "I32",
								rootSlot = Std.int(fieldOffset / pointerSize) + 1,
								lengthExpression = lengthBytes == 8 ? "haxe.Int64.ofInt(value.length)" : "value.length";
							emitDocumentation(output, model, '$name.${field.name}', "\t");
							output.add('\tpublic inline function get_${fieldName}_bytes():std.bytes.Bytes return ${model.name}.__hxi_struct_copy_pointer(this, $fieldOffset, ${abi.fieldOffset(name, lengthField.name)}, $lengthBytes);\n');
							output.add('\tpublic function set_${fieldName}_bytes(value:std.bytes.Bytes):Void { ${model.name}.__hxi_struct_roots(this, ${rootSlots + 1})[$rootSlot] = value; ${model.name}.__hxi_struct_set_borrowed_bytes(this, $fieldOffset, value); ${model.name}.__hxi_struct_set$lengthAccess(this, ${abi.fieldOffset(name, lengthField.name)}, $lengthExpression); }\n');
							continue;
						}
						var array = arrayType(field.type, declarations);
						if (array != null) {
							var nestedElement = structureType(array.element, declarations, profile, abi);
							if (nestedElement != null) {
								usesNestedStructures = true;
								var nestedSlots = Std.int(Math.ceil(nestedElement.size / pointerSize)),
									baseSlot = Std.int(fieldOffset / pointerSize);
								emitDocumentation(output, model, '$name.${field.name}', "\t");
								if (pointerFreeValue(array.element, declarations, [])) {
									output.add('\tpublic function get_${fieldName}(index:Int):${nestedElement.name} { if (index < 0 || index >= ${array.length}) throw "HXI array index out of bounds"; return cast ${model.name}.__hxi_struct_slice(this, $fieldOffset + index * ${nestedElement.size}, ${nestedElement.size}); }\n');
									output.add('\tpublic function set_${fieldName}(index:Int, value:${nestedElement.name}):Void { if (index < 0 || index >= ${array.length}) throw "HXI array index out of bounds"; ${model.name}.__hxi_struct_copy(this, $fieldOffset + index * ${nestedElement.size}, value, ${nestedElement.size}); }\n');
									continue;
								}
								output.add('\tpublic function get_${fieldName}(index:Int):${nestedElement.name} { if (index < 0 || index >= ${array.length}) throw "HXI array index out of bounds"; var offset = $fieldOffset + index * ${nestedElement.size}; var bytes = ${model.name}.__hxi_struct_storage(${model.name}.__hxi_struct_slice(this, offset, ${nestedElement.size})); ${model.name}.__hxi_struct_move_roots(this, $baseSlot + index * $nestedSlots + 1, bytes, 1, $nestedSlots, ${nestedSlots + 1}); return cast bytes; }\n');
								output.add('\tpublic function set_${fieldName}(index:Int, value:${nestedElement.name}):Void { if (index < 0 || index >= ${array.length}) throw "HXI array index out of bounds"; var offset = $fieldOffset + index * ${nestedElement.size}; ${model.name}.__hxi_struct_copy(this, offset, value, ${nestedElement.size}); ${model.name}.__hxi_struct_move_roots(value, 1, this, $baseSlot + index * $nestedSlots + 1, $nestedSlots, ${rootSlots + 1}); }\n');
								continue;
							}
							if (arrayType(array.element, declarations) != null)
								continue;
							var element = project(abi.classify(array.element), false, profile);
							if (element == null || element.code == 11)
								continue;
							var arrayAccess = structAccess(element.code),
								stride = structSize(element.code);
							if (arrayAccess == null || stride == 0)
								continue;
							var arrayIsHandle = isHandleAbi(abi.classify(array.element)),
								arrayRead = arrayIsHandle
									? 'cast ${model.name}.__hxi_struct_get${arrayAccess}(this, $fieldOffset + index * $stride)'
									: '${model.name}.__hxi_struct_get${arrayAccess}(this, $fieldOffset + index * $stride)',
								arrayWrite = arrayIsHandle
									|| abi.isEnumValue(abi.classify(array.element))
									&& element.haxeType != "haxe.Int64" ? "value.rawValue" : "value";
							var nativeMask = nativeFlagsMask(abi.classify(array.element), abi);
							if (nativeMask != null)
								arrayRead = nativeFlagsRead(element.haxeType, arrayRead, nativeMask, stride == 8);
							var decoder = nativeEnumDecoder(abi.classify(array.element), abi, profile);
							if (decoder != null)
								arrayRead = '$decoder($arrayRead)';
							structAccesses.set(arrayAccess, {
								type: structAccessHaxeType(arrayAccess),
								setterType: structAccessHaxeType(arrayAccess)
							});
							emitDocumentation(output, model, '$name.${field.name}', "\t");
							output.add('\tpublic inline function get_${fieldName}(index:Int):${element.haxeType} { if (index < 0 || index >= ${array.length}) throw "HXI array index out of bounds"; return $arrayRead; }\n');
							output.add('\tpublic inline function set_${fieldName}(index:Int, value:${element.haxeType}):Void { if (index < 0 || index >= ${array.length}) throw "HXI array index out of bounds"; ${model.name}.__hxi_struct_set${arrayAccess}(this, $fieldOffset + index * $stride, $arrayWrite); }\n');
							if (element.code == 1 || element.code == 2) {
								usesNestedStructures = true;
								output.add('\tpublic inline function get_${fieldName}_bytes():std.bytes.Bytes return ${model.name}.__hxi_struct_slice(this, $fieldOffset, ${array.length});\n');
								output.add('\tpublic inline function set_${fieldName}_bytes(value:std.bytes.Bytes):Void ${model.name}.__hxi_struct_copy(this, $fieldOffset, value, ${array.length});\n');
							}
							continue;
						}
						var nested = structureType(field.type, declarations, profile, abi);
						if (nested != null) {
							usesNestedStructures = true;
							var nestedSlots = Std.int(Math.ceil(nested.size / pointerSize)),
								baseSlot = Std.int(fieldOffset / pointerSize);
							emitDocumentation(output, model, '$name.${field.name}', "\t");
							if (pointerFreeValue(field.type, declarations, [])) {
								output.add('\tpublic inline function get_$fieldName():${nested.name} return cast ${model.name}.__hxi_struct_slice(this, $fieldOffset, ${nested.size});\n');
								output.add('\tpublic inline function set_$fieldName(value:${nested.name}):Void ${model.name}.__hxi_struct_copy(this, $fieldOffset, value, ${nested.size});\n');
								continue;
							}
							output.add('\tpublic function get_$fieldName():${nested.name} { var bytes = ${model.name}.__hxi_struct_storage(${model.name}.__hxi_struct_slice(this, $fieldOffset, ${nested.size})); ${model.name}.__hxi_struct_move_roots(this, $baseSlot + 1, bytes, 1, $nestedSlots, ${nestedSlots + 1}); return cast bytes; }\n');
							output.add('\tpublic function set_$fieldName(value:${nested.name}):Void { ${model.name}.__hxi_struct_copy(this, $fieldOffset, value, ${nested.size}); ${model.name}.__hxi_struct_move_roots(value, 1, this, $baseSlot + 1, $nestedSlots, ${rootSlots + 1}); }\n');
							continue;
						}
						var value = project(abi.classify(field.type), false, profile);
						if (value != null && value.code == 15) {
							structAccesses.set("I32", {type: "Int", setterType: "Int"});
							emitScalarProperty(output, model, name, field, scalarPropertyName(fieldName, fieldNames),
								"Bool",
								'${model.name}.__hxi_struct_getI32(this, $fieldOffset) != 0',
								'${model.name}.__hxi_struct_setI32(this, $fieldOffset, value ? 1 : 0)',
								declarations);
							continue;
						}
						if (value != null && value.code == 13) {
							usesUtf8Fields = true;
							emitScalarProperty(output, model, name, field, scalarPropertyName(fieldName, fieldNames),
								value.haxeType,
								'cast ${model.name}.__hxi_struct_get_utf8(this, $fieldOffset, ${value.nullable})',
								'{ ${model.name}.__hxi_struct_roots(this, ${rootSlots + 1}); ${model.name}.__hxi_struct_set_utf8(this, $fieldOffset, value, ${value.nullable}); }',
								declarations);
							continue;
						}
						if (value != null && value.code == 11 && value.nativePointer && (switch (field.ownership) {
							case Borrowed: true;
							default: false;
						})) {
							usesPointerFields = true;
							emitScalarProperty(output, model, name, field, scalarPropertyName(fieldName, fieldNames),
								value.haxeType,
								'cast ${model.name}.__hxi_struct_get_pointer(this, $fieldOffset, ${value.nullable})',
								'${model.name}.__hxi_struct_set_pointer(this, $fieldOffset, cast value, ${value.nullable})',
								declarations);
							continue;
						}
						if (value == null || value.code == 11)
							continue;
						var access = structAccess(value.code);
						if (access == null)
							continue;
						var isHandle = isHandleAbi(abi.classify(field.type)),
							readExpression = isHandle
								? 'cast ${model.name}.__hxi_struct_get${access}(this, $fieldOffset)'
								: '${model.name}.__hxi_struct_get${access}(this, $fieldOffset)',
							writeExpression = isHandle
								|| abi.isEnumValue(abi.classify(field.type))
								&& value.haxeType != "haxe.Int64" ? "value.rawValue" : "value";
						var nativeMask = nativeFlagsMask(abi.classify(field.type), abi);
						if (nativeMask != null)
							readExpression = nativeFlagsRead(value.haxeType, readExpression, nativeMask,
								structSize(value.code) == 8);
						var decoder = nativeEnumDecoder(abi.classify(field.type), abi, profile);
						if (decoder != null)
							readExpression = '$decoder($readExpression)';
						structAccesses.set(access, {
							type: structAccessHaxeType(access),
							setterType: structAccessHaxeType(access)
						});
						emitScalarProperty(output, model, name, field, scalarPropertyName(fieldName, fieldNames),
							value.haxeType,
							readExpression,
							'${model.name}.__hxi_struct_set${access}(this, $fieldOffset, $writeExpression)',
							declarations);
					}
					output.add('}\n');
					if (pointerFree) {
						output.add('/** Owned contiguous records. The typed wrapper is erased; storage and bounds logic are shared. */\n@:forward(length) abstract ${projectedName}Buffer(haxe.io.StructBufferStorage) {\n');
						var bufferSizeOffset = sizeField == null ? -1 : abi.fieldOffset(name, sizeField.name);
						output.add('\tpublic function new(length:Int) { this = new haxe.io.StructBufferStorage(length, $size, $bufferSizeOffset); }\n');
						output.add('\tpublic inline function __hxi_bytes():std.bytes.Bytes return this.bytes;\n');
						output.add('\tpublic function copy(index:Int):$projectedName return cast ${model.name}.__hxi_struct_slice(this.bytes, this.offset(index), $size);\n');
						output.add('\tpublic function set(index:Int, value:$projectedName):Void ${model.name}.__hxi_struct_copy(this.bytes, this.offset(index), value, $size);\n');
						for (field in fields) {
							var projectedField = Lambda.find(projectedStruct.fields,
								value -> value.nativeName == field.name);
							if (projectedField == null)
								continue;
							var fieldName = projectedField.name,
								fieldOffset = abi.fieldOffset(name, field.name);
							var nested = structureType(field.type, declarations, profile, abi);
							if (nested != null) {
								output.add('\tpublic function set_$fieldName(index:Int, value:${nested.name}):Void ${model.name}.__hxi_struct_copy(this.bytes, this.offset(index) + $fieldOffset, value, ${nested.size});\n');
								continue;
							}
							// Arrays can be filled by constructing a record and set(); scalar and
							// nested-record setters cover direct packed publication without views.
							if (arrayType(field.type, declarations) != null)
								continue;
							var value = project(abi.classify(field.type), false, profile);
							if (value == null || value.code == 11)
								continue;
							var access = value.code == 15 ? "I32" : structAccess(value.code);
							if (access == null)
								continue;
							var write = value.code == 15 ? "value ? 1 : 0" : (isHandleAbi(abi.classify(field.type))
								|| abi.isEnumValue(abi.classify(field.type))
								&& value.haxeType != "haxe.Int64") ? "value.rawValue" : "value";
							output.add('\tpublic function set_$fieldName(index:Int, value:${value.haxeType}):Void ${model.name}.__hxi_struct_set${access}(this.bytes, this.offset(index) + $fieldOffset, $write);\n');
						}
						output.add('}\n');
					}
				case _:
			}
		if (!emitTypes)
			output = structureOutput;
		for (declaration in functionDeclarations)
			switch declaration {
				case Function(_, parameters, _, _, _, _, _, _):
					for (parameter in parameters)
						switch parameter.direction {
							case Out | InOut:
								var value = outputInfo(parameter, abi, profile);
								if (value.opaquePointer) {
									usesPointerFields = true;
									if (value.owned)
										usesOwnedPointerSlots = true;
								} else if (!value.structure) {
									var access = structAccess(value.code);
									structAccesses.set(access, {
										type: structAccessHaxeType(access),
										setterType: structAccessHaxeType(access)
									});
								}
							case InArray(_) if (utf8ArrayPointer(parameter.type)):
								usesNestedStructures = true;
								usesUtf8StringCopies = true;
								usesPointerFields = true;
							case OutBuffer(_):
								usesNestedStructures = true;
							case InArray(_) if (!utf8ArrayPointer(parameter.type) && !isByteArray(parameter.type)):
								usesNestedStructures = true;
								var element = arrayElementInfo(parameter.type, abi, profile);
								if (!element.structure) {
									var access = structAccess(element.code);
									structAccesses.set(access, {
										type: structAccessHaxeType(access),
										setterType: structAccessHaxeType(access)
									});
								}
							case InArray(_):
								usesNestedStructures = true;
							case OutArray(_) if (utf8ArrayPointer(parameter.type)):
								usesNestedStructures = true;
								usesUtf8Fields = true;
							case OutArray(_):
								usesNestedStructures = true;
								var element = arrayElementInfo(parameter.type, abi, profile);
								if (!element.structure) {
									var access = structAccess(element.code);
									structAccesses.set(access, {
										type: structAccessHaxeType(access),
										setterType: structAccessHaxeType(access)
									});
								}
							case In:
						}
				case _:
			}
		if (emitFunctions) {
			// A float output in the caller's frame is read and seeded through these: RawPtr has no f32-to-Float conversion.
			output.add('#if !wasm\n');
			output.add('@:hlNative("haxeon_runtime", "pointerGetF32") extern function __hxi_frame_f32(pointer:runtime.memory.RawPtr<Int>):Float;\n');
			output.add('@:hlNative("haxeon_runtime", "pointerSetF32") extern function __hxi_frame_set_f32(pointer:runtime.memory.RawPtr<Int>, value:Float):Void;\n');
			output.add('#end\n');
		}
		if (emitFunctions && usesNestedStructures) {
			output.add('@:hlNative("haxeon_runtime", "__bytes_alloc") extern function __hxi_struct_alloc(length:Int):std.bytes.Bytes;\n');
			output.add('@:hlNative("haxeon_runtime", "structSlice") extern function __hxi_struct_slice(bytes:std.bytes.Bytes, offset:Int, length:Int):std.bytes.Bytes;\n');
			output.add('@:hlNative("haxeon_runtime", "structCopy") extern function __hxi_struct_copy(bytes:std.bytes.Bytes, offset:Int, value:std.bytes.Bytes, length:Int):Void;\n');
		}
		if (emitFunctions && (structureDeclarations.length > 0 || usesUtf8StringCopies)) {
			output.add('@:hlNative("haxeon_runtime", "structStorage") extern function __hxi_struct_storage(bytes:std.bytes.Bytes):std.bytes.Bytes;\n');
			output.add('@:hlNative("haxeon_runtime", "structGetRoots") extern function __hxi_struct_get_roots(bytes:std.bytes.Bytes):Null<Array<std.bytes.Bytes>>;\n');
			output.add('@:hlNative("haxeon_runtime", "structSetRoots") extern function __hxi_struct_set_roots(bytes:std.bytes.Bytes, roots:Array<std.bytes.Bytes>):Void;\n');
			output.add('/** The roots of structure storage `bytes`, made with `count` empty slots when it has none yet. */\n');
			output.add('function __hxi_struct_roots(bytes:std.bytes.Bytes, count:Int):Array<std.bytes.Bytes> { var roots = __hxi_struct_get_roots(bytes); if (roots != null) return roots; var made:Array<std.bytes.Bytes> = []; made.resize(count); __hxi_struct_set_roots(bytes, made); return made; }\n');
			output.add('/** Copies `count` root slots of `source` from `from` over those of `target` from `to`, making the target\'s (`targetSlots`) only when there is one to copy or to clear. */\n');
			output.add('function __hxi_struct_move_roots(source:std.bytes.Bytes, from:Int, target:std.bytes.Bytes, to:Int, count:Int, targetSlots:Int):Void { var sourceRoots = __hxi_struct_get_roots(source); if (sourceRoots == null && __hxi_struct_get_roots(target) == null) return; var targetRoots = __hxi_struct_roots(target, targetSlots); for (slot in 0...count) targetRoots[to + slot] = sourceRoots == null ? null : sourceRoots[from + slot]; }\n');
		}
		if (emitFunctions && usesPointerFields) {
			output.add('@:hlNative("haxeon_runtime", "structGetPointer") extern function __hxi_struct_get_pointer(bytes:std.bytes.Bytes, offset:Int, nullable:Bool):hl.Abstract<"native_pointer">;\n');
			output.add('@:hlNative("haxeon_runtime", "structSetPointer") extern function __hxi_struct_set_pointer(bytes:std.bytes.Bytes, offset:Int, value:hl.Abstract<"native_pointer">, nullable:Bool):Void;\n');
			output.add('@:hlNative("haxeon_runtime", "structSetBorrowedBytes") extern function __hxi_struct_set_borrowed_bytes(bytes:std.bytes.Bytes, offset:Int, value:std.bytes.Bytes):Void;\n');
		}
		if (emitFunctions && usesOwnedPointerSlots)
			output.add('@:hlNative("haxeon_runtime", "native_pointer_owned_from_slot") extern function $pointerOwnedSlotHelper(bytes:std.bytes.Bytes, offset:Int, library:String, symbol:String, signature:String, release:String, nullable:Bool):hl.Abstract<"native_pointer">;\n');
		if (emitFunctions && usesUtf8Fields) {
			output.add('@:hlNative("haxeon_runtime", "structGetUtf8") extern function __hxi_struct_get_utf8(bytes:std.bytes.Bytes, offset:Int, nullable:Bool):Null<String>;\n');
			output.add('@:hlNative("haxeon_runtime", "structSetUtf8") extern function __hxi_struct_set_utf8(bytes:std.bytes.Bytes, offset:Int, value:Null<String>, nullable:Bool):Void;\n');
		}
		if (emitFunctions && usesUtf8StringCopies)
			output.add('@:hlNative("haxeon_runtime", "structUtf8Copy") extern function __hxi_struct_utf8_copy(value:String):std.bytes.Bytes;\n');
		if (emitFunctions && usesBorrowedBuffers)
			output.add('@:hlNative("haxeon_runtime", "structCopyPointer") extern function __hxi_struct_copy_pointer(bytes:std.bytes.Bytes, pointerOffset:Int, lengthOffset:Int, lengthBytes:Int):std.bytes.Bytes;\n');
		if (emitFunctions && hasCallbacks) {
			output.add('@:hlNative("haxeon_runtime", "native_callback_create") extern function __hxi_callback_create(signature:std.bytes.Bytes, pointerSizes:std.bytes.Bytes, pointerNullable:std.bytes.Bytes, callback:Dynamic):hl.Abstract<"native_callback">;\n');
		}
		if (emitFunctions)
			for (access in ["I8", "U8", "I16", "U16", "I32", "I64", "F32", "F64"]) {
				var types = structAccesses.get(access);
				if (types == null)
					continue;
				output.add('@:hlNative("haxeon_runtime", "get$access") extern function __hxi_struct_get$access(bytes:std.bytes.Bytes, offset:Int):${types.type};\n');
				output.add('@:hlNative("haxeon_runtime", "set$access") extern function __hxi_struct_set$access(bytes:std.bytes.Bytes, offset:Int, value:${types.setterType}):Void;\n');
			}
		if (emitFunctions)
			for (projectedFunction in plan.functions) {
				var fn = projectedFunction.nativeSignature;
				var publicName = projectedFunction.name;
				var parameters = switch functions.get(fn.name) {
					case Function(_, value, _, _, _, _, _, _): value;
					case _: throw new InternalError('Missing HXI function "${fn.name}"');
				};
				var argumentTypes:Array<String> = [],
					codes:Array<String> = [],
					supported = true;
				for (index in 0...fn.arguments.length) {
					var argument = fn.arguments[index];
					var projected = project(argument, false, profile);
					if (projected == null) {
						supported = false;
						break;
					}
					var outputValue = switch parameters[index].direction {
						case Out | InOut: outputInfo(parameters[index], abi, profile);
						case In | InArray(_) | OutArray(_) | OutBuffer(_): null;
					};
					argumentTypes.push(outputValue == null ? projected.haxeType : outputValue.structure
						? outputValue.haxeType : "std.bytes.Bytes");
					codes.push(abiDescriptor(argument, declarations, abi, aggregateDescriptors));
				}
				var result = project(fn.result, true, profile);
				if (!supported || result == null)
					continue;
				var signature = callSignature(codes.join(",") + ">" + abiDescriptor(fn.result, declarations, abi,
					aggregateDescriptors), fn.callConvention),
					declaredResult = switch functions.get(fn.name) {
						case Function(_, _, value, _, _, _, _, _): value;
						case _: throw new InternalError('Missing HXI function "${fn.name}"');
					},
						aggregateResult = structureType(declaredResult, declarations, profile, abi);
				var ownedHandleResult = projectedFunction.ownedResult == null
					? null : projectedFunction.ownedResult.name,
					callbackResult = callbackResultType(fn.result, profile),
					hasOutputs = hasOutput(parameters),
					rawName = projectedFunction.rawName;
				if (projectedFunction.rawName == publicName)
					emitDocumentation(output, model, fn.name);
				for (parameter in parameters)
					if (parameter.retained)
						output.add('/** Native retains this callback beyond the call; follow the API-specific detach or release contract. */\n');
				var resultType = result.haxeType,
					spanResult = switch fn.semantics.result {
						case NativeSpan(count, element): {count: count, element: spanElementType(element, true)};
						case _: null;
					};
				if (spanResult != null)
					resultType = 'runtime.memory.RawPtr<${spanResult.element}>';
				else if (result.code == 11)
					if (fn.resultPolicy.length != null)
						resultType = result.nullable ? "Null<std.bytes.Bytes>" : "std.bytes.Bytes";
					else
						switch fn.result {
							case PointerValue(_, nullable, opaquePointee, _) if (opaquePointee != null):
								resultType = switch fn.resultPolicy.ownership {
									case Owned(_): nullable ? 'Null<${ownedTypeName(opaquePointee, profile)}>'
										: ownedTypeName(opaquePointee, profile);
									case Borrowed | Unspecified: result.haxeType;
								};
							case _:
								resultType = result.nullable
									? 'Null<hl.Abstract<"native_pointer">>' : 'hl.Abstract<"native_pointer">';
						}
				var entryPair = entryCallbackPair(parameters, fn.arguments, abi, declarations, profile);
				emitCNative(output, library, fn.symbol, signature, fn.blocking);
				var frame = entryPair == null
					&& projectedFunction.hasOutputParameters ? frameOutputs(parameters, abi, profile) : [];
				if (entryPair == null)
					output.add('extern function $rawName(${[for (index in 0...argumentTypes.length) 'arg$index:${argumentTypes[index]}'].join(", ")}):$resultType;\n');
				if (frame.length > 0) {
					// On HashLink the scalar outputs are bytes in the caller's frame (decision 9b); Wasm keeps the buffers.
					var frameTypes = [
						for (index in 0...argumentTypes.length)
							frame.indexOf(index) < 0 ? argumentTypes[index]
							: 'runtime.memory.RawPtr<${frameView(outputInfo(parameters[index], abi, profile).code)}>'
					];
					output.add('#if !wasm\n');
					emitCNative(output, library, fn.symbol, signature, fn.blocking);
					output.add('extern function __hxi_frame_${fn.name}(${[for (index in 0...frameTypes.length) 'arg$index:${frameTypes[index]}'].join(", ")}):$resultType;\n');
					output.add('#end\n');
				}
				if (entryPair != null) {
					// The callback crosses as its entry's pointer and the closure's id as `user_data`, which the Haxe side does not pass.
					var pair = entryPair,
						nativeArguments:Array<String> = [],
						rawArguments:Array<String> = [],
						callArguments:Array<String> = [];
					var nullable = StringTools.startsWith(argumentTypes[pair.callback], "Null<");
					for (index in 0...argumentTypes.length) {
						var argument = 'arg$index';
						if (index == pair.callback || index == pair.userData)
							nativeArguments.push('$argument:runtime.memory.RawPtr<Dynamic>');
						else
							nativeArguments.push('$argument:${argumentTypes[index]}');
						if (index == pair.userData) {
							var callback = 'arg${pair.callback}';
							callArguments.push(nullable
								? '$callback == null ? cast null : $callback.userData()' : '$callback.userData()');
							continue;
						}
						rawArguments.push('$argument:${argumentTypes[index]}');
						callArguments.push(index != pair.callback ? argument : nullable
							? '$argument == null ? cast null : $argument.functionPointer()'
							: '$argument.functionPointer()');
					}
					output.add('extern function __hxi_native_${fn.name}(${nativeArguments.join(", ")}):$resultType;\n');
					output.add('inline function $rawName(${rawArguments.join(", ")}):$resultType ${resultType == "Void" ? "" : "return "}__hxi_native_${fn.name}(${callArguments.join(", ")});\n');
					// The wrappers below see the function without its `user_data`, numbered as the raw function's arguments.
					parameters = [for (index in 0...parameters.length) if (index != pair.userData) parameters[index]];
					argumentTypes =
						[for (index in 0...argumentTypes.length) if (index != pair.userData) argumentTypes[index]];
				}
				if (projectedFunction.hasOutputParameters) {
					var nativeSymbol = switch functions.get(fn.name) {
						case Function(_, _, _, symbol, _, _, _, _): symbol == null ? fn.name : symbol;
						case _: fn.name;
					};
					switch projectedFunction.outputStrategy {
						case OutputValues:
							emitOutputWrapper(output, fn.name, publicName, parameters, argumentTypes, resultType, abi,
								profile, library, nativeSymbol,
								signature, pointerOwnedSlotHelper, model.documentation.get(fn.name), functionModule,
								frame,
								ownedHandleResult,
								aggregateResult == null ? null : aggregateResult.name, nativeFlagsMask(fn.result, abi),
								structSize(result.code) == 8, nativeEnumDecoder(fn.result, abi, profile));
						case NoOutputWrapper:
							throw new InternalError('Output parameters were not normalized for "${fn.name}"');
					}
				} else if (abi.isFlagsValue(fn.result)) {
					var arguments = [for (index in 0...argumentTypes.length) 'arg$index:${argumentTypes[index]}'],
						callArguments = [for (index in 0...argumentTypes.length) 'arg$index'].join(", "),
						mask = nativeFlagsMask(fn.result, abi);
					if (mask == null)
						throw new InternalError("Native result mask disappeared");
					output.add('function $publicName(${arguments.join(", ")}):$resultType return ${nativeFlagsRead(resultType, (resultType == "haxe.Int64" ? '$rawName($callArguments)' : '$rawName($callArguments).rawValue'), mask, structSize(result.code) == 8)};\n');
				} else if (abi.isEnumValue(fn.result)) {
					var arguments = [for (index in 0...argumentTypes.length) 'arg$index:${argumentTypes[index]}'],
						callArguments = [for (index in 0...argumentTypes.length) 'arg$index'].join(", "),
						decoder = nativeEnumDecoder(fn.result, abi, profile);
					if (decoder == null)
						throw new InternalError("Native enum result decoder disappeared");
					output.add('function $publicName(${arguments.join(", ")}):$resultType return $decoder($rawName($callArguments).rawValue);\n');
				} else if (spanResult != null) {
					var countName = switch functionDeclarationForSymbol(model.declarations, spanResult.count) {
						case Function(value, _, _, _, _, _, _, _): projectedFunctionName(value, profile);
						case _: throw new InternalError('Native symbol "${spanResult.count}" is not an HXI function');
					};
					emitSpanResultWrapper(output, publicName, rawName, argumentTypes, spanResult.element, countName,
						Std.int(abi.pointerBits),
						model.documentation.get(fn.name));
				} else if (ownedHandleResult != null) {
					emitOwnedHandleResultWrapper(output, publicName, rawName, argumentTypes, ownedHandleResult,
						model.documentation.get(fn.name));
				} else if (callbackResult != null) {
					emitCallbackResultWrapper(output, publicName, rawName, argumentTypes, callbackResult.name,
						callbackResult.nullable,
						model.documentation.get(fn.name));
				} else if (aggregateResult != null) {
					emitAggregateResultWrapper(output, publicName, rawName, argumentTypes, aggregateResult.name,
						model.documentation.get(fn.name));
				}
				var byteIndex = projectedFunction.byteSliceName == null ? null : byteArrayParameter(parameters);
				if (byteIndex != null) {
					var byteWrapperResult = hasOutputs ? outputWrapperResult(publicName, parameters, resultType, abi,
						profile) : ownedHandleResult == null ? aggregateResult == null
						? resultType : aggregateResult.name : ownedHandleResult;
					emitByteSliceWrapper(output, fn.name, publicName, parameters, argumentTypes, resultType,
						byteWrapperResult, abi, byteIndex, profile);
				}
				if (projectedFunction.checked != null)
					emitCheckedResultWrapper(output, model, fn.name, publicName, parameters, argumentTypes,
						projectedFunction.checked, abi, profile);
				var spanInputs = spanCompanionInputs(fn.semantics);
				if (spanInputs != null)
					emitSpanCompanion(output, library, fn.symbol, signature, fn.blocking, fn.name, publicName,
						parameters,
						argumentTypes, resultType, fn.result, spanInputs, abi,
						profile);
			}
		var source = output.toString();
		if (moduleKind == "types" && splitTypes)
			source = StringTools.replace(source, '${profile.packageName}.${profile.typeModule}.', "");
		return source;
	}

	static inline function emitDocumentation(output:StringBuf, model:HxiInterface, name:String, indent:String = ""):Void
		emitDocumentationValue(output, model.documentation.get(name), indent);

	static function emitDocumentationValue(output:StringBuf, documentation:Null<HxiDocumentation>,
			indent:String = ""):Void {
		if (documentation == null || documentation.raw.length == 0)
			return;
		if (indent.length == 0)
			output.add(documentation.source);
		else if (indent == "\t")
			output.add(documentation.indentedSource);
		else {
			output.add(indent + "/**\n");
			for (line in documentation.lines)
				output.add(indent + " *" + (line.length == 0 ? "" : " " + line) + "\n");
			output.add(indent + " */\n");
		}
	}

	public static inline function isOmitted(omitted:Null<Map<String, Bool>>, name:String):Bool
		return omitted != null && omitted.get(name) == true;

	public static function resultErrorProjection(type:HxiType,
			profile:Null<HxiProjectionProfile>):Null<HxiResultErrorProjection>
		return if (profile == null) null else switch type {
			case Named(name): profile.resultPolicies.get(name);
			case _: null;
		};

	static function emitCheckedResultWrapper(output:StringBuf, model:HxiInterface, nativeName:String, publicName:String,
			parameters:Array<compiler.ffi.HxiModel.HxiParameter>, rawArgumentTypes:Array<String>,
			planned:ProjectedCheckedFunction, abi:HxiAbi,
			profile:HxiProjectionProfile):Void {
		var policy = planned.policy;
		var queriedCounts = queriedCountParameters(parameters),
			arrayCounts:Map<String, String> = [],
			arguments:Array<String> = [],
			callArguments:Array<String> = [];
		for (parameter in parameters)
			switch parameter.direction {
				case InArray(count):
					arrayCounts.set(count, parameter.name);
				case _:
			}
		for (index in 0...parameters.length) {
			var parameter = parameters[index];
			switch parameter.direction {
				case In:
					if (!arrayCounts.exists(parameter.name)) {
						arguments.push('${parameter.name}:${rawArgumentTypes[index]}');
						callArguments.push(parameter.name);
					}
				case InArray(_):
					var argumentType = inputArrayType(parameter.type, abi, profile);
					arguments.push('${parameter.name}:$argumentType');
					callArguments.push(parameter.name);
				case InOut:
					if (!queriedCounts.exists(parameter.name)) {
						var info = outputInfo(parameter, abi, profile);
						arguments.push('${parameter.name}:${info.haxeType}');
						callArguments.push(parameter.name);
					}
				case Out | OutArray(_) | OutBuffer(_):
			}
		}

		var outputFields:Array<{name:String, type:String}> = [for (output in planned.outputs) {
			name: output.parameter, type: output.type
		}],
			statusField = "__result",
			hasOutputs = outputFields.length > 0,
			returnType = planned.returnType,
			returnExpression = if (outputFields.length == 1) '__result.${outputFields[0].name}'
				else if (outputFields.length > 1) "__result" else "",
			resultName = switch nativeFunctionResult(model.declarations, nativeName) {
				case Named(name): name;
				case _: throw new InternalError('Result policy applied to non-enum result for "$nativeName"');
			},
				success = resultSuccessMember(model.declarations, resultName, policy.successValue, profile),
				diagnostic = policy.diagnosticFunction == null
				? "null" : projectedFunctionName(policy.diagnosticFunction,
				profile),
				checkedName = planned.name;

		output.add('/** Calls $publicName and throws what the failure function of its result policy gives when its result is not successful. */\n');
		output.add('function $checkedName(${arguments.join(", ")}):$returnType {\n');
		output.add('\tvar __result = $publicName(${callArguments.join(", ")});\n');
		if (hasOutputs) {
			output.add('\tvar __status = __result.status;\n');
			statusField = "__status";
		}
		output.add('\tif ($statusField != ${enumTypeName(resultName, profile)}.$success) {\n');
		if (policy.diagnosticFunction != null)
			output.add('\t\tvar __diagnostic = $diagnostic();\n');
		output.add('\t\tthrow ${policy.failure}($statusField, "${escape(publicName)}", ${policy.diagnosticFunction == null ? "null" : "__diagnostic"});\n');
		output.add('\t}\n');
		if (hasOutputs)
			output.add('\treturn $returnExpression;\n');
		output.add('}\n');
	}

	static function nativeFunctionResult(declarations:Array<HxiDeclaration>, name:String):HxiType {
		for (declaration in declarations)
			switch declaration {
				case Function(functionName, _, result, _, _, _, _, _) if (functionName == name):
					return result;
				case _:
			}
		throw new InternalError('Missing HXI function "$name"');
	}

	static function resultSuccessMember(declarations:Array<HxiDeclaration>, enumName:String, nativeValue:String,
			profile:HxiProjectionProfile):String {
		for (declaration in declarations)
			switch declaration {
				case Enumeration(name, _, _, values, _) if (name == enumName):
					var prefix = enumValuePrefix(values, profile, name);
					for (value in values)
						if (value.name == nativeValue)
							return enumValueName(value.name, prefix, name, profile);
				case _:
			}
		throw new InternalError('Missing success enum value "$enumName.$nativeValue"');
	}

	public static function hasOutput(parameters:Array<compiler.ffi.HxiModel.HxiParameter>):Bool {
		for (parameter in parameters)
			if ((switch (parameter.direction) {
				case In: false;
				default: true;
			}))
				return true;
		return false;
	}

	public static function hasGeneratedOutputResult(parameters:Array<compiler.ffi.HxiModel.HxiParameter>,
			result:compiler.ffi.HxiModel.HxiType):Bool {
		var outputCount = 0,
			queriedCounts = queriedCountParameters(parameters);
		for (parameter in parameters)
			switch parameter.direction {
				case InOut if (queriedCounts.exists(parameter.name)):
				case Out | InOut | OutBuffer(_) | OutArray(_):
					outputCount++;
				case In | InArray(_):
			}
		var isVoid = switch result {
			case Primitive("void"): true;
			case _: false;
		};
		return outputCount > 1 || (outputCount == 1 && !isVoid);
	}

	static inline function outputArrayType():String
		return "Array<Null<String>>";

	static function pointerOwnershipName(value:HxiOwnership):String
		return switch value {
			case Unspecified: "unspecified";
			case Borrowed: "borrowed";
			case Owned(_): "owned";
		};

	static function ownershipRelease(value:HxiOwnership):Null<String>
		return switch value {
			case Owned(release): release;
			case Borrowed | Unspecified: null;
		};

	static function ownedValueHandleType(type:HxiAbiValue, disposition:HxiHandleDisposition,
			profile:HxiProjectionProfile):Null<String> {
		return switch disposition {
			case Owned:
				switch type {
					case HandleValue(name): ownedTypeName(name, profile);
					case _: throw new InternalError("Validated owned HXI value handle did not classify as a handle");
				}
			case Unspecified:
				null;
		};
	}

	/**
	 * The scalar outputs of a function that cross, on HashLink, as pointers into the caller's frame (decision 9b): each
	 * out or in-out value that is not a structure or a pointer, in a function with no queried output.
	 */
	static function frameOutputs(parameters:Array<compiler.ffi.HxiModel.HxiParameter>, abi:HxiAbi,
			profile:HxiProjectionProfile):Array<Int> {
		for (parameter in parameters)
			switch parameter.direction {
				case OutBuffer(_) | OutArray(_): return [];
				case _:
			}
		var indices = [], queried = queriedCountParameters(parameters);
		for (index in 0...parameters.length) {
			var parameter = parameters[index];
			switch parameter.direction {
				case Out | InOut if (!queried.exists(parameter.name)):
					var info = outputInfo(parameter, abi, profile);
					if (!info.structure && !info.opaquePointer && structAccess(info.code) != null)
						indices.push(index);
				case _:
			}
		}
		return indices;
	}

	/** The type a frame output's slot is viewed as: eight bytes, read at the output's width. */
	static function frameView(code:Int):String
		return switch code {
			case 7 | 8: "haxe.Int64";
			case 10: "Float";
			case _: "Int";
		};

	/** Reads frame output `local`, of type code `code`, as the value `__hxi_struct_get` gives. */
	static function frameRead(local:String, code:Int):String
		return switch code {
			case 1: '(($local.load() << 24) >> 24)';
			case 2: '($local.load() & 0xFF)';
			case 3: '(($local.load() << 16) >> 16)';
			case 4: '($local.load() & 0xFFFF)';
			case 9: '__hxi_frame_f32($local)';
			case 15: '($local.load() != 0)';
			case _: '$local.load()';
		};

	static function outputInfo(parameter:compiler.ffi.HxiModel.HxiParameter, abi:HxiAbi,
			profile:HxiProjectionProfile):{
				haxeType:String,
				rawHaxeType:String,
				code:Int,
				size:Int,
				alignment:Int,
				structure:Bool,
				handle:Bool,
				flagsMask:Null<String>,
				enumDecoder:Null<String>,
				ownedValueHandle:Bool,
				opaquePointer:Bool,
				nullable:Bool,
				owned:Bool
			} {
		var element = switch parameter.type {
			case Pointer(value): value;
			case _: throw new InternalError("HXI output parameters require a pointer type");
		};
		var classified = abi.classify(element),
			projected = project(classified, false, profile);
		if (projected == null)
			throw new InternalError("HXI output parameter has an unsupported pointee type");
		return switch classified {
			case AggregateValue(name, size, alignment): {
				haxeType: projectedTypeName(name, profile),
				rawHaxeType: projectedTypeName(name, profile),
				code: 12,
				size: size,
				alignment: alignment,
				structure: true,
				handle: false,
				flagsMask: null,
				enumDecoder: null,
				ownedValueHandle: false,
				opaquePointer: false,
				nullable: false,
				owned: false
			};
			case HandleValue(name):
				var ownedValueHandle = parameter.handleDisposition == Owned,
					projectedName = projectedTypeName(name, profile),
					haxeName = ownedValueHandle ? ownedTypeName(name, profile) : projectedName;
				{
					haxeType:haxeName,
						rawHaxeType:projectedName,
						code:projected.code,
						size:4,
						alignment:4,
						structure:false,
						handle:true,
						flagsMask:null,
						enumDecoder:null,
						ownedValueHandle:ownedValueHandle,
						opaquePointer:false,
						nullable:false,
						owned:false
				};
			case IntegerValue(_, _) | EnumerationValue(_, _, _) | Boolean32Value | FloatValue(_):
				var size = structSize(projected.code);
				if (size == 0)
					throw new InternalError("HXI output parameter has an unsupported scalar type");
				{
					haxeType:projected.haxeType,
						rawHaxeType:projected.haxeType,
						code:projected.code,
						size:size,
						alignment:size,
						structure:false,
						handle:false,
						flagsMask:nativeFlagsMask(classified, abi),
						enumDecoder:nativeEnumDecoder(classified, abi, profile),
						ownedValueHandle:false,
						opaquePointer:false,
						nullable:false,
						owned:false
				};
			case PointerValue(_, nullable, opaquePointee, _) if (opaquePointee != null):
				var owned = switch parameter.ownership {
					case Owned(_): true;
					case Borrowed: false;
					case Unspecified: throw new InternalError('Opaque pointer output parameter "${parameter.name}" requires an ownership contract');
				}, typeName = owned ? ownedTypeName(opaquePointee, profile) : projectedTypeName(opaquePointee, profile);
				{
					haxeType:nullable ? 'Null<$typeName>' : typeName,
						rawHaxeType:nullable ? 'Null<${projectedTypeName(opaquePointee, profile)}>'
						: projectedTypeName(opaquePointee, profile),
						code:11,
						size:Std.int(abi.pointerBits / 8),
						alignment:Std.int(abi.pointerBits / 8),
						structure:false,
						handle:false,
						flagsMask:null,
						enumDecoder:null,
						ownedValueHandle:false,
						opaquePointer:true,
						nullable:nullable,
						owned:owned
				};
			case _: throw new InternalError("HXI output parameters currently support scalar, fixed-structure, and typed opaque-pointer pointees");
		};
	}

	static function pointerFreeOutput(type:compiler.ffi.HxiModel.HxiType,
			declarations:Map<String, HxiDeclaration>):Bool {
		var pointee = switch type {
			case Pointer(value): value;
			case _: return false;
		};
		return pointerFreeValue(pointee, declarations, []);
	}

	static function pointerFreeValue(type:compiler.ffi.HxiModel.HxiType, declarations:Map<String, HxiDeclaration>,
			visiting:Map<String, Bool>):Bool {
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

	static function emitOwnedHandleResultWrapper(output:StringBuf, publicName:String, rawName:String,
			argumentTypes:Array<String>, ownedType:String,
			documentation:Null<HxiDocumentation>):Void {
		var arguments = [for (index in 0...argumentTypes.length) 'arg$index:${argumentTypes[index]}'],
			callArguments = [for (index in 0...argumentTypes.length) 'arg$index'];
		emitDocumentationValue(output, documentation);
		output.add('function $publicName(${arguments.join(", ")}):$ownedType return $ownedType.adopt($rawName(${callArguments.join(", ")}));\n');
	}

	/**
		The element types of the counted input arrays of a function that can take
		them as NativeSpans, by parameter index: one with plain or structure
		inputs and at least one array of fixed-layout scalars, returning a plain
		value. Null for any other function.
	**/
	public static function spanCompanionInputs(semantics:compiler.ffi.HxiSemantics
		.HxiSemanticFunction):Null<Map<Int, String>> {
		switch semantics.result {
			case PlainValue(VoidValue | IntegerValue(_, _) | EnumerationValue(_, _,
				_) | FloatValue(_) | Boolean32Value | HandleValue(_)):
			case _:
				return null;
		}
		var inputs:Map<Int, String> = [], any = false;
		for (index in 0...semantics.parameters.length)
			switch semantics.parameters[index].kind {
				case InputValue(PointerValue(_, _, _, structure)) if (structure != null):
				case InputValue(PointerValue(_, _, _, _) | Utf8Value(_) | CallbackValue(_, _, _, _)):
					return null;
				case InputValue(_):
				case InputArray(element, _):
					// Arrays of other values (records, strings) stay managed arrays, copied as usual.
					var type = spanElementType(element);
					if (type != null) {
						inputs.set(index, type);
						any = true;
					}
				case InputBytes(_):
					inputs.set(index, "UInt8");
					any = true;
				case _:
					return null;
			}
		return any ? inputs : null;
	}

	/**
		`<name>_span`: the function with its counted input arrays passed as
		NativeSpans, read by native code in place for the call. Each count is the
		length of its span; spans sharing a count must have equal lengths.
	**/
	/** The binding of a C function's extern: its library, symbol and signature, and `@:nonBlocking` unless it is `blocking`. */
	static function emitCNative(output:StringBuf, library:String, symbol:String, signature:String, blocking:Bool):Void {
		output.add('@:cNative("${escape(library)}", "${escape(symbol)}", "$signature")\n');
		if (!blocking)
			output.add('@:nonBlocking\n');
	}

	static function emitSpanCompanion(output:StringBuf, library:String, symbol:String, signature:String, blocking:Bool,
			nativeName:String, publicName:String,
			parameters:Array<HxiParameter>, rawArgumentTypes:Array<String>, resultType:String, resultAbi:HxiAbiValue,
			spanInputs:Map<Int, String>, abi:HxiAbi,
			profile:HxiProjectionProfile):Void {
		// Each count is the length of the first array it counts: a span's length() or an array's length.
		var counts:Map<String, String> = [],
			rawName = '__hxi_span_$nativeName',
			arguments:Array<String> = [],
			callArguments:Array<String> = [],
			checks:Array<String> = [];
		for (index in 0...parameters.length)
			switch parameters[index].direction {
				case InArray(count):
					var name = parameters[index].name,
						length = spanInputs.exists(index) ? '$name.length()' : '$name.length',
						shared = counts.get(count);
					if (spanInputs.exists(index))
						checks.push('\tif (!$name.isOpen()) throw "HXI span argument $name is closed";\n');
					if (shared != null)
						checks.push('\tif ($length != $shared) throw "HXI arrays sharing a count must have equal lengths";\n');
					else
						counts.set(count, length);
				case _:
			}
		for (index in 0...parameters.length) {
			var parameter = parameters[index],
				counted = counts.get(parameter.name);
			if (spanInputs.exists(index)) {
				arguments.push('${parameter.name}:runtime.memory.NativeSpan<${spanInputs.get(index)}>');
				callArguments.push('${parameter.name}.data()');
			} else if (parameter.direction.match(InArray(_))) {
				arguments.push('${parameter.name}:${inputArrayType(parameter.type, abi, profile)}');
				for (line in inputArraySetup(parameter, abi, profile))
					checks.push('\t$line\n');
				callArguments.push(inputArrayNativeValue(parameter));
			} else if (counted != null) {
				var limit = unsignedCountLimit(parameter.type, abi);
				if (limit != null)
					checks.push('\tif ($counted > $limit) throw "HXI array exceeds its count range";\n');
				callArguments.push(arrayCountValue(parameter.type, counted, abi));
			} else {
				arguments.push('${parameter.name}:${rawArgumentTypes[index]}');
				callArguments.push(parameter.name);
			}
		}
		emitCNative(output, library, symbol, signature, blocking);
		output.add('extern function $rawName(');
		output.add([
			for (index in 0...rawArgumentTypes.length)
				'arg$index:${spanInputs.exists(index) ? 'runtime.memory.RawPtr<${spanInputs.get(index)}>' : rawArgumentTypes[index]}'
		].join(", "));
		output.add('):$resultType;\n');
		output.add('/** Calls $publicName with its numeric arrays read in place from native spans, without copying them. */\n');
		output.add('function ${publicName}_span(${arguments.join(", ")}):$resultType {\n');
		for (check in checks)
			output.add(check);
		var call = '$rawName(${callArguments.join(", ")})',
			mask = nativeFlagsMask(resultAbi, abi),
			decoder = nativeEnumDecoder(resultAbi, abi, profile);
		if (mask != null)
			call = nativeFlagsRead(resultType, resultType == "haxe.Int64" ? call : '$call.rawValue', mask,
				switch resultAbi {
					case EnumerationValue(_, 64, _): true;
					default: false;
				});
		else if (decoder != null)
			call = '$decoder($call.rawValue)';
		output.add('\t${resultType == "Void" ? "" : "return "}$call;\n');
		output.add('}\n');
	}

	/** A @span result: the borrowed address and its count function's element count, as a NativeSpan. */
	static function emitSpanResultWrapper(output:StringBuf, publicName:String, rawName:String,
			argumentTypes:Array<String>, element:String, countName:String,
			pointerBits:Int, documentation:Null<HxiDocumentation>):Void {
		var arguments = [for (index in 0...argumentTypes.length) 'arg$index:${argumentTypes[index]}'],
			callArguments = [for (index in 0...argumentTypes.length) 'arg$index'].join(", "),
			spanType = 'runtime.memory.NativeSpan<$element>';
		emitDocumentationValue(output, documentation);
		output.add('function $publicName(${arguments.join(", ")}):$spanType {\n');
		output.add('\tvar __data = $rawName($callArguments);\n');
		if (pointerBits == 64) {
			output.add('\tvar __count = $countName($callArguments);\n');
			output.add('\tif (haxe.Int64.compare(__count, haxe.Int64.ofInt(0)) < 0 || haxe.Int64.compare(__count, haxe.Int64.ofInt(2147483647)) > 0) throw "HXI span count exceeds the Int range";\n');
			output.add('\treturn new $spanType(__data, haxe.Int64.toInt(__count));\n');
		} else {
			output.add('\tvar __count = $countName($callArguments);\n');
			output.add('\tif (__count < 0) throw "HXI span count exceeds the Int range";\n');
			output.add('\treturn new $spanType(__data, __count);\n');
		}
		output.add('}\n');
	}

	/**
		The Haxe type a NativeSpan holds a native value as, of the value's own
		size: native scalar types below 32 bits, `Int`, `haxe.Int64`, `Float32`,
		and `Float`. Null for values a span cannot hold. A `readable` span is
		read element by element from Haxe, which native scalar types cannot be
		returned to yet, so it holds only `Int`, `haxe.Int64`, and `Float`.
	**/
	public static function spanElementType(value:HxiAbiValue, readable:Bool = false):Null<String>
		return if (readable) switch value {
			case IntegerValue(32, _) | EnumerationValue(_, 32, _): "Int";
			case IntegerValue(64, _) | EnumerationValue(_, 64, _): "haxe.Int64";
			case FloatValue(64): "Float";
			case _: null;
		} else switch value {
			case IntegerValue(8, sign) | EnumerationValue(_, 8, sign): sign == Signed ? "Int8" : "UInt8";
			case IntegerValue(16, sign) | EnumerationValue(_, 16, sign): sign == Signed ? "Int16" : "UInt16";
			case IntegerValue(32, _) | EnumerationValue(_, 32, _): "Int";
			case IntegerValue(64, _) | EnumerationValue(_, 64, _): "haxe.Int64";
			case FloatValue(32): "Float32";
			case FloatValue(64): "Float";
			case _: null;
		};

	static function emitAggregateResultWrapper(output:StringBuf, publicName:String, rawName:String,
			argumentTypes:Array<String>, structureType:String,
			documentation:Null<HxiDocumentation>):Void {
		var arguments = [for (index in 0...argumentTypes.length) 'arg$index:${argumentTypes[index]}'],
			callArguments = [for (index in 0...argumentTypes.length) 'arg$index'];
		emitDocumentationValue(output, documentation);
		output.add('function $publicName(${arguments.join(", ")}):$structureType return $structureType.__hxi_attach($rawName(${callArguments.join(", ")}));\n');
	}

	static function callbackResultType(value:HxiAbiValue, profile:Null<HxiProjectionProfile>):Null<{
		name:String,
		nullable:Bool
	}>
		return switch value {
			case CallbackValue(name, _, _, nullable): {
				name: projectedTypeName(name, profile) + "Callback",
				nullable: nullable
			};
			case _: null;
		};

	static function emitCallbackResultWrapper(output:StringBuf, publicName:String, rawName:String,
			argumentTypes:Array<String>, callbackType:String,
			nullable:Bool, documentation:Null<HxiDocumentation>):Void {
		var arguments = [for (index in 0...argumentTypes.length) 'arg$index:${argumentTypes[index]}'],
			callArguments = [for (index in 0...argumentTypes.length) 'arg$index'];
		emitDocumentationValue(output, documentation);
		var resultType = nullable ? 'Null<$callbackType>' : callbackType,
			conversion = nullable ? '__pointer == null ? null : $callbackType.fromNative(__pointer)'
				: '$callbackType.fromNative(__pointer)';
		output.add('function $publicName(${arguments.join(", ")}):$resultType { var __pointer = $rawName(${callArguments.join(", ")}); return $conversion; }\n');
	}

	/**
		The typed wrapper for a function with directed parameters. Scalar,
		structure and handle slots, fixed-capacity typed arrays and queried
		outputs (byte buffers and arrays sized by an @inout count) can be mixed
		freely. Queried outputs follow one protocol: without @initial_capacity
		the function is called once with null storage and zero capacities to
		learn the sizes, then again to fill them; with it the first call gets
		storage of that capacity and the second happens only when some output
		reported more than it was given.
	**/
	static function emitOutputWrapper(output:StringBuf, nativeName:String, publicName:String,
			parameters:Array<compiler.ffi.HxiModel.HxiParameter>,
			rawArgumentTypes:Array<String>, resultType:String, abi:HxiAbi, profile:HxiProjectionProfile, library:String,
			nativeSymbol:String,
			signature:String, pointerOwnedSlotHelper:String, documentation:Null<HxiDocumentation>, moduleName:String,
			frame:Array<Int>, ?ownedHandleResult:String,
			?aggregateResultType:String, ?nativeResultMask:String, nativeResultWide:Bool = false,
			?nativeResultDecoder:String):Void {
		var arguments:Array<String> = [],
			queryArguments:Array<String> = [],
			callArguments:Array<String> = [],
			setup:Array<String> = [],
			reads:Array<String> = [],
			values:Array<{
				name:String,
				type:String,
				expression:String
			}> = [],
			queries:Array<QueriedOutput> = [];
		var arrayCounts:Map<String, String> = [],
			queriedCounts = queriedCountParameters(parameters);
		for (parameter in parameters)
			switch parameter.direction {
				case InArray(count):
					var previous = arrayCounts.get(count);
					if (previous != null)
						setup.push('if ($previous.length != ${parameter.name}.length) throw "HXI arrays sharing a count must have equal lengths";');
					var countParameter:HxiParameter = Lambda.find(parameters, value -> value.name == count),
						countLimit = unsignedCountLimit(countParameter.type, abi);
					if (countLimit != null)
						setup.push('if (${parameter.name}.length > $countLimit) throw "HXI input array count does not fit its native integer type";');
					arrayCounts.set(count, parameter.name);
				case _:
			}
		function pass(value:String):Void {
			queryArguments.push(value);
			callArguments.push(value);
		}
		for (index in 0...parameters.length) {
			var parameter = parameters[index];
			switch parameter.direction {
				case In:
					var arrayName = arrayCounts.get(parameter.name);
					if (arrayName == null) {
						arguments.push('${parameter.name}:${rawArgumentTypes[index]}');
						pass(parameter.name);
					} else
						pass(arrayCountValue(parameter.type, '$arrayName.length', abi));
				case InArray(_):
					var bytes = isByteArray(parameter.type);
					if (bytes) {
						arguments.push('${parameter.name}:std.bytes.Bytes');
						pass(parameter.name);
					} else {
						arguments.push('${parameter.name}:${inputArrayType(parameter.type, abi, profile)}');
						for (statement in inputArraySetup(parameter, abi, profile))
							setup.push(statement);
						pass(inputArrayNativeValue(parameter));
					}
				case InOut if (queriedCounts.exists(parameter.name)):
					pass('__out_${parameter.name}');
				case Out | InOut:
					var info = outputInfo(parameter, abi, profile),
						local = "__out_" + parameter.name;
					if ((switch (parameter.direction) {
						case InOut: true;
						default: false;
					}))
						arguments.push('${parameter.name}:${info.haxeType}');
					var inOut = parameter.direction.match(InOut),
						inFrame = frame.indexOf(index) >= 0;
					var nativeValue = info.handle
						|| (info.flagsMask != null || info.enumDecoder != null)
						&& info.haxeType != "haxe.Int64" ? '${parameter.name}.rawValue' : info.code == 15
						? '(${parameter.name} ? 1 : 0)' : parameter.name;
					if (info.structure)
						setup.push('var $local:${info.haxeType} = ${inOut ? parameter.name : "new " + info.haxeType + "()"};');
					else if (inFrame) {
						// Eight bytes in this frame, zeroed or seeded, of which C writes the output's width.
						var view = frameView(info.code),
							zero = view == "haxe.Int64" ? "haxe.Int64.make(0, 0)" : view == "Float" ? "0.0" : "0";
						setup.push('#if wasm');
						setup.push('var $local = std.bytes.Bytes.alloc(${info.size});');
						if (inOut)
							setup.push('__hxi_struct_set${structAccess(info.code)}($local, 0, $nativeValue);');
						setup.push('#else');
						setup.push('var $local:runtime.memory.RawPtr<$view> = runtime.memory.RawPtr.frameBytes(8);');
						setup.push(inOut ? (info.code == 9 ? '__hxi_frame_set_f32($local, $nativeValue);'
							: '$local.store(${info.size < 4 ? '($nativeValue) & ${info.size == 1 ? "0xFF" : "0xFFFF"}' : nativeValue});')
							: '$local.store($zero);');
						setup.push('#end');
					} else {
						setup.push('var $local = std.bytes.Bytes.alloc(${info.size});');
						if (inOut)
							setup.push('__hxi_struct_set${structAccess(info.code)}($local, 0, $nativeValue);');
					}
					pass(local);
					var expression = if (info.opaquePointer) {
						if (info.owned) {
							if (parameter.handleDisposition == Owned)
								throw new InternalError('Owned value handle output parameter "${parameter.name}" cannot use pointer output storage');
							var release = switch parameter.ownership {
								case Owned(symbol): symbol;
								case Borrowed | Unspecified: "";
							};
							'$pointerOwnedSlotHelper($local, 0, "${escape(library)}", "${escape(nativeSymbol)}", "${escape(signature)}", "${escape(release)}", ${info.nullable})';
						} else
							'__hxi_struct_get_pointer($local, 0, ${info.nullable})';
					} else
						info.structure ? local : frame.indexOf(index) >= 0
							? '(#if wasm ${info.code == 15 ? '__hxi_struct_get${structAccess(info.code)}($local, 0) != 0' : '__hxi_struct_get${structAccess(info.code)}($local, 0)'} #else ${frameRead(local, info.code)} #end)'
							: info.code == 15 ? '__hxi_struct_get${structAccess(info.code)}($local, 0) != 0'
							: '__hxi_struct_get${structAccess(info.code)}($local, 0)';
					if (info.handle) {
						expression = 'cast($expression, ${info.rawHaxeType})';
						if (info.ownedValueHandle)
							expression = '${info.haxeType}.adopt($expression)';
					} else if (info.opaquePointer)
						expression = 'cast($expression, ${info.haxeType})';
					else if (info.flagsMask != null)
						expression = nativeFlagsRead(info.haxeType, expression, info.flagsMask, info.size == 8);
					else if (info.enumDecoder != null)
						expression = '${info.enumDecoder}($expression)';
					values.push({
						name: parameter.name,
						type: info.haxeType,
						expression: expression
					});
				case OutBuffer(size):
					queries.push({
						name: parameter.name,
						count: size,
						initialCapacity: initialCapacity(parameter),
						stride: 1,
						buffer: true,
						strings: false,
						element: null
					});
					pass('__out_${parameter.name}');
					values.push({name: parameter.name, type: "std.bytes.Bytes", expression: '__out_${parameter.name}'});
				case OutArray(count) if (queriedCounts.exists(count)):
					var strings = utf8ArrayPointer(parameter.type),
						element = strings ? null : arrayElementInfo(parameter.type, abi, profile);
					queries.push({
						name: parameter.name,
						count: count,
						initialCapacity: initialCapacity(parameter),
						stride: element == null ? Std.int(abi.pointerBits / 8) : element.size,
						buffer: false,
						strings: strings,
						element: element
					});
					pass('__out_${parameter.name}');
					values.push({
						name: parameter.name,
						type: element == null ? outputArrayType() : 'Array<${element.haxeType}>',
						expression: '__items_${parameter.name}'
					});
				case OutArray(count):
					// Fixed capacity: the count is passed by value, or derived from an input array sharing it.
					var countParameter:HxiParameter = Lambda.find(parameters, value -> value.name == count),
						element = arrayElementInfo(parameter.type, abi, profile),
						countArray = arrayCounts.get(count),
						memoryCountLimit = maxArrayCount(element.size),
						nativeCountLimit = unsignedCountLimit(countParameter.type, abi),
						maxCount = nativeCountLimit == null
							? memoryCountLimit : Std.int(Math.min(memoryCountLimit, nativeCountLimit)),
						capacity = '__capacity_${parameter.name}',
						storage = '__out_${parameter.name}';
					if (countArray != null)
						setup.push('if ($countArray.length > $maxCount) throw "HXI output array count exceeds the 256 MiB safety limit"; var $capacity = $countArray.length;');
					else
						switch abi.classify(countParameter.type) {
							case IntegerValue(64, _):
								setup.push('if (haxe.Int64.compare($count, haxe.Int64.ofInt(0)) < 0 || haxe.Int64.compare($count, haxe.Int64.ofInt($maxCount)) > 0) throw "HXI output array count exceeds the 256 MiB safety limit"; var $capacity = haxe.Int64.toInt($count);');
							case _:
								setup.push('if ($count < 0 || $count > $maxCount) throw "HXI output array count exceeds the 256 MiB safety limit"; var $capacity = $count;');
						}
					setup.push('var $storage:std.bytes.Bytes = __hxi_struct_alloc($capacity == 0 ? 1 : $capacity * ${element.size});');
					setup.push('for (__byte in 0...$storage.length) $storage.set(__byte, 0);');
					pass(storage);
					var items = '__items_${parameter.name}';
					reads.push('var $items:Array<${element.haxeType}> = [];');
					reads.push('for (__index in 0...$capacity) $items.push(${arrayValueRead(element, storage, '__index', moduleName)});');
					values.push({name: parameter.name, type: 'Array<${element.haxeType}>', expression: items});
			}
		}
		var managedResultType = aggregateResultType != null ? aggregateResultType : ownedHandleResult == null
			? resultType : ownedHandleResult,
			direct = resultType == "Void" && values.length == 1,
			resultOnly = values.length == 0;
		var wrapperResult = direct ? values[0].type : resultOnly
			? managedResultType : upperFirst(publicName) + "OutResult";
		if (!direct && !resultOnly) {
			// A value: it comes back in the caller's slots, so a call with outputs allocates no result object (ADR 0017).
			output.add('struct $wrapperResult {\n');
			var fields:Array<{name:String, type:String}> = [];
			if (resultType != "Void")
				fields.push({name: ownedHandleResult == null ? "status" : "result", type: managedResultType});
			for (value in values)
				fields.push({name: value.name, type: value.type});
			for (field in fields)
				output.add('\tpublic var ${field.name}:${field.type};\n');
			output.add('\tpublic function new(${[for (field in fields) field.name + ":" + field.type].join(", ")}) {\n');
			for (field in fields)
				output.add('\t\tthis.${field.name} = ${field.name};\n');
			output.add('\t}\n}\n');
		}
		emitDocumentationValue(output, documentation);
		output.add('function $publicName(${arguments.join(", ")}):$wrapperResult {\n');
		for (statement in setup)
			output.add('\t$statement\n');
		var status = resultType == "Void" ? "" : "__status = ",
			call = frame.length == 0 ? '__hxi_raw_$nativeName(${callArguments.join(", ")})'
				: '#if wasm __hxi_raw_$nativeName(${callArguments.join(", ")}) #else __hxi_frame_$nativeName(${callArguments.join(", ")}) #end';
		if (resultType != "Void")
			output.add('\tvar __status:$resultType;\n');
		if (queries.length > 0) {
			var retry = Lambda.exists(queries, query -> query.initialCapacity > 0);
			for (query in queries) {
				var slot = '__out_${query.count}',
					capacity = '__capacity_${query.name}';
				output.add('\tvar $capacity:Int = ${retry ? query.initialCapacity : 0};\n');
				output.add('\tvar $slot = std.bytes.Bytes.alloc(4);\n');
				output.add('\t__hxi_struct_setI32($slot, 0, $capacity);\n');
				if (retry)
					output.add('\t${queriedStorage(query, true)}\n');
			}
			if (retry) {
				output.add('\t$status$call;\n');
				var overflow = [
					for (query in queries)
						'__hxi_struct_getI32(__out_${query.count}, 0) > __capacity_${query.name}'
				].join(" || ");
				output.add('\tif ($overflow) {\n');
			} else {
				// The size query's result is ignored: many APIs report insufficient capacity there.
				var query = [for (index in 0...queryArguments.length) queryArguments[index]];
				for (queried in queries)
					query[query.indexOf('__out_${queried.name}')] = "null";
				output.add('\t__hxi_raw_$nativeName(${query.join(", ")});\n');
			}
			var indent = retry ? "\t\t" : "\t";
			for (query in queries) {
				var capacity = '__capacity_${query.name}';
				output.add('$indent$capacity = __hxi_struct_getI32(__out_${query.count}, 0);\n');
				output.add('${indent}if ($capacity < 0 || $capacity > ${query.buffer ? 268435456 : maxArrayCount(query.stride)}) throw "${query.buffer ? "HXI output buffer size exceeds the safety limit" : "HXI output array count exceeds the 256 MiB safety limit"}";\n');
				output.add('$indent${queriedStorage(query, !retry)}\n');
				output.add('${indent}__hxi_struct_setI32(__out_${query.count}, 0, $capacity);\n');
			}
			output.add('$indent$status$call;\n');
			if (retry)
				output.add('\t}\n');
			for (query in queries) {
				var capacity = '__capacity_${query.name}',
					length = '__length_${query.name}',
					storage = '__out_${query.name}';
				output.add('\tvar $length:Int = __hxi_struct_getI32(__out_${query.count}, 0);\n');
				output.add('\tif ($length < 0 || $length > $capacity) throw "HXI output ${query.buffer ? "buffer wrote an invalid size" : "array wrote an invalid count"}";\n');
				if (query.buffer)
					output.add('\tif ($length != $storage.length) $storage = __hxi_struct_slice($storage, 0, $length);\n');
				else {
					var items = '__items_${query.name}',
						read = query.strings ? '__hxi_struct_get_utf8($storage, __index * ${query.stride}, true)'
							: arrayValueRead(query.element, storage,
							'__index', moduleName);
					output.add('\tvar $items:${query.element == null ? outputArrayType() : 'Array<${query.element.haxeType}>'} = [];\n');
					output.add('\tfor (__index in 0...$length) $items.push($read);\n');
				}
			}
		} else
			output.add('\t$status$call;\n');
		for (statement in reads)
			output.add('\t$statement\n');
		if (ownedHandleResult != null)
			output.add('\tvar __managed_result = $ownedHandleResult.adopt(__status);\n');
		else if (aggregateResultType != null)
			output.add('\tvar __managed_result = $aggregateResultType.__hxi_attach(__status);\n');
		else if (nativeResultMask != null)
			output.add('\tvar __managed_result = ${nativeFlagsRead(resultType, resultType == "haxe.Int64" ? "__status" : "__status.rawValue", nativeResultMask, nativeResultWide)};\n');
		else if (nativeResultDecoder != null)
			output.add('\tvar __managed_result = $nativeResultDecoder(__status.rawValue);\n');
		if (resultOnly) {
			if (resultType != "Void")
				output.add('\treturn ${ownedHandleResult == null && aggregateResultType == null && nativeResultMask == null && nativeResultDecoder == null ? "__status" : "__managed_result"};\n');
		} else if (direct)
			output.add('\treturn ${values[0].expression};\n');
		else {
			var resultValues:Array<String> = resultType == "Void" ? [] : [
				ownedHandleResult == null && aggregateResultType == null && nativeResultMask == null
					&& nativeResultDecoder == null ? "__status" : "__managed_result"
			];
			for (value in values)
				resultValues.push(value.expression);
			output.add('\treturn new $wrapperResult(${resultValues.join(", ")});\n');
		}
		output.add('}\n');
	}

	/**
		Declares or reassigns a queried output's storage for `__capacity_<name>`:
		a byte buffer always has storage, an array has none at zero capacity.
	**/
	static function queriedStorage(query:QueriedOutput, declare:Bool):String {
		var storage = '__out_${query.name}',
			capacity = '__capacity_${query.name}',
			assign = declare
				? 'var $storage:${query.buffer ? "std.bytes.Bytes" : "Null<std.bytes.Bytes>"} = ' : '$storage = ';
		if (query.buffer)
			return '${assign}std.bytes.Bytes.alloc($capacity);';
		var allocate = query.strings
			? 'std.bytes.Bytes.alloc($capacity * ${query.stride})' : '__hxi_struct_alloc($capacity * ${query.stride})';
		return '$assign$capacity == 0 ? null : $allocate; if ($storage != null) for (__byte in 0...$storage.length) $storage.set(__byte, 0);';
	}

	static function initialCapacity(parameter:HxiParameter):Int {
		var values = parameter.metadata == null ? null : parameter.metadata.get("initial_capacity");
		return values == null || values.length != 1 ? 0 : Std.parseInt(values[0]);
	}

	/** @inout counts of queried outputs (buffers and arrays), mapped to their output. */
	public static function queriedCountParameters(parameters:Array<compiler.ffi.HxiModel.HxiParameter>):Map<String, String> {
		var result:Map<String, String> = [];
		for (parameter in parameters)
			switch parameter.direction {
				case OutBuffer(count):
					var countParameter = Lambda.find(parameters, value -> value.name == count);
					if (countParameter != null && (switch (countParameter.direction) {
						case InOut: true;
						default: false;
					}))
						result.set(count, parameter.name);
				case OutArray(count):
					var countParameter = Lambda.find(parameters, value -> value.name == count);
					if (countParameter != null && (switch (countParameter.direction) {
						case InOut: true;
						default: false;
					}))
						result.set(count, parameter.name);
				case _:
			}
		return result;
	}

	static function emitByteSliceWrapper(output:StringBuf, nativeName:String, publicName:String,
			parameters:Array<compiler.ffi.HxiModel.HxiParameter>,
			rawArgumentTypes:Array<String>, resultType:String, wrapperResult:String, abi:HxiAbi, byteIndex:Null<Int>,
			profile:HxiProjectionProfile):Void {
		if (byteIndex == null)
			return;
		var byteName = parameters[byteIndex].name,
			offsetName = "offset",
			lengthName = "length",
			used:Map<String, Bool> = [];
		for (parameter in parameters)
			used.set(parameter.name, true);
		if (used.exists(offsetName))
			offsetName = byteName + "_offset";
		if (used.exists(lengthName) || offsetName == lengthName)
			lengthName = byteName + "_length";
		var arguments:Array<String> = [],
			callArguments:Array<String> = [],
			arrayCounts:Map<String, String> = [];
		for (parameter in parameters)
			switch parameter.direction {
				case InArray(count):
					arrayCounts.set(count, parameter.name);
				case _:
			}
		for (index in 0...parameters.length) {
			var parameter = parameters[index];
			switch parameter.direction {
				case In:
					if (arrayCounts.get(parameter.name) == null) {
						arguments.push('${parameter.name}:${rawArgumentTypes[index]}');
						callArguments.push(parameter.name);
					}
				case InArray(_):
					if (index == byteIndex) {
						arguments.push('${parameter.name}:std.bytes.Bytes');
						arguments.push('$offsetName:Int');
						arguments.push('$lengthName:Int');
						callArguments.push('std.bytes.Bytes.view(${parameter.name}, $offsetName, $lengthName)');
					} else {
						arguments.push('${parameter.name}:${inputArrayType(parameter.type, abi, profile)}');
						callArguments.push(parameter.name);
					}
				case InOut:
					var info = outputInfo(parameter, abi, profile);
					arguments.push('${parameter.name}:${info.haxeType}');
					callArguments.push(parameter.name);
				case Out:
				case OutArray(_):
					return;
				case OutBuffer(_):
					return;
			}
		}
		output.add('/** Calls $publicName with a validated zero-copy byte slice. */\n');
		output.add('function ${publicName}_slice(${arguments.join(", ")}):$wrapperResult {\n');
		output.add('\tif ($offsetName < 0 || $offsetName > $byteName.length || $lengthName < 0 || $lengthName > $byteName.length - $offsetName) throw "Byte slice is out of bounds";\n');
		output.add('\treturn $publicName(${callArguments.join(", ")});\n');
		output.add('}\n');
	}

	static function outputWrapperResult(name:String, parameters:Array<compiler.ffi.HxiModel.HxiParameter>,
			resultType:String, abi:HxiAbi,
			profile:HxiProjectionProfile):String {
		var count = 0, valueType = "";
		for (parameter in parameters)
			switch parameter.direction {
				case Out | InOut:
					count++;
					if (valueType == "")
						valueType = outputInfo(parameter, abi, profile).haxeType;
				case In | InArray(_) | OutArray(_) | OutBuffer(_):
			}
		return resultType == "Void"
			&& count == 1 ? valueType : count == 0 ? resultType : upperFirst(name) + "OutResult";
	}

	public static function byteArrayParameter(parameters:Array<compiler.ffi.HxiModel.HxiParameter>):Null<Int> {
		var result:Null<Int> = null;
		for (index in 0...parameters.length)
			switch parameters[index].direction {
				case InArray(_) if (isByteArray(parameters[index].type)):
					if (result != null)
						return null;
					result = index;
				case _:
			}
		return result;
	}

	/** An input array of bytes, which Haxe passes as haxe.io.Bytes: u8 elements, or untyped memory counted in bytes. */
	static function isByteArray(type:compiler.ffi.HxiModel.HxiType):Bool
		return switch type {
			case Const(element) | Nullable(element): isByteArray(element);
			case Pointer(element): isByteElement(element) || isVoid(element);
			case _: false;
		};

	static function isVoid(type:compiler.ffi.HxiModel.HxiType):Bool
		return switch type {
			case Const(element): isVoid(element);
			case Primitive("void"): true;
			case _: false;
		};

	static function arrayElementInfo(type:compiler.ffi.HxiModel.HxiType, abi:HxiAbi,
			profile:HxiProjectionProfile):ProjectedArrayElement {
		var elementType = arrayPointeeType(type);
		if (elementType == null)
			throw new InternalError("HXI counted array must use a pointer type");
		var value = abi.classify(elementType),
			projected = project(value, false, profile),
			layout = abi.layout(elementType);
		if (projected == null || layout == null || projected.code == 11)
			throw new InternalError("HXI counted array has an unsupported element type");
		return {
			haxeType: projected.haxeType,
			code: projected.code,
			size: layout.size,
			structure: projected.code == 12,
			flagsMask: nativeFlagsMask(value, abi),
			enumDecoder: nativeEnumDecoder(value, abi, profile)
		};
	}

	static function inputArrayType(type:compiler.ffi.HxiModel.HxiType, abi:HxiAbi,
			profile:HxiProjectionProfile):String {
		if (isByteArray(type))
			return "std.bytes.Bytes";
		if (utf8ArrayPointer(type))
			return "Array<String>";
		return 'Array<${arrayElementInfo(type, abi, profile).haxeType}>';
	}

	static function inputArrayNativeValue(parameter:HxiParameter):String
		return isByteArray(parameter.type) ? parameter.name : '__array_${parameter.name}';

	static function inputArraySetup(parameter:HxiParameter, abi:HxiAbi, profile:HxiProjectionProfile):Array<String> {
		if (isByteArray(parameter.type))
			return [];
		var name = parameter.name;
		if (utf8ArrayPointer(parameter.type)) {
			var pointerSize = Std.int(abi.pointerBits / 8);
			return [
				'if ($name.length > ${maxArrayCount(pointerSize)}) throw "HXI input array exceeds the 256 MiB safety limit"; var __array_$name = __hxi_struct_storage(__hxi_struct_alloc($name.length * $pointerSize)); var __array_roots_$name = __hxi_struct_roots(__array_$name, $name.length + 1); for (__index in 0...$name.length) { var __text = __hxi_struct_utf8_copy($name[__index]); __array_roots_$name[__index + 1] = __text; __hxi_struct_set_borrowed_bytes(__array_$name, __index * $pointerSize, __text); }'
			];
		}
		var element = arrayElementInfo(parameter.type, abi, profile);
		if (element.structure)
			return [
				'if ($name.length > ${maxArrayCount(element.size)}) throw "HXI input array exceeds the 256 MiB safety limit"; var __array_$name = ${element.haxeType}.arrayOf($name);'
			];
		var access = structAccess(element.code),
			value = element.code == 15
				? '$name[__index] ? 1 : 0' : (element.flagsMask != null || element.enumDecoder != null)
				&& element.haxeType != "haxe.Int64" ? '$name[__index].rawValue' : '$name[__index]';
		return [
			'if ($name.length > ${maxArrayCount(element.size)}) throw "HXI input array exceeds the 256 MiB safety limit"; var __array_$name = __hxi_struct_alloc($name.length * ${element.size}); for (__index in 0...$name.length) __hxi_struct_set$access(__array_$name, __index * ${element.size}, $value);'
		];
	}

	static function arrayPointeeType(type:compiler.ffi.HxiModel.HxiType):Null<compiler.ffi.HxiModel.HxiType>
		return switch type {
			case Const(element) | Nullable(element): arrayPointeeType(element);
			case Pointer(element): stripArrayConst(element);
			case _: null;
		};

	static function stripArrayConst(type:compiler.ffi.HxiModel.HxiType):compiler.ffi.HxiModel.HxiType
		return switch type {
			case Const(element): stripArrayConst(element);
			case _: type;
		};

	static function arrayCountValue(countType:compiler.ffi.HxiModel.HxiType, length:String, abi:HxiAbi):String
		return switch abi.classify(countType) {
			case IntegerValue(64, _): 'haxe.Int64.ofInt($length)';
			case _: length;
		};

	static function maxArrayCount(stride:Int):Int
		return Std.int(268435456 / stride);

	static function unsignedCountLimit(type:compiler.ffi.HxiModel.HxiType, abi:HxiAbi):Null<Int>
		return switch abi.classify(type) {
			case IntegerValue(bits, Unsigned) if (bits < 32): (1 << bits) - 1;
			case _: null;
		};

	static function arrayValueRead(element:ProjectedArrayElement, bytes:String, index:String, modelName:String):String {
		var offset = '$index * ${element.size}';
		if (element.structure)
			return '${element.haxeType}.__hxi_attach($modelName.__hxi_struct_slice($bytes, $offset, ${element.size}))';
		var access = structAccess(element.code),
			read = '$modelName.__hxi_struct_get$access($bytes, $offset)';
		if (element.code == 15)
			return '$read != 0';
		if (element.flagsMask != null)
			return nativeFlagsRead(element.haxeType, read, element.flagsMask, element.size == 8);
		if (element.enumDecoder != null)
			return '${element.enumDecoder}($read)';
		return element.haxeType == "Int" || element.haxeType == "Float"
			|| element.haxeType == "haxe.Int64" ? read : 'cast $read';
	}

	static function isByteElement(type:compiler.ffi.HxiModel.HxiType):Bool
		return switch type {
			case Const(element): isByteElement(element);
			case Primitive("void" | "u8"): true;
			case _: false;
		};

	static function int64PartAsInt(value:haxe.Int64):String {
		if (haxe.Int64.compare(value, haxe.Int64.parseString("2147483647")) > 0)
			value = haxe.Int64.sub(value, haxe.Int64.parseString("4294967296"));
		return haxe.Int64.toStr(value);
	}

	public static function upperFirst(value:String):String
		return value.length == 0 ? value : value.charAt(0).toUpperCase() + value.substr(1);

	static function lowerFirst(value:String):String
		return value.length == 0 ? value : value.charAt(0).toLowerCase() + value.substr(1);

	public static function projectedFunctionName(value:String, profile:Null<HxiProjectionProfile>):String {
		if (profile == null)
			return value;
		var mapped = profile.functionNames.get(value);
		if (mapped != null)
			return mapped;
		var stripped = stripPrefix(value, profile.functionPrefix);
		return profile.functionCase == "camel" ? camelCase(stripped) : value;
	}

	/** Returns the runtime signature descriptor used by dynamic native calls. */
	public static function nativeSignature(model:HxiInterface, functionAbi:HxiFunctionAbi):String {
		var declarations:Map<String, HxiDeclaration> = [];
		for (declaration in model.declarations)
			declarations.set(declarationName(declaration), declaration);
		var abi = HxiAbi.forInterface(model),
			aggregateDescriptors:Map<String, String> = [],
			arguments = [
				for (argument in functionAbi.arguments)
					abiDescriptor(argument, declarations, abi, aggregateDescriptors)
			],
			result = abiDescriptor(functionAbi.result, declarations, abi, aggregateDescriptors);
		return callSignature(arguments.join(",") + ">" + result, functionAbi.callConvention);
	}

	public static function projectedConstantName(value:String, profile:Null<HxiProjectionProfile>):String {
		if (profile == null)
			return value;
		var mapped = profile.constantNames.get(value);
		if (mapped != null)
			return mapped;
		var stripped = stripPrefix(value, profile.constantPrefix);
		return profile.constantCase == "camel" ? camelCase(stripped) : value;
	}

	public static function projectedFieldName(typeName:String, value:String,
			profile:Null<HxiProjectionProfile>):String {
		if (profile == null)
			return value;
		var mapped = profile.fieldNames.get(typeName + "." + value);
		return mapped == null ? profile.fieldCase == "camel" ? camelCase(value) : value : mapped;
	}

	public static function scalarPropertyName(name:String, fields:Array<String>):String {
		// Stock Haxe abstracts share one namespace for instance properties and generated helpers.
		var accessor = StringTools.startsWith(name, "get_") || StringTools.startsWith(name, "set_"),
			accessed = accessor ? name.substr(4) : "";
		return isHaxeKeyword(name)
			|| name == "byteSize"
			|| name == "arrayOf"
			|| accessor && Lambda.exists(fields, field -> accessed == field || accessed == field + "_bytes"
			|| accessed == field + "_packed")
			|| StringTools.startsWith(name, "__hxi_") ? '__hxi_field_$name' : name;
	}

	static function stripPrefix(value:String, prefix:Null<String>):String
		return prefix != null && StringTools.startsWith(value, prefix) ? value.substr(prefix.length) : value;

	public static function enumTypeName(value:String, ?profile:HxiProjectionProfile):String {
		if (profile != null) {
			var explicit = profile.enumNames.get(value);
			if (explicit != null)
				return explicit;
		}
		if (profile != null) {
			var mapped = profile.typeNames.get(value);
			if (mapped != null)
				return mapped;
		}
		if (value.indexOf("_") < 0 && value.toLowerCase() != value && value.toUpperCase() != value)
			return value;
		var parts = value.split("_");
		if (profile != null && profile.typePrefix != null && StringTools.startsWith(value, profile.typePrefix))
			parts = value.substr(profile.typePrefix.length).split("_");
		return pascalCase(parts);
	}

	public static function projectedTypeName(value:String, profile:Null<HxiProjectionProfile>):String {
		if (profile == null)
			return value;
		var explicit = profile.typeNames.get(value);
		if (explicit != null)
			return explicit;
		var prefix = profile.typePrefix;
		if (prefix == null || !StringTools.startsWith(value, prefix))
			return value;
		return pascalCase(value.substr(prefix.length).split("_"));
	}

	public static function projectedTypeReferenceName(value:String, profile:Null<HxiProjectionProfile>):String {
		if (profile == null
			|| profile.typeModule == null
			|| profile.packageName == null
			|| profile.typeModule == profile.functionModule)
			return value;
		var genericStart = value.indexOf("<");
		if (genericStart > 0 && StringTools.endsWith(value, ">")) {
			var wrapper = value.substr(0, genericStart),
				inner = value.substring(genericStart + 1, value.length - 1);
			return wrapper + "<" + projectedTypeReferenceName(inner, profile) + ">";
		}
		if (value.indexOf(".") >= 0 || value.length == 0)
			return value;
		var first = value.charAt(0);
		if (first.toUpperCase() != first
			|| value == "Bool"
			|| value == "Float"
			|| value == "Int"
			|| value == "String"
			|| value == "Void")
			return value;
		return profile.packageName + "." + profile.typeModule + "." + value;
	}

	public static function ownedTypeName(value:String, profile:Null<HxiProjectionProfile>):String {
		var projected = projectedTypeName(value, profile),
			separator = projected.lastIndexOf(".");
		return (separator < 0 ? "" : projected.substr(0, separator + 1)) + "Owned" + projected.substr(separator + 1);
	}

	/**
	 * The words every value name starts with, which projected value names drop. When they would be a whole value name (a
	 * single value, or one value naming another's prefix), a configured prefix or else the words the value shares with the
	 * enum's own C name (`nkui_composite_mode` for `NKUI_COMPOSITE_SOURCE_OVER`) are dropped instead.
	 */
	public static function enumValuePrefix(values:Array<HxiEnumValue>, ?profile:HxiProjectionProfile,
			?enumName:String):Array<String> {
		if (values.length == 0)
			return [];
		var prefix = values[0].name.split("_");
		for (index in 1...values.length) {
			var parts = values[index].name.split("_"), length = 0;
			while (length < prefix.length && length < parts.length
				&& prefix[length].toUpperCase() == parts[length].toUpperCase())
				length++;
			prefix = prefix.slice(0, length);
		}
		if (prefix.length == values[0].name.split("_").length && profile != null)
			for (configured in profile.enumValuePrefixes) {
				var configuredParts = configured.split("_");
				if (configuredParts.length != 0 && configuredParts[configuredParts.length - 1].length == 0)
					configuredParts.pop();
				if (configuredParts.length < prefix.length) {
					var matches = true;
					for (index in 0...configuredParts.length)
						if (configuredParts[index].toUpperCase() != prefix[index].toUpperCase())
							matches = false;
					if (matches) {
						prefix = prefix.slice(0, configuredParts.length);
						break;
					}
				}
			}
		if (prefix.length == values[0].name.split("_").length && enumName != null) {
			var typeParts = enumName.split("_"), length = 0;
			while (length < prefix.length - 1 && length < typeParts.length
				&& prefix[length].toUpperCase() == typeParts[length].toUpperCase())
				length++;
			if (length > 0)
				prefix = prefix.slice(0, length);
		}
		return prefix;
	}

	public static function enumValueName(value:String, prefix:Array<String>, ?enumName:String,
			?profile:HxiProjectionProfile):String {
		if (profile != null && enumName != null) {
			var values = profile.enumValueNames.get(enumName);
			if (values != null) {
				var explicit = values.get(value);
				if (explicit != null)
					return explicit;
			}
		}
		var parts = value.split("_"),
			start = prefix.length < parts.length ? prefix.length : 0,
			projected = pascalCase(parts.slice(start));
		if (projected.length == 0)
			projected = pascalCase(parts);
		if (projected.length != 0 && projected.charCodeAt(0) >= "0".code && projected.charCodeAt(0) <= "9".code)
			projected = "Value" + projected;
		return projected;
	}

	static function pascalCase(parts:Array<String>):String {
		var result = "";
		for (part in parts)
			if (part.length != 0) {
				var hasLowerCase = false;
				for (index in 0...part.length) {
					var code = part.charCodeAt(index);
					if (code >= "a".code && code <= "z".code) {
						hasLowerCase = true;
						break;
					}
				}
				var normalized = hasLowerCase ? part : part.toLowerCase();
				result += normalized.charAt(0).toUpperCase() + normalized.substr(1);
			}
		return result;
	}

	static function camelCase(value:String):String {
		var parts = value.split("_");
		if (parts.length == 0)
			return value;
		var first = parts.shift();
		return first.toLowerCase() + pascalCase(parts);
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
				haxeType: "haxe.Int64",
				code: sign == Unsigned ? 8 : 7,
				nativePointer: false,
				nullable: false
			};
			case IntegerValue(bits, sign) if (bits <= 32):
				var unsigned = sign == Unsigned || sign == PlainChar;
				{
					haxeType:"Int",
						nativePointer:false,
						nullable:false,
						code:switch bits {
						case 8: unsigned ? 2 : 1;
						case 16: unsigned ? 4 : 3;
						default: unsigned ? 6 : 5;
					}
				};
			case EnumerationValue(_, 64, sign): {
				haxeType: "haxe.Int64",
				nativePointer: false,
				nullable: false,
				code: sign == Unsigned ? 8 : 7
			};
			case EnumerationValue(name, bits, sign) if (bits <= 32):
				var unsigned = sign == Unsigned || sign == PlainChar;
				{
					haxeType:projectedTypeReferenceName(enumTypeName(name, profile), profile),
						nativePointer:false,
						nullable:false,
						code:switch bits {
						case 8: unsigned ? 2 : 1;
						case 16: unsigned ? 4 : 3;
						default: unsigned ? 6 : 5;
					}
				};
			case CallbackValue(name, _, _, nullable): {
				haxeType: projectedTypeReferenceName(nullable
					? 'Null<${projectedTypeName(name, profile)}Callback>' : projectedTypeName(name, profile)
					+ "Callback", profile),
				code: 11,
				nativePointer: true,
				nullable: false
			};
			case AggregateValue(name, _, _): {
				haxeType: projectedTypeReferenceName(projectedTypeName(name, profile), profile),
				code: 12,
				nativePointer: false,
				nullable: false
			};
			case HandleValue(name): {
				haxeType: projectedTypeReferenceName(projectedTypeName(name, profile), profile),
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
				haxeType: opaquePointee != null ? projectedTypeReferenceName(nullable
					? 'Null<${projectedTypeName(opaquePointee, profile)}>' : projectedTypeName(opaquePointee,
					profile),
					profile) : structure != null ? projectedTypeReferenceName(nullable
					? 'Null<${projectedTypeName(structure, profile)}>' : projectedTypeName(structure,
					profile),
					profile) : (nullable ? "Null<std.bytes.Bytes>" : "std.bytes.Bytes"),
				code: 11,
				nativePointer: opaquePointee != null,
				nullable: nullable
			};
			case _: null;
		};

	/**
	 * The Wasm entry function for one callback type and the Wasm32 C signature native code calls it with.
	 *
	 * The host's function-table entry calls it with the closure's id followed by the C arguments as the Wasm32 C
	 * ABI passes them: scalars as they are, a record holding one scalar as that scalar, other records and structure
	 * pointers as linear addresses, and a record result through a leading address. It converts those to the
	 * callback's Haxe arguments, calls the closure, and records an exception instead of letting it unwind through
	 * native frames. It returns null for callback shapes it cannot convert. The function lives in the functions
	 * module, so it calls that module's helpers unqualified.
	 */
	static function callbackEntry(projectedName:String, name:String, parameters:Array<HxiParameter>,
			result:compiler.ffi.HxiModel.HxiType, abi:HxiAbi,
			declarations:Map<String, HxiDeclaration>, aggregateDescriptors:Map<String, String>,
			?profile:HxiProjectionProfile, userData:Int = -1):Null<{
				source:String,
				signature:String
			}> {
		// The signature is the C function native code calls; the host adds the id when it forwards the call.
		var rawParameters = ["id:Int"],
			letters:Array<String> = [],
			values:Array<String> = [],
			statements:Array<String> = [];
		function recordName(structure:String):String
			return projectedTypeReferenceName(projectedTypeName(structure, profile), profile);
		function structureSize(structure:String):Null<Int>
			return switch declarations.get(structure) {
				case Structure(_, _, _): abi.structLayout(structure).size;
				case _: null;
			};
		for (index in 0...parameters.length) {
			var classified = abi.classify(parameters[index].type),
				argument = 'arg$index';
			if (index == userData) {
				// The closure does not take `user_data` (`nativeCallbackEntry`); the host's table entry carries its id.
				rawParameters.push('$argument:Int');
				letters.push("i");
				continue;
			}
			switch classified {
				case PointerValue(_, _, _, structure) if (structure != null):
					var size = structureSize(structure);
					if (size == null)
						return null;
					rawParameters.push('$argument:Int');
					letters.push("i");
					values.push('($argument == 0 ? null : ${recordName(structure)}.__hxi_attach(__hxi_struct_from_linear($argument, $size)))');
				case PointerValue(_, _, _, _):
					var projected = callbackProject(classified, profile);
					if (projected == null)
						return null;
					rawParameters.push('$argument:Int');
					letters.push("i");
					statements.push('var __pointer$index:${projected.haxeType} = cast __hxi_native_pointer_from_address($argument);');
					values.push('__pointer$index');
				case AggregateValue(structure, size, alignment):
					var single = singleScalarCode(aggregateDescriptor(structure, size, alignment, declarations, abi,
						aggregateDescriptors));
					if (single == null) {
						rawParameters.push('$argument:Int');
						letters.push("i");
						values.push('${recordName(structure)}.__hxi_attach(__hxi_struct_from_linear($argument, $size))');
					} else {
						var scalar = scalarAccess(single);
						if (scalar == null)
							return null;
						rawParameters.push('$argument:${scalar.type}');
						letters.push(scalar.letter);
						statements.push('var __record$index = std.bytes.Bytes.alloc($size); __record$index.${scalar.set}(0, $argument);');
						values.push('${recordName(structure)}.__hxi_attach(__record$index)');
					}
				case Utf8Value(_) | CallbackValue(_, _, _, _):
					return null;
				case _:
					var projected = callbackProject(classified, profile),
						letter = scalarLetter(abiDescriptor(classified, declarations, abi, aggregateDescriptors));
					if (projected == null || letter == null)
						return null;
					rawParameters.push('$argument:${projected.haxeType}');
					letters.push(letter);
					var decoder = nativeEnumDecoder(classified, abi, profile);
					values.push(decoder == null ? argument : '$decoder($argument.rawValue)');
			}
		}
		var call = '__callback(${values.join(", ")})',
			resultLetter:String,
			returnType:String,
			body:String,
			fallback = "";
		switch abi.classify(result, true) {
			case VoidValue:
				resultLetter = "v";
				returnType = "Void";
				body = '$call;';
			case AggregateValue(structure, size, alignment):
				var single = singleScalarCode(aggregateDescriptor(structure, size, alignment, declarations, abi,
					aggregateDescriptors));
				if (single == null) {
					rawParameters.insert(1, '__result:Int');
					letters.insert(0, "i");
					resultLetter = "v";
					returnType = "Void";
					body = '__hxi_struct_to_linear(cast $call, __result, $size);';
				} else {
					var scalar = scalarAccess(single);
					if (scalar == null)
						return null;
					resultLetter = scalar.letter;
					returnType = scalar.type;
					body = 'var __bytes:std.bytes.Bytes = cast $call; return __bytes.${scalar.get}(0);';
					fallback = ' return ${scalar.zero};';
				}
			case PointerValue(_, _, _, _) | Utf8Value(_) | CallbackValue(_, _, _, _):
				return null;
			case classifiedResult:
				var projected = project(classifiedResult, true, profile),
					letter = scalarLetter(abiDescriptor(classifiedResult, declarations, abi, aggregateDescriptors));
				if (projected == null || letter == null)
					return null;
				resultLetter = letter;
				returnType = projected.haxeType;
				body = 'return $call;';
				fallback = ' return cast 0;';
		}
		statements.unshift('var __callback:$projectedName = cast haxeon.wasm.Callbacks.closure(id);');
		return {
			source: '@:expose function __hxi_callback_entry_$name(${rawParameters.join(", ")}):$returnType { try { ${statements.join(" ")} $body } catch (error:Dynamic) haxeon.wasm.Callbacks.fail(id, error);$fallback }\n',
			signature: resultLetter + letters.join("")
		};
	}

	/**
	 * The handle of a callback type native code calls through its entry function (ADR 0017, decision 5). On the VM and HL/C
	 * it is the closure's id in the type's `CallbackTable`, and a function taking it passes the entry and the id as
	 * `user_data`; on Wasm the host makes a table entry bound to the closure, and `user_data` is unused.
	 */
	static function emitEntryCallback(output:StringBuf, module:String, projectedName:String, name:String,
			callbackErrorType:String, entryModule:String, wasmSignature:Null<String>):Void {
		var handle = '${projectedName}Callback';
		output.add('#if wasm\n');
		output.add('abstract $handle(hl.Abstract<"native_callback">) {\n');
		if (wasmSignature == null)
			output.add('\tpublic inline function new(callback:$projectedName) this = throw "HXI callback $name has arguments Wasm cannot pass";\n');
		else
			output.add('\tpublic inline function new(callback:$projectedName) this = haxeon.wasm.Callbacks.create("$entryModule.__hxi_callback_entry_$name", "$wasmSignature", callback);\n');
		output.add('\tpublic inline function close():Bool return haxeon.wasm.Callbacks.close(cast this);\n');
		output.add('\tpublic inline function errorKind():$callbackErrorType return $module.__hxi_callback_error_from_native(haxeon.wasm.Callbacks.errorKind(cast this));\n');
		output.add('\tpublic inline function takeError():Null<std.bytes.Bytes> return haxeon.wasm.Callbacks.takeError(cast this);\n');
		output.add('\t/** The function pointer native code calls. */\n');
		output.add('\tpublic inline function functionPointer():runtime.memory.RawPtr<Dynamic> return $module.__hxi_callback_pointer(this);\n');
		output.add('\t/** The `user_data` native code passes back, which the host\'s table entry does not need. */\n');
		output.add('\tpublic inline function userData():runtime.memory.RawPtr<Dynamic> return cast null;\n');
		output.add('}\n');
		output.add('#else\n');
		output.add('abstract $handle(Int) {\n');
		output.add('\tpublic inline function new(callback:$projectedName) this = $module.__hxi_callbacks_$name.add(callback);\n');
		output.add('\tpublic inline function close():Bool return $module.__hxi_callbacks_$name.remove(this);\n');
		output.add('\tpublic inline function errorKind():$callbackErrorType return $module.__hxi_callback_error_from_native($module.__hxi_callbacks_$name.errorKind(this));\n');
		output.add('\tpublic inline function takeError():Null<std.bytes.Bytes> return $module.__hxi_callbacks_$name.takeError(this);\n');
		output.add('\t/** The function pointer native code calls: the type\'s entry function. */\n');
		output.add('\tpublic inline function functionPointer():runtime.memory.RawPtr<Dynamic> return $module.__hxi_callback_pointer_$name;\n');
		output.add('\t/** The `user_data` native code passes back: the closure\'s id. */\n');
		output.add('\tpublic inline function userData():runtime.memory.RawPtr<Dynamic> return $module.__hxi_word_pointer(this);\n');
		output.add('}\n');
		output.add('#end\n');
	}

	/**
	 * The callback parameter of a function taking one native code calls through its entry function, and the function's
	 * `user_data` that carries the closure's id (ADR 0017, decision 5); null for any other function.
	 */
	static function entryCallbackPair(parameters:Array<HxiParameter>, arguments:Array<HxiAbiValue>, abi:HxiAbi,
			declarations:Map<String, HxiDeclaration>, profile:Null<HxiProjectionProfile>):Null<{
				callback:Int,
				userData:Int
			}> {
		var callback = -1;
		for (index in 0...arguments.length)
			switch arguments[index] {
				case CallbackValue(name, _, _, _):
					if (callback >= 0)
						return null;
					switch declarations.get(name) {
						case Callback(_, callbackParameters, callbackResult, _, _):
							if (nativeCallbackEntry("", name, callbackParameters, callbackResult, abi, declarations,
								profile) == null)
								return null;
						case _:
							return null;
					}
					callback = index;
				case _:
			}
		var userData = userDataIndex(parameters, declarations);
		return callback < 0 || userData < 0 ? null : {callback: callback, userData: userData};
	}

	/** The index of a callback type's `user_data`: its one void pointer parameter, or -1 when it has none or several. */
	static function userDataIndex(parameters:Array<HxiParameter>, declarations:Map<String, HxiDeclaration>):Int {
		var found = -1;
		for (index in 0...parameters.length)
			if (HxiValidator.voidPointer(parameters[index].type, declarations)) {
				if (found >= 0)
					return -1;
				found = index;
			}
		return found;
	}

	/**
	 * The entry function native code calls on the VM and HL/C for one callback type (ADR 0017, decision 5), or null when
	 * the type keeps the runtime's callback bridge. Its parameters are the callback's C parameters; `user_data` carries the
	 * closure's id in the type's `CallbackTable`. It takes scalars, handles and enums besides `user_data`, few enough to
	 * travel in registers on every ABI, since the VM calls it with the C convention its JIT uses for register arguments.
	 * Narrow integers are read by their low bits only, as C leaves the rest of the register unspecified. The entry checks
	 * the thread, leaves the collector's blocking mode for the call, and records an exception instead of letting it unwind
	 * through native frames.
	 */
	static function nativeCallbackEntry(projectedName:String, name:String, parameters:Array<HxiParameter>,
			result:compiler.ffi.HxiModel.HxiType, abi:HxiAbi, declarations:Map<String, HxiDeclaration>,
			?profile:HxiProjectionProfile):Null<String> {
		var userData = userDataIndex(parameters, declarations);
		if (userData < 0)
			return null;
		var rawParameters:Array<String> = [],
			values:Array<String> = [],
			integerRegisters = 0,
			floatRegisters = 0;
		for (index in 0...parameters.length) {
			var argument = 'arg$index';
			if (index == userData) {
				rawParameters.push('$argument:runtime.memory.RawPtr<Dynamic>');
				integerRegisters++;
				continue;
			}
			var classified = abi.classify(parameters[index].type);
			switch classified {
				case IntegerValue(64, _) | EnumerationValue(_, 64, _):
					rawParameters.push('$argument:haxe.Int64');
					var decoder = nativeEnumDecoder(classified, abi, profile);
					values.push(decoder == null ? argument : '$decoder($argument)');
					integerRegisters++;
				case IntegerValue(bits, sign) | EnumerationValue(_, bits, sign) if (bits <= 32):
					rawParameters.push('$argument:Int');
					var value = bits == 32 ? argument : sign == Unsigned || sign == PlainChar
						? '($argument & ${(1 << bits) - 1})' : '(($argument << ${32 - bits}) >> ${32 - bits})';
					var decoder = nativeEnumDecoder(classified, abi, profile);
					values.push(decoder == null ? value : '$decoder($value)');
					integerRegisters++;
				case HandleValue(_):
					var projected = project(classified, false, profile);
					if (projected == null)
						return null;
					rawParameters.push('$argument:${projected.haxeType}');
					values.push(argument);
					integerRegisters++;
				case Boolean32Value:
					rawParameters.push('$argument:Int');
					values.push('$argument != 0');
					integerRegisters++;
				case FloatValue(64):
					rawParameters.push('$argument:Float');
					values.push(argument);
					floatRegisters++;
				case _:
					return null;
			}
		}
		if (integerRegisters > 8 || floatRegisters > 8)
			return null;
		var classifiedResult = abi.classify(result, true);
		var projectedResult = project(classifiedResult, true, profile);
		var fallback:Null<String> = switch classifiedResult {
			case VoidValue: "";
			case IntegerValue(64, _): "0";
			case IntegerValue(bits, _) if (bits <= 32): "0";
			case FloatValue(64): "0.0";
			case HandleValue(_): "cast 0";
			case _: null;
		};
		if (fallback == null || projectedResult == null)
			return null;
		var returnType = projectedResult.haxeType;
		var call = '__callback(${values.join(", ")})',
			returns = returnType != "Void",
			table = '__hxi_callbacks_$name';
		return 'function __hxi_callback_entry_$name(${rawParameters.join(", ")}):$returnType {'
			+ ' var __id = __hxi_pointer_word(arg$userData);'
			+ ' var __levels = __hxi_callback_enter($table.thread(__id));'
			+ ' if (__levels < 0) { $table.calledOnWrongThread(__id); return${returns ? " " + fallback : ""}; }'
			+ (returns ? ' var __result:$returnType = $fallback;' : "")
			+ ' try { var __callback:Null<$projectedName> = $table.closure(__id); if (__callback != null) ${returns ? "__result = " : ""}$call; }'
			+ ' catch (error:Dynamic) $table.fail(__id, error);'
			+ ' __hxi_callback_leave(__levels);'
			+ (returns ? ' return __result;' : "")
			+ ' }\n';
	}

	/** The element code of a record descriptor `{size;align;elements}` with exactly one element. */
	static function singleScalarCode(descriptor:String):Null<String> {
		if (!StringTools.startsWith(descriptor, "{") || !StringTools.endsWith(descriptor, "}"))
			return null;
		var parts = descriptor.substring(1, descriptor.length - 1).split(";");
		return parts.length == 3 && parts[2].indexOf(",") < 0 && parts[2].indexOf("{") < 0 ? parts[2] : null;
	}

	/** The Wasm value letter a scalar descriptor code travels as in the Wasm32 C ABI. */
	static function scalarLetter(code:String):Null<String>
		return switch code {
			case "1" | "2" | "3" | "4" | "5" | "6" | "11" | "13" | "14": "i";
			case "7" | "8": "j";
			case "9": "f";
			case "10": "d";
			case _: null;
		};

	/** The Haxe type, Wasm letter, zero and haxe.io.Bytes accessors for a record's single scalar element. */
	static function scalarAccess(code:String):Null<{
		type:String,
		letter:String,
		zero:String,
		get:String,
		set:String
	}>
		return switch code {
			case "2": {
				type: "Int",
				letter: "i",
				zero: "0",
				get: "get",
				set: "set"
			};
			case "4": {
				type: "Int",
				letter: "i",
				zero: "0",
				get: "getUInt16",
				set: "setUInt16"
			};
			case "5" | "6": {
				type: "Int",
				letter: "i",
				zero: "0",
				get: "getInt32",
				set: "setInt32"
			};
			case "7" | "8": {
				type: "haxe.Int64",
				letter: "j",
				zero: "haxe.Int64.ofInt(0)",
				get: "getInt64",
				set: "setInt64"
			};
			case "9": {
				type: "Float",
				letter: "f",
				zero: "0.0",
				get: "getFloat",
				set: "setFloat"
			};
			case "10": {
				type: "Float",
				letter: "d",
				zero: "0.0",
				get: "getDouble",
				set: "setDouble"
			};
			case _: null;
		};

	static function callbackProject(value:HxiAbiValue, ?profile:HxiProjectionProfile):Null<{
		haxeType:String,
		code:Int,
		nativePointer:Bool,
		nullable:Bool
	}>
		return switch value {
			case PointerValue(_, nullable, opaquePointee, structure): {
				haxeType: opaquePointee != null ? projectedTypeReferenceName(nullable
					? 'Null<${projectedTypeName(opaquePointee, profile)}>' : projectedTypeName(opaquePointee,
					profile),
					profile) : structure == null ? (nullable ? 'Null<hl.Abstract<"native_pointer">>'
					: 'hl.Abstract<"native_pointer">') : projectedTypeReferenceName(nullable
					? 'Null<${projectedTypeName(structure, profile)}>' : projectedTypeName(structure,
					profile), profile),
				code: 11,
				nativePointer: opaquePointee != null || structure == null,
				nullable: nullable
			};
			case _: project(value, false, profile);
		};

	static function escape(value:String):String {
		if (value.indexOf("\\") < 0 && value.indexOf('"') < 0)
			return value;
		return StringTools.replace(StringTools.replace(value, "\\", "\\\\"), '"', '\\"');
	}

	static function callSignature(signature:String, convention:String):String
		return convention == "cdecl" ? signature : signature + "@" + convention;

	static function parameterIndex(parameters:Array<HxiParameter>, name:String):Int {
		for (index in 0...parameters.length)
			if (parameters[index].name == name)
				return index;
		throw new InternalError('Unknown HXI argument length parameter "$name"');
	}

	static function isConstPointer(type:compiler.ffi.HxiModel.HxiType):Bool
		return switch type {
			case Pointer(Const(_)): true;
			case Const(element): isConstPointer(element);
			case _: false;
		};

	static function abiDescriptor(value:HxiAbiValue, declarations:Map<String, HxiDeclaration>, abi:HxiAbi,
			aggregateDescriptors:Null<Map<String, String>> = null):String
		return switch value {
			case AggregateValue(name, size, align): aggregateDescriptor(name, size, align, declarations, abi,
				aggregateDescriptors);
			case VoidValue: "0";
			case IntegerValue(64, sign): sign == Unsigned ? "8" : "7";
			case IntegerValue(bits, sign): Std.string(switch bits {
					case 8: sign == Signed ? 1 : 2;
					case 16: sign == Signed ? 3 : 4;
					case _: sign == Signed ? 5 : 6;
				});
			case EnumerationValue(_, bits, sign): Std.string(switch bits {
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

	static function aggregateDescriptor(name:String, size:Int, align:Int, declarations:Map<String, HxiDeclaration>,
			abi:HxiAbi,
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

	static function abiLayout(type:compiler.ffi.HxiModel.HxiType, declarations:Map<String, HxiDeclaration>,
			abi:HxiAbi):{
				size:Int,
				align:Int
			} {
		var layout = abi.layout(type);
		if (layout == null)
			throw new InternalError('HXI type $type has no fixed ABI layout');
		return {size: layout.size, align: layout.align};
	}

	static function fieldDescriptors(type:compiler.ffi.HxiModel.HxiType, declarations:Map<String, HxiDeclaration>,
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

	static function structAccess(code:Int):Null<String>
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

	static function structSize(code:Int):Int
		return switch code {
			case 1 | 2: 1;
			case 3 | 4: 2;
			case 5 | 6 | 9 | 15: 4;
			case 7 | 8 | 10: 8;
			case _: 0;
		};

	static function structAccessHaxeType(access:String):String
		return switch access {
			case "I64": "haxe.Int64";
			case "F32" | "F64": "Float";
			case _: "Int";
		};

	/** Exact union of consecutive declared codes; gaps remain rejected. */
	static function nativeEnumCodeGuard(values:Array<String>):String {
		var codes:Array<Int> = [], seen:Map<Int, Bool> = [];
		for (value in values) {
			var code = haxe.Int64.toInt(haxe.Int64.parseString(value));
			if (!seen.exists(code)) {
				seen.set(code, true);
				codes.push(code);
			}
		}
		codes.sort((a, b) -> a < b ? -1 : (a > b ? 1 : 0));
		var ranges:Array<String> = [], index = 0;
		while (index < codes.length) {
			var first = codes[index++], last = first;
			while (index < codes.length && last != 2147483647 && codes[index] == last + 1)
				last = codes[index++];
			ranges.push(first == last ? 'value == $first' : '(value >= $first && value <= $last)');
		}
		return ranges.length == 0 ? "false" : ranges.join(" || ");
	}

	static function nativeEnumDecoder(value:HxiAbiValue, abi:HxiAbi, profile:HxiProjectionProfile):Null<String>
		return switch value {
			case EnumerationValue(_, _, _) if (!abi.isFlagsValue(value)):
				var projected = project(value, false, profile);
				if (projected == null) throw new InternalError("Missing native enum decoder type");
				var separator = projected.haxeType.lastIndexOf("."),
					owner = separator < 0 ? "" : projected.haxeType.substr(0, separator),
					name = projected.haxeType.substr(separator + 1),
					module = separator < 0 ? (profile.typeModule != null ? profile.typeModule : profile.functionModule)
						: compiler.core.QualifiedName.last(owner);
				if (module == null) module = abi.interfaceName;
				if (module == null) throw new InternalError("Missing native enum owning module");
				(owner.length == 0 ? "" : owner + ".") + upperFirst(module) + "EnumDecoders.decode" + name;
			default: null;
		};

	/** Native reads discard bits outside the imported schema; source fromRaw stays strict. */
	static function nativeFlagsRead(type:String, value:String, mask:String, wide:Bool):String
		return wide ? 'cast(haxe.Int64.and($value, $mask), $type)' : '$type.fromRaw(($value) & $mask)';

	static function nativeFlagsMask(value:HxiAbiValue, abi:HxiAbi):Null<String> {
		if (!abi.isFlagsValue(value))
			return null;
		return switch value {
			case EnumerationValue(name, bits, _):
				var mask = abi.flagsMask(name),
					high = int64PartAsInt(haxe.Int64.ushr(mask, 32)),
					low = int64PartAsInt(haxe.Int64.and(mask, haxe.Int64.parseString("4294967295")));
				bits <= 32 ? int64PartAsInt(mask) : 'haxe.Int64.make($high, $low)';
			default: throw new InternalError("Native flags ABI disappeared");
		};
	}

	static function isHandleAbi(value:HxiAbiValue):Bool
		return switch value {
			case HandleValue(_): true;
			case _: false;
		};

	static function arrayType(type:compiler.ffi.HxiModel.HxiType, declarations:Map<String, HxiDeclaration>):Null<{
		element:compiler.ffi.HxiModel.HxiType,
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

	static function emitScalarProperty(output:StringBuf, model:HxiInterface, recordName:String, field:HxiField,
			name:String, type:String, read:String, write:String, declarations:Map<String, HxiDeclaration>):Void {
		var writable = !isConstFieldType(field.type, declarations);
		emitDocumentation(output, model, '$recordName.${field.name}', "\t");
		output.add('\tpublic var $name(get, ${writable ? "set" : "never"}):$type;\n');
		output.add('\tpublic inline function get_$name():$type return $read;\n');
		if (writable)
			output.add('\tpublic inline function set_$name(value:$type):$type { $write; return value; }\n');
	}

	static function isConstFieldType(type:HxiType, declarations:Map<String, HxiDeclaration>):Bool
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
	static function structureName(type:compiler.ffi.HxiModel.HxiType,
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

	static function structureType(type:compiler.ffi.HxiModel.HxiType, declarations:Map<String, HxiDeclaration>,
			profile:Null<HxiProjectionProfile>, abi:HxiAbi):Null<{
				name:String,
				size:Int
			}> {
		var name = structureName(type, declarations);
		return name == null ? null : {
			name: projectedTypeReferenceName(projectedTypeName(name, profile), profile),
			size: abi.structLayout(name).size
		};
	}

	static function structurePointerType(type:compiler.ffi.HxiModel.HxiType, declarations:Map<String, HxiDeclaration>,
			profile:Null<HxiProjectionProfile>):Null<String>
		return switch type {
			case Nullable(element) | Const(element): structurePointerType(element, declarations, profile);
			case Pointer(element):
				var structure = structureName(element, declarations);
				structure == null ? null : projectedTypeReferenceName(projectedTypeName(structure, profile), profile);
			case Named(name):
				switch declarations.get(name) {
					case Alias(_, target, _): structurePointerType(target, declarations, profile);
					case _: null;
				}
			case _: null;
		};

	static function utf8ArrayPointer(type:compiler.ffi.HxiModel.HxiType):Bool
		return switch type {
			case Const(element) | Nullable(element): utf8ArrayPointer(element);
			case Pointer(element): utf8ArrayElement(element);
			case _: false;
		};

	static inline function utf8PointerArray(type:compiler.ffi.HxiModel.HxiType):Bool
		return utf8ArrayPointer(type);

	static function utf8ArrayElement(type:compiler.ffi.HxiModel.HxiType):Bool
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
			case 11: result ? Abstract("native_pointer") : nativeAbstract == null
				? ManagedBytes : Abstract(nativeAbstract);
			case 12: ManagedBytes;
			case 13: Bytes;
			default: I32;
		};
}
