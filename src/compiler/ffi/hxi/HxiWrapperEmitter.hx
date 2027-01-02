package compiler.ffi.hxi;

import std.text.StringBuilder;
import compiler.core.InternalError;
import compiler.ffi.HaxeProjectionModel;
import compiler.ffi.HaxeProjectionModel.ProjectedCheckedFunction;
import compiler.ffi.HaxeProjectionModel.ProjectedOutputStrategy;
import compiler.ffi.hxi.HxiAbi.HxiAbiValue;
import compiler.ffi.hxi.HxiModel.HxiDeclaration;
import compiler.ffi.hxi.HxiModel.HxiDocumentation;
import compiler.ffi.hxi.HxiModel.HxiHandleDisposition;
import compiler.ffi.hxi.HxiModel.HxiInterface;
import compiler.ffi.hxi.HxiModel.HxiParameter;
import runtime.NumberText;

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

/** Emits HXI function declarations and typed wrappers (outputs, queried buffers, spans, byte slices, checked results). */
class HxiWrapperEmitter {
	public static function emitFunctions(output:StringBuilder, plan:HaxeProjectionModel, library:String,
			functionModule:String, pointerOwnedSlotHelper:String, functions:Map<String, HxiDeclaration>,
			declarations:Map<String, HxiDeclaration>, aggregateDescriptors:Map<String, String>):Void {
		var model = plan.source, abi = plan.abi, profile = plan.profile;
		// By result enum and success value: naming a member takes the prefix of all the enum's values, and many functions
		// return the same one.
		var successMembers:Map<String, String> = [];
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
				var projected = HxiCNativeEmitter.project(argument, false, profile);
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
				codes.push(HxiCNativeEmitter.abiDescriptor(argument, declarations, abi, aggregateDescriptors));
			}
			var result = HxiCNativeEmitter.project(fn.result, true, profile);
			if (!supported || result == null)
				continue;
			var signature = HxiCNativeEmitter.callSignature(codes.join(",") + ">"
				+ HxiCNativeEmitter.abiDescriptor(fn.result, declarations, abi, aggregateDescriptors),
				fn.callConvention),
				declaredResult = switch functions.get(fn.name) {
					case Function(_, _, value, _, _, _, _, _): value;
					case _: throw new InternalError('Missing HXI function "${fn.name}"');
				},
					aggregateResult = HxiCNativeEmitter.structureType(declaredResult, declarations, profile, abi);
			var ownedHandleResult = projectedFunction.ownedResult == null
				? null : projectedFunction.ownedResult.name,
				callbackResult = HxiCallbackEmitter.callbackResultType(fn.result, profile),
				hasOutputs = hasOutput(parameters),
				rawName = projectedFunction.rawName;
			if (projectedFunction.rawName == publicName)
				HxiNameValidator.emitDocumentation(output, model, fn.name);
			for (parameter in parameters)
				if (parameter.retained)
					output.append('/** Native retains this callback beyond the call; follow the API-specific detach or release contract. */\n');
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
								case Owned(_): nullable
									? 'Null<${HxiNameValidator.ownedTypeName(opaquePointee, profile)}>'
									: HxiNameValidator.ownedTypeName(opaquePointee, profile);
								case Borrowed | Unspecified: result.haxeType;
							};
						case _:
							resultType = result.nullable
								? 'Null<runtime.NativeHandle<"native_pointer">>'
								: 'runtime.NativeHandle<"native_pointer">';
					}
			var entryPair = HxiCallbackEmitter.entryCallbackPair(parameters, fn.arguments, abi, declarations, profile);
			HxiCNativeEmitter.emitCNative(output, library, fn.symbol, signature, fn.blocking);
			var frame = (entryPair == null
				&& projectedFunction.hasOutputParameters) ? frameOutputs(parameters, abi, profile) : [];
			if (entryPair == null)
				output.append('extern function $rawName(${[for (index in 0...argumentTypes.length) 'arg$index:${argumentTypes[index]}'].join(", ")}):$resultType;\n');
			if (frame.length > 0) {
				// On HashLink the scalar outputs are bytes in the caller's frame (decision 9b); Wasm keeps the buffers.
				var frameTypes = [
					for (index in 0...argumentTypes.length)
						frame.indexOf(index) < 0 ? argumentTypes[index]
						: 'runtime.memory.RawPtr<${frameView(outputInfo(parameters[index], abi, profile).code)}>'
				];
				output.append('#if !wasm\n');
				HxiCNativeEmitter.emitCNative(output, library, fn.symbol, signature, fn.blocking);
				output.append('extern function __hxi_frame_${fn.name}(${[for (index in 0...frameTypes.length) 'arg$index:${frameTypes[index]}'].join(", ")}):$resultType;\n');
				output.append('#end\n');
			}
			if (entryPair != null) {
				// The callback crosses as its entry's pointer and the closure's id as `user_data`, which the Haxe side does not pass.
				var pair = entryPair,
					nativeArguments:Array<String> = [],
					rawArguments:Array<String> = [],
					callArguments:Array<String> = [];
				var nullable = argumentTypes[pair.callback].startsWith("Null<");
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
				output.append('extern function __hxi_native_${fn.name}(${nativeArguments.join(", ")}):$resultType;\n');
				output.append('inline function $rawName(${rawArguments.join(", ")}):$resultType ${resultType == "Void" ? "" : "return "}__hxi_native_${fn.name}(${callArguments.join(", ")});\n');
				// The wrappers below see the function without its `user_data`, numbered as the raw function's arguments.
				parameters = [for (index in 0...parameters.length) if (index != pair.userData) parameters[index]];
				argumentTypes =
					[for (index in 0...argumentTypes.length) if (index != pair.userData) argumentTypes[index]];
			}
			var hasPackedStructArray = hasStructInputArray(parameters, declarations);
			if (projectedFunction.hasOutputParameters) {
				var nativeSymbol = switch functions.get(fn.name) {
					case Function(_, _, _, symbol, _, _, _, _): symbol == null ? fn.name : symbol;
					case _: fn.name;
				};
				switch projectedFunction.outputStrategy {
					case OutputValues:
						emitOutputWrapper(output, fn.name, publicName, parameters, argumentTypes, resultType, abi,
							profile, library, nativeSymbol, signature, pointerOwnedSlotHelper,
							model.documentation.get(fn.name), functionModule, frame, ownedHandleResult,
							aggregateResult == null ? null : aggregateResult.name,
							HxiCNativeEmitter.nativeFlagsMask(fn.result, abi),
							HxiCNativeEmitter.nativeEnumDecoder(fn.result, abi, profile));
						if (hasPackedStructArray)
							emitOutputWrapper(output, fn.name, publicName, parameters, argumentTypes, resultType, abi,
								profile, library, nativeSymbol, signature, pointerOwnedSlotHelper,
								model.documentation.get(fn.name), functionModule, frame, ownedHandleResult,
								aggregateResult == null ? null : aggregateResult.name,
								HxiCNativeEmitter.nativeFlagsMask(fn.result, abi),
								HxiCNativeEmitter.nativeEnumDecoder(fn.result, abi, profile), true);
					case NoOutputWrapper:
						throw new InternalError('Output parameters were not normalized for "${fn.name}"');
				}
			} else if (abi.isFlagsValue(fn.result)) {
				var arguments = [for (index in 0...argumentTypes.length) 'arg$index:${argumentTypes[index]}'],
					callArguments = [for (index in 0...argumentTypes.length) 'arg$index'].join(", "),
					mask = HxiCNativeEmitter.nativeFlagsMask(fn.result, abi);
				if (mask == null)
					throw new InternalError("Native result mask disappeared");
				output.append('function $publicName(${arguments.join(", ")}):$resultType return ${HxiCNativeEmitter.nativeFlagsRead(resultType, '$rawName($callArguments).rawValue', mask)};\n');
			} else if (abi.isEnumValue(fn.result)) {
				var arguments = [for (index in 0...argumentTypes.length) 'arg$index:${argumentTypes[index]}'],
					callArguments = [for (index in 0...argumentTypes.length) 'arg$index'].join(", "),
					decoder = HxiCNativeEmitter.nativeEnumDecoder(fn.result, abi, profile);
				if (decoder == null)
					throw new InternalError("Native enum result decoder disappeared");
				output.append('function $publicName(${arguments.join(", ")}):$resultType return $decoder($rawName($callArguments).rawValue);\n');
			} else if (spanResult != null) {
				var countName = switch HxiNameValidator.functionDeclarationForSymbol(model.declarations,
					spanResult.count) {
						case Function(value, _, _, _, _, _, _, _): HxiNameValidator.projectedFunctionName(value,
							profile);
						case _: throw new InternalError('Native symbol "${spanResult.count}" is not an HXI function');
					};
				var spanElement = spanResult.element;
				if (spanElement == null)
					throw new InternalError('Missing span element for "${fn.name}"');
				emitSpanResultWrapper(output, publicName, rawName, argumentTypes, spanElement, countName,
					abi.pointerBits, model.documentation.get(fn.name));
			} else if (ownedHandleResult != null) {
				emitOwnedHandleResultWrapper(output, publicName, rawName, argumentTypes, ownedHandleResult,
					model.documentation.get(fn.name));
			} else if (callbackResult != null) {
				HxiCallbackEmitter.emitCallbackResultWrapper(output, publicName, rawName, argumentTypes,
					callbackResult.name, callbackResult.nullable, model.documentation.get(fn.name));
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
			var checked = projectedFunction.checked;
			if (checked != null) {
				emitCheckedResultWrapper(output, model, declarations, fn.name, publicName, parameters, argumentTypes,
					checked, abi, profile, successMembers);
				if (hasPackedStructArray)
					emitCheckedResultWrapper(output, model, declarations, fn.name, publicName, parameters,
						argumentTypes, checked, abi, profile, successMembers, true);
			}
			var spanInputs = spanCompanionInputs(fn.semantics);
			if (spanInputs != null)
				emitSpanCompanion(output, library, fn.symbol, signature, fn.blocking, fn.name, publicName, parameters,
					argumentTypes, resultType, fn.result, spanInputs, abi, profile);
		}
	}

	static function emitCheckedResultWrapper(output:StringBuilder, model:HxiInterface,
			declarations:Map<String, HxiDeclaration>, nativeName:String, publicName:String,
			parameters:Array<compiler.ffi.hxi.HxiModel.HxiParameter>, rawArgumentTypes:Array<String>,
			planned:ProjectedCheckedFunction, abi:HxiAbi,
			profile:HxiProjectionProfile, successMembers:Map<String, String>, packed:Bool = false):Void {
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
					var argumentType = inputArrayType(parameter.type, abi, profile, packed);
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
			resultName = switch HxiNameValidator.nativeFunctionResult(model.declarations, nativeName) {
				case Named(name): name;
				case _: throw new InternalError('Result policy applied to non-enum result for "$nativeName"');
			},
				successKey = resultName + "." + policy.successValue,
				success = successMembers.get(successKey)
				?? HxiNameValidator.resultSuccessMember(declarations, resultName, policy.successValue, profile),
				diagnosticFunction = policy.diagnosticFunction,
				diagnostic = diagnosticFunction == null ? "null" : diagnosticFunction.contains(".")
				? diagnosticFunction : HxiNameValidator.projectedFunctionName(diagnosticFunction, profile),
				targetPublicName = packed ? publicName + "_packed" : publicName,
				checkedName = packed ? publicName + "_packed" + policy.checkedSuffix : planned.name;
		successMembers.set(successKey, success);

		output.append('/** Calls $targetPublicName and throws what the failure function of its result policy gives when its result is not successful. */\n');
		output.append('function $checkedName(${arguments.join(", ")}):$returnType {\n');
		output.append('\tvar __result = $targetPublicName(${callArguments.join(", ")});\n');
		if (hasOutputs) {
			output.append('\tvar __status = __result.status;\n');
			statusField = "__status";
		}
		output.append('\tif ($statusField != ${HxiNameValidator.enumTypeName(resultName, profile)}.$success) {\n');
		if (policy.diagnosticFunction != null)
			output.append('\t\tvar __diagnostic = $diagnostic();\n');
		output.append('\t\tthrow ${policy.failure}($statusField, "${HxiNameValidator.escape(publicName)}", ${policy.diagnosticFunction == null ? "null" : "__diagnostic"});\n');
		output.append('\t}\n');
		if (hasOutputs)
			output.append('\treturn $returnExpression;\n');
		output.append('}\n');
	}

	public static function hasOutput(parameters:Array<compiler.ffi.hxi.HxiModel.HxiParameter>):Bool {
		for (parameter in parameters)
			if ((switch (parameter.direction) {
				case In: false;
				default: true;
			}))
				return true;
		return false;
	}

	public static function hasGeneratedOutputResult(parameters:Array<compiler.ffi.hxi.HxiModel.HxiParameter>,
			result:compiler.ffi.hxi.HxiModel.HxiType):Bool {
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

	static function ownedValueHandleType(type:HxiAbiValue, disposition:HxiHandleDisposition,
			profile:HxiProjectionProfile):Null<String> {
		return switch disposition {
			case Owned:
				switch type {
					case HandleValue(name): HxiNameValidator.ownedTypeName(name, profile);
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
	public static function frameOutputs(parameters:Array<compiler.ffi.hxi.HxiModel.HxiParameter>, abi:HxiAbi,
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
					if (!info.structure && !info.opaquePointer && HxiCNativeEmitter.structAccess(info.code) != null)
						indices.push(index);
				case _:
			}
		}
		return indices;
	}

	/** The type a frame output's slot is viewed as: eight bytes, read at the output's width. */
	static function frameView(code:Int):String
		return switch code {
			case 7 | 8: "Int64";
			case 9: "Float32";
			case 10: "Float";
			case _: "Int";
		};

	/** Reads frame output `local`, of type code `code`, as the value `__hxi_struct_get` gives. */
	static function frameRead(local:String, code:Int):String
		return switch code {
			case 1: '((unsafe { $local.load() } << 24) >> 24)';
			case 2: '(unsafe { $local.load() } & 0xFF)';
			case 3: '((unsafe { $local.load() } << 16) >> 16)';
			case 4: '(unsafe { $local.load() } & 0xFFFF)';
			case 9: '(cast unsafe { $local.load() }:Float)';
			case 15: '(unsafe { $local.load() } != 0)';
			case _: 'unsafe { $local.load() }';
		};

	public static function outputInfo(parameter:compiler.ffi.hxi.HxiModel.HxiParameter, abi:HxiAbi,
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
			projected = HxiCNativeEmitter.project(classified, false, profile);
		if (projected == null)
			throw new InternalError("HXI output parameter has an unsupported pointee type");
		return switch classified {
			case AggregateValue(name, size, alignment): {
				haxeType: HxiNameValidator.projectedTypeName(name, profile),
				rawHaxeType: HxiNameValidator.projectedTypeName(name, profile),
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
					projectedName = HxiNameValidator.projectedTypeName(name, profile),
					haxeName = ownedValueHandle ? HxiNameValidator.ownedTypeName(name, profile) : projectedName;
				{
					haxeType: haxeName,
					rawHaxeType: projectedName,
					code: projected.code,
					size: 4,
					alignment: 4,
					structure: false,
					handle: true,
					flagsMask: null,
					enumDecoder: null,
					ownedValueHandle: ownedValueHandle,
					opaquePointer: false,
					nullable: false,
					owned: false
				};
			case IntegerValue(_, _) | EnumerationValue(_, _, _) | Boolean32Value | FloatValue(_):
				var size = HxiCNativeEmitter.structSize(projected.code);
				if (size == 0)
					throw new InternalError("HXI output parameter has an unsupported scalar type");
				{
					haxeType: projected.haxeType,
					rawHaxeType: projected.haxeType,
					code: projected.code,
					size: size,
					alignment: size,
					structure: false,
					handle: false,
					flagsMask: HxiCNativeEmitter.nativeFlagsMask(classified, abi),
					enumDecoder: HxiCNativeEmitter.nativeEnumDecoder(classified, abi, profile),
					ownedValueHandle: false,
					opaquePointer: false,
					nullable: false,
					owned: false
				};
			case PointerValue(_, nullable, opaquePointee, _) if (opaquePointee != null):
				var owned = switch parameter.ownership {
					case Owned(_): true;
					case Borrowed: false;
					case Unspecified: throw new InternalError('Opaque pointer output parameter "${parameter.name}" requires an ownership contract');
				}, typeName = owned ? HxiNameValidator.ownedTypeName(opaquePointee, profile)
					: HxiNameValidator.projectedTypeName(opaquePointee, profile);
				{
					haxeType: nullable ? 'Null<$typeName>' : typeName,
					rawHaxeType: nullable ? 'Null<${HxiNameValidator.projectedTypeName(opaquePointee, profile)}>'
						: HxiNameValidator.projectedTypeName(opaquePointee, profile),
					code: 11,
					size: Math.trunc(abi.pointerBits / 8),
					alignment: Math.trunc(abi.pointerBits / 8),
					structure: false,
					handle: false,
					flagsMask: null,
					enumDecoder: null,
					ownedValueHandle: false,
					opaquePointer: true,
					nullable: nullable,
					owned: owned
				};
			case _: throw new InternalError("HXI output parameters currently support scalar, fixed-structure, and typed opaque-pointer pointees");
		};
	}

	static function emitOwnedHandleResultWrapper(output:StringBuilder, publicName:String, rawName:String,
			argumentTypes:Array<String>, ownedType:String,
			documentation:Null<HxiDocumentation>):Void {
		var arguments = [for (index in 0...argumentTypes.length) 'arg$index:${argumentTypes[index]}'],
			callArguments = [for (index in 0...argumentTypes.length) 'arg$index'];
		HxiNameValidator.emitDocumentationValue(output, documentation);
		output.append('function $publicName(${arguments.join(", ")}):$ownedType return $ownedType.adopt($rawName(${callArguments.join(", ")}));\n');
	}

	/**
		The element types of the counted input arrays of a function that can take
		them as NativeSpans, by parameter index: one with plain or structure
		inputs and at least one array of fixed-layout scalars, returning a plain
		value. Null for any other function.
	 **/
	public static function spanCompanionInputs(semantics:compiler.ffi
		.hxi.HxiSemantics.HxiSemanticFunction):Null<Map<Int, String>> {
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
		`@:scoped` spans, read by native code in place for the call. A scoped
		span is valid for the whole call, so the companion checks no owner: a
		NativeSpan reaches it through `borrow`, which checks its owner once. Each
		count is the length of its span; spans sharing a count must have equal
		lengths.
	 **/
	static function emitSpanCompanion(output:StringBuilder, library:String, symbol:String, signature:String,
			blocking:Bool,
			nativeName:String, publicName:String,
			parameters:Array<HxiParameter>, rawArgumentTypes:Array<String>, resultType:String, resultAbi:HxiAbiValue,
			spanInputs:Map<Int, String>, abi:HxiAbi,
			profile:HxiProjectionProfile):Void {
		// Each count is the `length` of the first span or array it counts.
		var counts:Map<String, String> = [],
			rawName = '__hxi_span_$nativeName',
			arguments:Array<String> = [],
			callArguments:Array<String> = [],
			checks:Array<String> = [];
		for (index in 0...parameters.length)
			switch parameters[index].direction {
				case InArray(count):
					var name = parameters[index].name,
						length = '$name.length',
						shared = counts.get(count);
					if (shared != null)
						checks.push('\tif ($length != $shared) throw new std.Exception("HXI arrays sharing a count must have equal lengths");\n');
					else
						counts.set(count, length);
				case _:
			}
		for (index in 0...parameters.length) {
			var parameter = parameters[index],
				counted = counts.get(parameter.name);
			if (spanInputs.exists(index)) {
				arguments.push('@:scoped ${parameter.name}:runtime.memory.Span<${spanInputs.get(index)}>');
				callArguments.push('${parameter.name}.base');
			} else if (parameter.direction.match(InArray(_))) {
				arguments.push('${parameter.name}:${inputArrayType(parameter.type, abi, profile)}');
				for (line in inputArraySetup(parameter, abi, profile))
					checks.push('\t$line\n');
				callArguments.push(inputArrayNativeValue(parameter));
			} else if (counted != null) {
				var limit = unsignedCountLimit(parameter.type, abi);
				if (limit != null)
					checks.push('\tif ($counted > $limit) throw new std.Exception("HXI array exceeds its count range");\n');
				callArguments.push(arrayCountValue(parameter.type, counted, abi));
			} else {
				arguments.push('${parameter.name}:${rawArgumentTypes[index]}');
				callArguments.push(parameter.name);
			}
		}
		HxiCNativeEmitter.emitCNative(output, library, symbol, signature, blocking);
		output.append('extern function $rawName(');
		output.append([
			for (index in 0...rawArgumentTypes.length)
				'arg$index:${spanInputs.exists(index) ? 'runtime.memory.RawPtr<${spanInputs.get(index)}>' : rawArgumentTypes[index]}'
		].join(", "));
		output.append('):$resultType;\n');
		output.append('/** Calls $publicName with its numeric arrays read in place from spans it borrows for the call, without copying them. */\n');
		output.append('function ${publicName}_span(${arguments.join(", ")}):$resultType {\n');
		for (check in checks)
			output.append(check);
		var call = '$rawName(${callArguments.join(", ")})',
			mask = HxiCNativeEmitter.nativeFlagsMask(resultAbi, abi),
			decoder = HxiCNativeEmitter.nativeEnumDecoder(resultAbi, abi, profile);
		if (mask != null)
			call = HxiCNativeEmitter.nativeFlagsRead(resultType, '$call.rawValue', mask);
		else if (decoder != null)
			call = '$decoder($call.rawValue)';
		output.append('\t${resultType == "Void" ? "" : "return "}$call;\n');
		output.append('}\n');
	}

	/** A @span result: the borrowed address and its count function's element count, as a NativeSpan. */
	static function emitSpanResultWrapper(output:StringBuilder, publicName:String, rawName:String,
			argumentTypes:Array<String>, element:String, countName:String,
			pointerBits:Int, documentation:Null<HxiDocumentation>):Void {
		var arguments = [for (index in 0...argumentTypes.length) 'arg$index:${argumentTypes[index]}'],
			callArguments = [for (index in 0...argumentTypes.length) 'arg$index'].join(", "),
			spanType = 'runtime.memory.NativeSpan<$element>';
		HxiNameValidator.emitDocumentationValue(output, documentation);
		output.append('function $publicName(${arguments.join(", ")}):$spanType {\n');
		output.append('\tvar __data = $rawName($callArguments);\n');
		if (pointerBits == 64) {
			output.append('\tvar __count = $countName($callArguments);\n');
			output.append('\tif (__count < 0 || __count > 2147483647) throw new std.Exception("HXI span count exceeds the Int range");\n');
			output.append('\treturn unsafe { new $spanType(__data, __count.toInt()) };\n');
		} else {
			output.append('\tvar __count = $countName($callArguments);\n');
			output.append('\tif (__count < 0) throw new std.Exception("HXI span count exceeds the Int range");\n');
			output.append('\treturn unsafe { new $spanType(__data, __count) };\n');
		}
		output.append('}\n');
	}

	/**
		The Haxe type a NativeSpan holds a native value as, of the value's own
		size: native scalar types below 32 bits, `Int`, `Int64`, `Float32`,
		and `Float`. Null for values a span cannot hold. A `readable` span is
		read element by element from Haxe, which native scalar types cannot be
		returned to yet, so it holds only `Int`, `Int64`, and `Float`.
	 **/
	public static function spanElementType(value:HxiAbiValue, readable:Bool = false):Null<String>
		return if (readable) switch value {
			case IntegerValue(32, _) | EnumerationValue(_, 32, _): "Int";
			case IntegerValue(64, _) | EnumerationValue(_, 64, _): "Int64";
			case FloatValue(64): "Float";
			case _: null;
		} else switch value {
			case IntegerValue(8, sign) | EnumerationValue(_, 8, sign): sign == Signed ? "Int8" : "UInt8";
			case IntegerValue(16, sign) | EnumerationValue(_, 16, sign): sign == Signed ? "Int16" : "UInt16";
			case IntegerValue(32, _) | EnumerationValue(_, 32, _): "Int";
			case IntegerValue(64, _) | EnumerationValue(_, 64, _): "Int64";
			case FloatValue(32): "Float32";
			case FloatValue(64): "Float";
			case _: null;
		};

	static function emitAggregateResultWrapper(output:StringBuilder, publicName:String, rawName:String,
			argumentTypes:Array<String>, structureType:String,
			documentation:Null<HxiDocumentation>):Void {
		var arguments = [for (index in 0...argumentTypes.length) 'arg$index:${argumentTypes[index]}'],
			callArguments = [for (index in 0...argumentTypes.length) 'arg$index'];
		HxiNameValidator.emitDocumentationValue(output, documentation);
		output.append('function $publicName(${arguments.join(", ")}):$structureType return $structureType.__hxi_attach($rawName(${callArguments.join(", ")}));\n');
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
	static function emitOutputWrapper(output:StringBuilder, nativeName:String, publicName:String,
			parameters:Array<compiler.ffi.hxi.HxiModel.HxiParameter>,
			rawArgumentTypes:Array<String>, resultType:String, abi:HxiAbi, profile:HxiProjectionProfile, library:String,
			nativeSymbol:String,
			signature:String, pointerOwnedSlotHelper:String, documentation:Null<HxiDocumentation>, moduleName:String,
			frame:Array<Int>, ?ownedHandleResult:String,
			?aggregateResultType:String, ?nativeResultMask:String,
			?nativeResultDecoder:String, packed:Bool = false):Void {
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
						setup.push('if ($previous.length != ${parameter.name}.length) throw new std.Exception("HXI arrays sharing a count must have equal lengths");');
					var countParameter = parameters.find(value -> value.name == count);
					if (countParameter == null)
						throw new InternalError('Missing input array count parameter "$count"');
					var countLimit = unsignedCountLimit(countParameter.type, abi);
					if (countLimit != null)
						setup.push('if (${parameter.name}.length > $countLimit) throw new std.Exception("HXI input array count does not fit its native integer type");');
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
						arguments.push('${parameter.name}:${inputArrayType(parameter.type, abi, profile, packed)}');
						for (statement in inputArraySetup(parameter, abi, profile, packed))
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
					var nativeValue = (info.handle
						|| info.flagsMask != null
						|| info.enumDecoder != null) ? '${parameter.name}.rawValue' : info.code == 15
						? '(${parameter.name} ? 1 : 0)' : parameter.name;
					if (info.structure)
						setup.push('var $local:${info.haxeType} = ${inOut ? parameter.name : "new " + info.haxeType + "()"};');
					else if (inFrame) {
						// Eight bytes in this frame, zeroed or seeded, of which C writes the output's width.
						var view = frameView(info.code),
							zero = view == "Float" || view == "Float32" ? "0.0" : "0";
						setup.push('#if wasm');
						setup.push('var $local = std.bytes.Bytes.alloc(${info.size});');
						if (inOut)
							setup.push('__hxi_struct_set${HxiCNativeEmitter.structAccess(info.code)}($local, 0, $nativeValue);');
						setup.push('#else');
						setup.push('var $local:runtime.memory.RawPtr<$view> = unsafe { runtime.memory.RawPtr.frameBytes(8) };');
						setup.push('unsafe { ' + (inOut ? (info.code == 9 ? '$local.store(cast $nativeValue);'
							: '$local.store(${info.size < 4 ? '($nativeValue) & ${info.size == 1 ? "0xFF" : "0xFFFF"}' : nativeValue});')
							: '$local.store($zero);') + ' }');
						setup.push('#end');
					} else {
						setup.push('var $local = std.bytes.Bytes.alloc(${info.size});');
						if (inOut)
							setup.push('__hxi_struct_set${HxiCNativeEmitter.structAccess(info.code)}($local, 0, $nativeValue);');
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
							'$pointerOwnedSlotHelper($local, 0, "${HxiNameValidator.escape(library)}", "${HxiNameValidator.escape(nativeSymbol)}", "${HxiNameValidator.escape(signature)}", "${HxiNameValidator.escape(release)}", ${info.nullable})';
						} else
							'__hxi_struct_get_pointer($local, 0, ${info.nullable})';
					} else
						info.structure ? local : frame.indexOf(index) >= 0
							? '(#if wasm ${info.code == 15 ? '__hxi_struct_get${HxiCNativeEmitter.structAccess(info.code)}($local, 0) != 0' : '__hxi_struct_get${HxiCNativeEmitter.structAccess(info.code)}($local, 0)'} #else ${frameRead(local, info.code)} #end)'
							: info.code == 15
							? '__hxi_struct_get${HxiCNativeEmitter.structAccess(info.code)}($local, 0) != 0'
							: '__hxi_struct_get${HxiCNativeEmitter.structAccess(info.code)}($local, 0)';
					if (info.handle) {
						expression = 'cast($expression, ${info.rawHaxeType})';
						if (info.ownedValueHandle)
							expression = '${info.haxeType}.adopt($expression)';
					} else if (info.opaquePointer)
						expression = 'cast($expression, ${info.haxeType})';
					else if (info.flagsMask != null)
						expression = HxiCNativeEmitter.nativeFlagsRead(info.haxeType, expression, info.flagsMask);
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
					var strings = HxiCNativeEmitter.utf8ArrayPointer(parameter.type),
						element = strings ? null : arrayElementInfo(parameter.type, abi, profile);
					queries.push({
						name: parameter.name,
						count: count,
						initialCapacity: initialCapacity(parameter),
						stride: element == null ? Math.trunc(abi.pointerBits / 8) : element.size,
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
					var countParameter = parameters.find(value -> value.name == count);
					if (countParameter == null)
						throw new InternalError('Missing output array count parameter "$count"');
					var element = arrayElementInfo(parameter.type, abi, profile),
						countArray = arrayCounts.get(count),
						memoryCountLimit = maxArrayCount(element.size),
						nativeCountLimit = unsignedCountLimit(countParameter.type, abi),
						maxCount = nativeCountLimit == null
							? memoryCountLimit : Math.trunc(Math.min(memoryCountLimit, nativeCountLimit)),
						capacity = '__capacity_${parameter.name}',
						storage = '__out_${parameter.name}';
					if (countArray != null)
						setup.push('if ($countArray.length > $maxCount) throw new std.Exception("HXI output array count exceeds the 256 MiB safety limit"); var $capacity = $countArray.length;');
					else
						switch abi.classify(countParameter.type) {
							case IntegerValue(64, _):
								setup.push('if ($count < 0 || $count > $maxCount) throw new std.Exception("HXI output array count exceeds the 256 MiB safety limit"); var $capacity = $count.toInt();');
							case _:
								setup.push('if ($count < 0 || $count > $maxCount) throw new std.Exception("HXI output array count exceeds the 256 MiB safety limit"); var $capacity = $count;');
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
			? managedResultType : HxiNameValidator.upperFirst(publicName) + "OutResult";
		if (!packed && !direct && !resultOnly) {
			// A value: it comes back in the caller's slots, so a call with outputs allocates no result object (ADR 0017).
			output.append('struct $wrapperResult {\n');
			var fields:Array<{name:String, type:String}> = [];
			if (resultType != "Void")
				fields.push({name: ownedHandleResult == null ? "status" : "result", type: managedResultType});
			for (value in values)
				fields.push({name: value.name, type: value.type});
			for (field in fields)
				output.append('\tpublic var ${field.name}:${field.type};\n');
			output.append('\tpublic function new(${[for (field in fields) field.name + ":" + field.type].join(", ")}) {\n');
			for (field in fields)
				output.append('\t\tthis.${field.name} = ${field.name};\n');
			output.append('\t}\n}\n');
		}
		if (packed)
			output.append('/** Calls $publicName with its structure arrays read in place from packed buffers without copying them. */\n');
		else
			HxiNameValidator.emitDocumentationValue(output, documentation);
		var emittedName = packed ? publicName + "_packed" : publicName;
		output.append('function $emittedName(${arguments.join(", ")}):$wrapperResult {\n');
		for (statement in setup)
			output.append('\t$statement\n');
		var status = resultType == "Void" ? "" : "__status = ",
			call = frame.length == 0 ? '__hxi_raw_$nativeName(${callArguments.join(", ")})'
				: '#if wasm __hxi_raw_$nativeName(${callArguments.join(", ")}) #else __hxi_frame_$nativeName(${callArguments.join(", ")}) #end';
		if (resultType != "Void")
			output.append('\tvar __status:$resultType;\n');
		if (queries.length > 0) {
			var retry = queries.any(query -> query.initialCapacity > 0);
			for (query in queries) {
				var slot = '__out_${query.count}',
					capacity = '__capacity_${query.name}';
				output.append('\tvar $capacity:Int = ${retry ? query.initialCapacity : 0};\n');
				output.append('\tvar $slot = std.bytes.Bytes.alloc(4);\n');
				output.append('\t__hxi_struct_setI32($slot, 0, $capacity);\n');
				if (retry)
					output.append('\t${queriedStorage(query, true)}\n');
			}
			if (retry) {
				output.append('\t$status$call;\n');
				var overflow = [
					for (query in queries)
						'__hxi_struct_getI32(__out_${query.count}, 0) > __capacity_${query.name}'
				].join(" || ");
				output.append('\tif ($overflow) {\n');
			} else {
				// The size query's status stands only when nothing is left to fetch: with a size, many APIs report
				// insufficient capacity there; without one, it is the answer (a failure such as not-found, or an empty
				// success), and a second call would repeat any prompt or round-trip behind it.
				var query = [for (index in 0...queryArguments.length) queryArguments[index]];
				for (queried in queries)
					query[query.indexOf('__out_${queried.name}')] = "null";
				output.append('\t${status}__hxi_raw_$nativeName(${query.join(", ")});\n');
			}
			var indent = retry ? "\t\t" : "\t";
			for (query in queries) {
				var capacity = '__capacity_${query.name}';
				output.append('$indent$capacity = __hxi_struct_getI32(__out_${query.count}, 0);\n');
				output.append('${indent}if ($capacity < 0 || $capacity > ${query.buffer ? 268435456 : maxArrayCount(query.stride)}) throw new std.Exception("${query.buffer ? "HXI output buffer size exceeds the safety limit" : "HXI output array count exceeds the 256 MiB safety limit"}");\n');
				output.append('$indent${queriedStorage(query, !retry)}\n');
				output.append('${indent}__hxi_struct_setI32(__out_${query.count}, 0, $capacity);\n');
			}
			if (retry)
				output.append('$indent$status$call;\n\t}\n');
			else {
				var fetch = [for (query in queries) '__capacity_${query.name} != 0'].join(" || ");
				output.append('\tif ($fetch) $status$call;\n');
			}
			for (query in queries) {
				var capacity = '__capacity_${query.name}',
					length = '__length_${query.name}',
					storage = '__out_${query.name}';
				output.append('\tvar $length:Int = __hxi_struct_getI32(__out_${query.count}, 0);\n');
				output.append('\tif ($length < 0 || $length > $capacity) throw new std.Exception("HXI output ${query.buffer ? "buffer wrote an invalid size" : "array wrote an invalid count"}");\n');
				if (query.buffer)
					output.append('\tif ($length != $storage.length) $storage = __hxi_struct_slice($storage, 0, $length);\n');
				else {
					var items = '__items_${query.name}',
						queryElement = query.element,
						read = query.strings || queryElement == null
							? '__hxi_struct_get_utf8($storage, __index * ${query.stride}, true)'
							: arrayValueRead(queryElement, storage, '__index', moduleName);
					output.append('\tvar $items:${query.element == null ? outputArrayType() : 'Array<${query.element.haxeType}>'} = [];\n');
					output.append('\tif ($storage != null) for (__index in 0...$length) $items.push($read);\n');
				}
			}
		} else
			output.append('\t$status$call;\n');
		for (statement in reads)
			output.append('\t$statement\n');
		if (ownedHandleResult != null)
			output.append('\tvar __managed_result = $ownedHandleResult.adopt(__status);\n');
		else if (aggregateResultType != null)
			output.append('\tvar __managed_result = $aggregateResultType.__hxi_attach(__status);\n');
		else if (nativeResultMask != null)
			output.append('\tvar __managed_result = ${HxiCNativeEmitter.nativeFlagsRead(resultType, "__status.rawValue", nativeResultMask)};\n');
		else if (nativeResultDecoder != null)
			output.append('\tvar __managed_result = $nativeResultDecoder(__status.rawValue);\n');
		if (resultOnly) {
			if (resultType != "Void")
				output.append('\treturn ${ownedHandleResult == null && aggregateResultType == null && nativeResultMask == null && nativeResultDecoder == null ? "__status" : "__managed_result"};\n');
		} else if (direct)
			output.append('\treturn ${values[0].expression};\n');
		else {
			var resultValues:Array<String> = resultType == "Void" ? [] : [
				(ownedHandleResult == null && aggregateResultType == null && nativeResultMask == null
					&& nativeResultDecoder == null) ? "__status" : "__managed_result"
			];
			for (value in values)
				resultValues.push(value.expression);
			output.append('\treturn new $wrapperResult(${resultValues.join(", ")});\n');
		}
		output.append('}\n');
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
		// HxiValidator.validateInitialCapacity accepted only one positive integer.
		return values == null || values.length != 1 ? 0 : NumberText.parseIntPrefix(values[0])
			?? throw new InternalError('Unvalidated @initial_capacity on "${parameter.name}"');
	}

	/** @inout counts of queried outputs (buffers and arrays), mapped to their output. */
	public static function queriedCountParameters(parameters:Array<compiler.ffi.hxi.HxiModel.HxiParameter>):Map<String, String> {
		var result:Map<String, String> = [];
		for (parameter in parameters)
			switch parameter.direction {
				case OutBuffer(count):
					var countParameter = parameters.find(value -> value.name == count);
					if (countParameter != null && (switch (countParameter.direction) {
						case InOut: true;
						default: false;
					}))
						result.set(count, parameter.name);
				case OutArray(count):
					var countParameter = parameters.find(value -> value.name == count);
					if (countParameter != null && (switch (countParameter.direction) {
						case InOut: true;
						default: false;
					}))
						result.set(count, parameter.name);
				case _:
			}
		return result;
	}

	static function emitByteSliceWrapper(output:StringBuilder, nativeName:String, publicName:String,
			parameters:Array<compiler.ffi.hxi.HxiModel.HxiParameter>,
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
		output.append('/** Calls $publicName with a validated zero-copy byte slice. */\n');
		output.append('function ${publicName}_slice(${arguments.join(", ")}):$wrapperResult {\n');
		output.append('\tif ($offsetName < 0 || $offsetName > $byteName.length || $lengthName < 0 || $lengthName > $byteName.length - $offsetName) throw new std.Exception("Byte slice is out of bounds");\n');
		output.append('\treturn $publicName(${callArguments.join(", ")});\n');
		output.append('}\n');
	}

	static function outputWrapperResult(name:String, parameters:Array<compiler.ffi.hxi.HxiModel.HxiParameter>,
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
		return (resultType == "Void"
			&& count == 1) ? valueType : count == 0 ? resultType : HxiNameValidator.upperFirst(name) + "OutResult";
	}

	public static function byteArrayParameter(parameters:Array<compiler.ffi.hxi.HxiModel.HxiParameter>):Null<Int> {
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
	public static function isByteArray(type:compiler.ffi.hxi.HxiModel.HxiType):Bool
		return switch type {
			case Const(element) | Nullable(element): isByteArray(element);
			case Pointer(element): isByteElement(element) || isVoid(element);
			case _: false;
		};

	static function isVoid(type:compiler.ffi.hxi.HxiModel.HxiType):Bool
		return switch type {
			case Const(element): isVoid(element);
			case Primitive("void"): true;
			case _: false;
		};

	public static function arrayElementInfo(type:compiler.ffi.hxi.HxiModel.HxiType, abi:HxiAbi,
			profile:HxiProjectionProfile):ProjectedArrayElement {
		var elementType = arrayPointeeType(type);
		if (elementType == null)
			throw new InternalError("HXI counted array must use a pointer type");
		var value = abi.classify(elementType),
			projected = HxiCNativeEmitter.project(value, false, profile),
			layout = abi.layout(elementType);
		if (projected == null || layout == null || projected.code == 11)
			throw new InternalError("HXI counted array has an unsupported element type");
		return {
			haxeType: projected.haxeType,
			code: projected.code,
			size: layout.size,
			structure: projected.code == 12,
			flagsMask: HxiCNativeEmitter.nativeFlagsMask(value, abi),
			enumDecoder: HxiCNativeEmitter.nativeEnumDecoder(value, abi, profile)
		};
	}

	public static function hasStructInputArray(parameters:Array<HxiParameter>,
			declarations:Map<String, HxiDeclaration>):Bool {
		for (parameter in parameters)
			switch parameter.direction {
				case InArray(_) if (!isByteArray(parameter.type) && !HxiCNativeEmitter.utf8ArrayPointer(parameter.type))
					:
					if (HxiCNativeEmitter.structurePointerType(parameter.type, declarations, null) != null)
						return true;
				case _:
			}
		return false;
	}

	static function inputArrayType(type:compiler.ffi.hxi.HxiModel.HxiType, abi:HxiAbi,
			profile:HxiProjectionProfile, packed:Bool = false):String {
		if (isByteArray(type))
			return "std.bytes.Bytes";
		if (HxiCNativeEmitter.utf8ArrayPointer(type))
			return "Array<String>";
		var element = arrayElementInfo(type, abi, profile);
		return packed && element.structure ? '${element.haxeType}Buffer' : 'Array<${element.haxeType}>';
	}

	static function inputArrayNativeValue(parameter:HxiParameter):String
		return isByteArray(parameter.type) ? parameter.name : '__array_${parameter.name}';

	static function inputArraySetup(parameter:HxiParameter, abi:HxiAbi, profile:HxiProjectionProfile,
			packed:Bool = false):Array<String> {
		if (isByteArray(parameter.type))
			return [];
		var name = parameter.name;
		if (HxiCNativeEmitter.utf8ArrayPointer(parameter.type)) {
			var pointerSize = Math.trunc(abi.pointerBits / 8);
			return [
				'if ($name.length > ${maxArrayCount(pointerSize)}) throw new std.Exception("HXI input array exceeds the 256 MiB safety limit"); var __array_$name = __hxi_struct_storage(__hxi_struct_alloc($name.length * $pointerSize)); var __array_roots_$name = __hxi_struct_roots(__array_$name, $name.length + 1); for (__index in 0...$name.length) { var __text = __hxi_struct_utf8_copy($name[__index]); __array_roots_$name[__index + 1] = __text; __hxi_struct_set_borrowed_bytes(__array_$name, __index * $pointerSize, __text); }'
			];
		}
		var element = arrayElementInfo(parameter.type, abi, profile);
		if (element.structure)
			return [
				packed
					? 'if ($name.length > ${maxArrayCount(element.size)}) throw new std.Exception("HXI input array exceeds the 256 MiB safety limit"); var __array_$name = $name.__hxi_bytes();'
					: 'if ($name.length > ${maxArrayCount(element.size)}) throw new std.Exception("HXI input array exceeds the 256 MiB safety limit"); var __array_$name = ${element.haxeType}.arrayOf($name);'
			];
		var access = HxiCNativeEmitter.structAccess(element.code),
			value = element.code == 15
				? '$name[__index] ? 1 : 0' : element.flagsMask != null || element.enumDecoder != null
				? '$name[__index].rawValue' : '$name[__index]';
		return [
			'if ($name.length > ${maxArrayCount(element.size)}) throw new std.Exception("HXI input array exceeds the 256 MiB safety limit"); var __array_$name = __hxi_struct_alloc($name.length * ${element.size}); for (__index in 0...$name.length) __hxi_struct_set$access(__array_$name, __index * ${element.size}, $value);'
		];
	}

	static function arrayPointeeType(type:compiler.ffi.hxi.HxiModel.HxiType):Null<compiler.ffi.hxi.HxiModel.HxiType>
		return switch type {
			case Const(element) | Nullable(element): arrayPointeeType(element);
			case Pointer(element): stripArrayConst(element);
			case _: null;
		};

	static function stripArrayConst(type:compiler.ffi.hxi.HxiModel.HxiType):compiler.ffi.hxi.HxiModel.HxiType
		return switch type {
			case Const(element): stripArrayConst(element);
			case _: type;
		};

	static function arrayCountValue(countType:compiler.ffi.hxi.HxiModel.HxiType, length:String, abi:HxiAbi):String
		return switch abi.classify(countType) {
			case _: length;
		};

	static function maxArrayCount(stride:Int):Int
		return Math.trunc(268435456 / stride);

	static function unsignedCountLimit(type:compiler.ffi.hxi.HxiModel.HxiType, abi:HxiAbi):Null<Int>
		return switch abi.classify(type) {
			case IntegerValue(bits, Unsigned) if (bits < 32): (1 << bits) - 1;
			case _: null;
		};

	static function arrayValueRead(element:ProjectedArrayElement, bytes:String, index:String, modelName:String):String {
		var offset = '$index * ${element.size}';
		if (element.structure)
			return '${element.haxeType}.__hxi_attach($modelName.__hxi_struct_slice($bytes, $offset, ${element.size}))';
		var access = HxiCNativeEmitter.structAccess(element.code),
			read = '$modelName.__hxi_struct_get$access($bytes, $offset)';
		if (element.code == 15)
			return '$read != 0';
		if (element.flagsMask != null)
			return HxiCNativeEmitter.nativeFlagsRead(element.haxeType, read, element.flagsMask);
		if (element.enumDecoder != null)
			return '${element.enumDecoder}($read)';
		return (element.haxeType == "Int" || element.haxeType == "Float"
			|| element.haxeType == "Int64") ? read : 'cast $read';
	}

	static function isByteElement(type:compiler.ffi.hxi.HxiModel.HxiType):Bool
		return switch type {
			case Const(element): isByteElement(element);
			case Primitive("void" | "u8"): true;
			case _: false;
		};
}
