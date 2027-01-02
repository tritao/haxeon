package compiler.ffi.hxi;

import std.text.StringBuilder;
import compiler.core.InternalError;
import compiler.ffi.HaxeProjectionModel;
import compiler.ffi.HaxeProjectionModel.ProjectedHandleKind;
import compiler.ffi.hxi.HxiModel.HxiDeclaration;
import compiler.ffi.hxi.HxiModel.HxiField;
import compiler.ffi.hxi.HxiModel.HxiInterface;

/** Tracks which struct/pointer/UTF-8 runtime helpers a projected module requires. */
typedef HxiStructHelperUsage = {
	var structAccesses:Map<String, {type:String, setterType:String}>;
	var usesNestedStructures:Bool;
	var usesPointerFields:Bool;
	var usesOwnedPointerSlots:Bool;
	var usesUtf8Fields:Bool;
	var usesUtf8StringCopies:Bool;
	var usesBorrowedBuffers:Bool;
}

/** Emits HXI constants, enums, flags, opaque/value handles, structures, struct buffers, and struct runtime helpers. */
class HxiTypeEmitter {
	public static function createHelperUsage():HxiStructHelperUsage
		return {
			structAccesses: [],
			usesNestedStructures: false,
			usesPointerFields: false,
			usesOwnedPointerSlots: false,
			usesUtf8Fields: false,
			usesUtf8StringCopies: false,
			usesBorrowedBuffers: false
		};

	public static function emitConstants(output:StringBuilder, model:HxiInterface,
			constants:Array<{name:String, value:String}>, profile:HxiProjectionProfile):Void {
		if (constants.length == 0)
			return;
		output.append('class ${HxiNameValidator.upperFirst(model.name)}Constants {\n');
		for (constant in constants) {
			HxiNameValidator.emitDocumentation(output, model, constant.name, "\t");
			output.append('\tpublic static inline final ${HxiNameValidator.projectedConstantName(constant.name, profile)}:Int = ${constant.value};\n');
		}
		output.append('}\n');
	}

	public static function emitFlagsHelpers(output:StringBuilder, enumDeclarations:Array<HxiDeclaration>, abi:HxiAbi,
			profile:HxiProjectionProfile):Void {
		for (declaration in enumDeclarations)
			switch declaration {
				case Enumeration(name, representation, true, _, _):
					var value = abi.classify(Named(name)),
						projected = HxiCNativeEmitter.project(value, false, profile),
						mask = HxiCNativeEmitter.nativeFlagsMask(value, abi);
					if (projected == null || mask == null)
						throw new InternalError("Missing native flags projection");
					var layout = abi.layout(representation);
					if (layout == null)
						throw new InternalError("Missing native flags layout");
					var rawType = layout.size == 8 ? "Int64" : "Int";
					output.append('/** Native boundary: discard bits not declared by this interface; fromRaw remains strict. */\n');
					output.append('@:pure inline function __hxi_flags_from_native_$name(value:$rawType):${projected.haxeType} return ${HxiCNativeEmitter.nativeFlagsRead(projected.haxeType, "value", mask)};\n');
				default:
			}
	}

	public static function emitEnumDecoders(output:StringBuilder, plan:HaxeProjectionModel, functionModule:String,
			splitTypes:Bool):Void {
		var abi = plan.abi,
			profile = plan.profile,
			emittedEnumDecoders = false,
			enumDecoderModule = functionModule;
		var typeModule = profile.typeModule;
		if (splitTypes && typeModule != null)
			enumDecoderModule = typeModule;
		for (declaration in plan.enums)
			if (!declaration.flags) {
				if (!emittedEnumDecoders) {
					output.append('class ${HxiNameValidator.upperFirst(enumDecoderModule)}EnumDecoders {\n');
					emittedEnumDecoders = true;
				}
				var projected = HxiNameValidator.projectedTypeReferenceName(declaration.name, profile),
					wide = abi.classify(Named(declaration.nativeName)).match(EnumerationValue(_, 64, _));
				var guard = HxiCNativeEmitter.nativeEnumCodeGuard([for (value in declaration.values) value.value],
					wide);
				output.append('public static function decode${declaration.name}(value:${wide ? "Int64" : "Int"}):$projected {\n');
				output.append('if ($guard) return cast value;\n');
				output.append('throw new std.Exception("Unknown native enum ${declaration.nativeName} value"); }\n');
			}
		if (emittedEnumDecoders)
			output.append('}\n');
	}

	public static function emitOpaqueHandles(output:StringBuilder, plan:HaxeProjectionModel,
			opaqueDeclarations:Array<HxiDeclaration>, pointerCloseHelper:String, pointerIsClosedHelper:String):Void {
		var model = plan.source;
		for (declaration in opaqueDeclarations)
			switch declaration {
				case Opaque(name, _):
					var projectedHandle =
						plan.handles.find(handle -> handle.nativeName == name && handle.kind == OpaqueHandle);
					if (projectedHandle == null)
						throw new InternalError('Missing projected opaque handle "$name"');
					var projectedName = projectedHandle.name;
					HxiNameValidator.emitDocumentation(output, model, name);
					output.append('abstract $projectedName(runtime.NativeHandle<"native_pointer">) {\n');
					output.append('\tpublic inline function isClosed():Bool return ${model.name}.$pointerIsClosedHelper(cast this);\n');
					output.append('}\n');
					var ownedName = projectedHandle.ownedName;
					output.append('abstract $ownedName(runtime.NativeHandle<"native_pointer">) {\n');
					output.append('\tpublic inline function borrow():$projectedName return cast this;\n');
					output.append('\tpublic inline function close():Bool return ${model.name}.$pointerCloseHelper(cast this);\n');
					output.append('\tpublic inline function isClosed():Bool return ${model.name}.$pointerIsClosedHelper(cast this);\n');
					output.append('}\n');
				case _:
			}
	}

	public static function emitOpaqueHandleHelpers(output:StringBuilder, opaqueDeclarations:Array<HxiDeclaration>,
			pointerCloseHelper:String, pointerIsClosedHelper:String):Void {
		if (opaqueDeclarations.length != 0) {
			output.append('@:hlNative("haxeon_runtime", "native_pointer_close") extern function $pointerCloseHelper(pointer:runtime.NativeHandle<"native_pointer">):Bool;\n');
			output.append('@:hlNative("haxeon_runtime", "native_pointer_is_closed") extern function $pointerIsClosedHelper(pointer:runtime.NativeHandle<"native_pointer">):Bool;\n');
		}
	}

	public static function emitEnums(output:StringBuilder, plan:HaxeProjectionModel,
			enumDeclarations:Array<HxiDeclaration>):Void {
		var model = plan.source, abi = plan.abi, profile = plan.profile;
		for (declaration in enumDeclarations)
			switch declaration {
				case Enumeration(name, representation, flags, values, _):
					var projectedEnum = plan.enums.find(value -> value.nativeName == name);
					if (projectedEnum == null)
						throw new InternalError('Missing projected enum "$name"');
					var underlying = HxiCNativeEmitter.project(abi.classify(representation), false, profile);
					if (underlying == null)
						continue;
					var projectedName = projectedEnum.name,
						bits = switch abi.classify(representation) {
							case IntegerValue(valueBits, _): valueBits;
							case _: 0;
						};
					HxiNameValidator.emitDocumentation(output, model, name);
					// A closed set of codes is a raw-value enum; combinable bits stay Flags.
					var rawEnum = !flags && underlying.haxeType == "Int";
					output.append(flags
						? 'enum abstract $projectedName(${underlying.haxeType}) implements Flags {\n'
						: rawEnum ? 'enum $projectedName:Int {\n'
						: 'enum abstract $projectedName(${underlying.haxeType}) {\n');
					for (value in values) {
						HxiNameValidator.emitDocumentation(output, model, '$name.${value.name}', "\t");
						var projectedValue = HxiNameValidator.projectedEnumValueName(projectedEnum, value.name),
							literal = bits == 64 ? HxiCNativeEmitter.int64Literal(value.value)
								: HxiCNativeEmitter.int64PartAsInt(value.value);
						output.append(rawEnum
							? '\t$projectedValue = $literal;\n' : '\tvar $projectedValue = $literal;\n');
					}
					output.append('}\n');
				case _:
			}
	}

	public static function emitValueHandles(output:StringBuilder, plan:HaxeProjectionModel,
			handleDeclarations:Array<HxiDeclaration>):Void {
		var model = plan.source, abi = plan.abi, profile = plan.profile;
		for (declaration in handleDeclarations)
			switch declaration {
				case Handle(name, _, _, _):
					var projectedHandle =
						plan.handles.find(handle -> handle.nativeName == name && handle.kind == ValueHandle);
					if (projectedHandle == null)
						throw new InternalError('Missing projected value handle "$name"');
					var projectedName = projectedHandle.name;
					HxiNameValidator.emitDocumentation(output, model, name);
					// Keep handles nominal at the Haxe boundary. Explicit construction and
					// rawValue provide deliberate escape hatches without allowing two
					// unrelated resource handles to flow through their shared Int ABI.
					output.append('abstract $projectedName(Int) {\n');
					output.append('\tpublic inline function new(value:Int = 0) this = value;\n');
					output.append('\tpublic static inline function invalid():$projectedName return new $projectedName();\n');
					output.append('\tpublic inline function isValid():Bool return cast(this, Int) != 0;\n');
					output.append('\tpublic var rawValue(get, never):Int;\n\tinline function get_rawValue():Int return cast this;\n');
					output.append('}\n');
					if (projectedHandle.owned != null) {
						var ownedName = projectedHandle.owned.name,
							destroySymbol = projectedHandle.owned.destroy;
						var destroyFunction = HxiNameValidator.functionDeclarationForSymbol(model.declarations,
							destroySymbol),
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
								var projected = HxiCNativeEmitter.project(value, true, profile);
								if (projected == null)
									throw new InternalError('Unsupported destroy result for handle "$name"');
								projected.haxeType;
						},
							destroyFunctionName = HxiNameValidator.projectedFunctionName(destroyName, profile),
							closeReturnType = closeResultValue == null ? "Bool" : 'Null<$closeResultValue>';
						output.append('class $ownedName {\n');
						output.append('\tprivate var __handle:$projectedName;\n');
						output.append('\tprivate var __closed:Bool = false;\n');
						output.append('\tprivate function new(handle:$projectedName) this.__handle = handle;\n');
						output.append('\tpublic static function adopt(handle:$projectedName):$ownedName return new $ownedName(handle);\n');
						output.append('\tpublic function borrow():$projectedName return this.__handle;\n');
						output.append('\tpublic var rawValue(get, never):Int;\n\tfunction get_rawValue():Int return this.__handle.rawValue;\n');
						output.append('\tpublic function isClosed():Bool return this.__closed;\n');
						output.append('\tpublic function close():$closeReturnType {\n');
						output.append('\t\tif (this.__closed) return ${closeResultValue == null ? "false" : "null"};\n');
						output.append('\t\tthis.__closed = true;\n');
						output.append('\t\tvar __value = this.__handle;\n');
						output.append('\t\tthis.__handle = $projectedName.invalid();\n');
						if (closeResultValue == null) {
							output.append('\t\tif (__value.isValid()) ${model.name}.$destroyFunctionName(__value);\n');
							output.append('\t\treturn true;\n');
						} else {
							output.append('\t\tif (__value.isValid()) return ${model.name}.$destroyFunctionName(__value);\n');
							output.append('\t\treturn null;\n');
						}
						output.append('\t}\n');
						output.append('}\n');
					}
				case _:
			}
	}

	public static function emitStructures(output:StringBuilder, emitTypes:Bool, plan:HaxeProjectionModel,
			structureDeclarations:Array<HxiDeclaration>, declarations:Map<String, HxiDeclaration>, pointerSize:Int,
			usage:HxiStructHelperUsage):Void {
		var model = plan.source, abi = plan.abi, profile = plan.profile;
		var target = emitTypes ? output : new StringBuilder();
		for (declaration in structureDeclarations)
			switch declaration {
				case Structure(name, fields, _):
					var size = abi.structLayout(name).size,
						projectedStruct = plan.structures.find(value -> value.nativeName == name);
					if (projectedStruct == null)
						throw new InternalError('Missing projected structure "$name"');
					var fieldNames = [for (field in projectedStruct.fields) field.name],
						projectedName = projectedStruct.name,
						rootSlots = Math.ceil(size / pointerSize),
						pointerFree = HxiCNativeEmitter.pointerFreeValue(Named(name), declarations, []);
					HxiNameValidator.emitDocumentation(target, model, name);
					target.append('/** Managed storage; this struct value may be retained and reused across native calls. Native pointers derived from it are call-scoped. */\n');
					target.append('abstract $projectedName(std.bytes.Bytes) from std.bytes.Bytes to std.bytes.Bytes {\n');
					target.append('\tpublic static inline function byteSize():Int return $size;\n');
					if (pointerFree) {
						// The managed bytes own numeric storage; only pointer-bearing records need extra roots.
						target.append('\tpublic static inline function __hxi_attach(bytes:std.bytes.Bytes):$projectedName return cast bytes;\n');
						target.append('\tpublic static function arrayOf(values:Array<$projectedName>):$projectedName { var bytes = ${model.name}.__hxi_struct_alloc(values.length * $size); for (index in 0...values.length) ${model.name}.__hxi_struct_copy(bytes, index * $size, values[index], $size); return cast bytes; }\n');
					} else {
						// The roots, which keep alive what the pointer fields borrow, are made when the first is stored (ADR 0017).
						target.append('\tpublic static function __hxi_attach(bytes:std.bytes.Bytes):$projectedName return cast ${model.name}.__hxi_struct_storage(bytes);\n');
						target.append('\tpublic static function arrayOf(values:Array<$projectedName>):$projectedName { var storage = ${model.name}.__hxi_struct_alloc(values.length * $size); var bytes = ${model.name}.__hxi_struct_storage(storage); for (index in 0...values.length) { ${model.name}.__hxi_struct_copy(storage, index * $size, values[index], $size); ${model.name}.__hxi_struct_move_roots(values[index], 1, bytes, index * $rootSlots + 1, $rootSlots, values.length * $rootSlots + 1); } return cast bytes; }\n');
					}
					usage.usesNestedStructures = true;
					var sizeField = fields.find(field -> field.structSize),
						sizeInitialization = sizeField == null ? ""
							: ' ${model.name}.__hxi_struct_setI32(bytes, ${abi.fieldOffset(name, sizeField.name)}, $size);';
					var retainStorage = pointerFree ? ' this = bytes;'
						: ' this = ${model.name}.__hxi_struct_storage(bytes);';
					target.append('\tpublic inline function new() { var bytes = std.bytes.Bytes.alloc($size); for (index in 0...$size) bytes.set(index, 0);$sizeInitialization$retainStorage }\n');
					for (field in fields) {
						var projectedField = projectedStruct.fields.find(value -> value.nativeName == field.name);
						if (projectedField == null)
							throw new InternalError('Missing projected field "$name.${field.name}"');
						var fieldName = projectedField.name,
							fieldOffset = abi.fieldOffset(name, field.name);
						if (field.lengthField != null) {
							var pointed = HxiCNativeEmitter.structurePointerType(field.type, declarations, profile);
							if (pointed != null) {
								usage.usesPointerFields = true;
								var lengthField = fields.find(candidate -> candidate.name == field.lengthField);
								if (lengthField == null)
									throw new InternalError('Missing length field "${field.lengthField}"');
								var lengthValue = abi.classify(lengthField.type),
									lengthAccess = switch lengthValue {
										case IntegerValue(64, _): "I64";
										case IntegerValue(_, _): "I32";
										case _: throw new InternalError('Invalid length field "${lengthField.name}"');
									},
										lengthExpression = "values.length",
										rootSlot = Math.trunc(fieldOffset / pointerSize) + 1;
								HxiNameValidator.emitDocumentation(target, model, '$name.${field.name}', "\t");
								target.append('\tpublic function set_$fieldName(values:Array<$pointed>):Void { var bytes = $pointed.arrayOf(values); ${model.name}.__hxi_struct_roots(this, ${rootSlots + 1})[$rootSlot] = bytes; ${model.name}.__hxi_struct_set_borrowed_bytes(this, $fieldOffset, bytes); ${model.name}.__hxi_struct_set$lengthAccess(this, ${abi.fieldOffset(name, lengthField.name)}, $lengthExpression); }\n');
								var packedLength = "values.length";
								target.append('\tpublic function set_${fieldName}_packed(values:${pointed}Buffer):Void { var bytes = values.__hxi_bytes(); ${model.name}.__hxi_struct_roots(this, ${rootSlots + 1})[$rootSlot] = bytes; ${model.name}.__hxi_struct_set_borrowed_bytes(this, $fieldOffset, bytes); ${model.name}.__hxi_struct_set$lengthAccess(this, ${abi.fieldOffset(name, lengthField.name)}, $packedLength); }\n');
								continue;
							}
							var lengthField = fields.find(candidate -> candidate.name == field.lengthField);
							if (lengthField == null)
								throw new InternalError('Missing length field "${field.lengthField}"');
							var lengthValue = abi.classify(lengthField.type),
								lengthBytes = switch lengthValue {
									case IntegerValue(bits, _): Math.trunc(bits / 8);
									case _: throw new InternalError('Invalid length field "${lengthField.name}"');
								};
							var utf8Array = HxiCNativeEmitter.utf8PointerArray(field.type);
							if (utf8Array) {
								usage.usesUtf8Fields = true;
								usage.usesUtf8StringCopies = true;
								usage.usesPointerFields = true;
								var lengthAccess = lengthBytes == 8 ? "I64" : "I32",
									lengthExpression = "values.length",
									countExpression = lengthBytes == 8
										? '${model.name}.__hxi_struct_getI64(this, ${abi.fieldOffset(name, lengthField.name)}).toInt()'
										: '${model.name}.__hxi_struct_getI32(this, ${abi.fieldOffset(name, lengthField.name)})',
									rootSlot = Math.trunc(fieldOffset / pointerSize) + 1;
								HxiNameValidator.emitDocumentation(target, model, '$name.${field.name}', "\t");
								target.append('\tpublic function get_$fieldName():Array<String> { var __roots = ${model.name}.__hxi_struct_get_roots(this); var bytes = __roots == null ? null : __roots[$rootSlot]; var count = $countExpression; var values:Array<String> = []; if (bytes != null) for (index in 0...count) { var __item = ${model.name}.__hxi_struct_get_utf8(bytes, index * $pointerSize, false); if (__item != null) values.push(__item); } return values; }\n');
								target.append('\tpublic function set_$fieldName(values:Array<String>):Void { var bytes = ${model.name}.__hxi_struct_storage(${model.name}.__hxi_struct_alloc(values.length * $pointerSize)); var roots = ${model.name}.__hxi_struct_roots(bytes, values.length + 1); for (index in 0...values.length) { var __text = ${model.name}.__hxi_struct_utf8_copy(values[index]); ${model.name}.__hxi_struct_set_borrowed_bytes(bytes, index * $pointerSize, __text); roots[index + 1] = __text; } ${model.name}.__hxi_struct_roots(this, ${rootSlots + 1})[$rootSlot] = bytes; ${model.name}.__hxi_struct_set_borrowed_bytes(this, $fieldOffset, bytes); ${model.name}.__hxi_struct_set$lengthAccess(this, ${abi.fieldOffset(name, lengthField.name)}, $lengthExpression); }\n');
								continue;
							}
							usage.usesBorrowedBuffers = true;
							usage.usesPointerFields = true;
							var lengthAccess = lengthBytes == 8 ? "I64" : "I32",
								rootSlot = Math.trunc(fieldOffset / pointerSize) + 1,
								lengthExpression = "value.length";
							HxiNameValidator.emitDocumentation(target, model, '$name.${field.name}', "\t");
							target.append('\tpublic inline function get_${fieldName}_bytes():std.bytes.Bytes return ${model.name}.__hxi_struct_copy_pointer(this, $fieldOffset, ${abi.fieldOffset(name, lengthField.name)}, $lengthBytes);\n');
							target.append('\tpublic function set_${fieldName}_bytes(value:std.bytes.Bytes):Void { ${model.name}.__hxi_struct_roots(this, ${rootSlots + 1})[$rootSlot] = value; ${model.name}.__hxi_struct_set_borrowed_bytes(this, $fieldOffset, value); ${model.name}.__hxi_struct_set$lengthAccess(this, ${abi.fieldOffset(name, lengthField.name)}, $lengthExpression); }\n');
							continue;
						}
						var array = HxiCNativeEmitter.arrayType(field.type, declarations);
						if (array != null) {
							var nestedElement = HxiCNativeEmitter.structureType(array.element, declarations, profile,
								abi);
							if (nestedElement != null) {
								usage.usesNestedStructures = true;
								var nestedSlots = Math.ceil(nestedElement.size / pointerSize),
									baseSlot = Math.trunc(fieldOffset / pointerSize);
								HxiNameValidator.emitDocumentation(target, model, '$name.${field.name}', "\t");
								if (HxiCNativeEmitter.pointerFreeValue(array.element, declarations, [])) {
									target.append('\tpublic function get_${fieldName}(index:Int):${nestedElement.name} { if (index < 0 || index >= ${array.length}) throw new std.Exception("HXI array index out of bounds"); return cast ${model.name}.__hxi_struct_slice(this, $fieldOffset + index * ${nestedElement.size}, ${nestedElement.size}); }\n');
									target.append('\tpublic function set_${fieldName}(index:Int, value:${nestedElement.name}):Void { if (index < 0 || index >= ${array.length}) throw new std.Exception("HXI array index out of bounds"); ${model.name}.__hxi_struct_copy(this, $fieldOffset + index * ${nestedElement.size}, value, ${nestedElement.size}); }\n');
									continue;
								}
								target.append('\tpublic function get_${fieldName}(index:Int):${nestedElement.name} { if (index < 0 || index >= ${array.length}) throw new std.Exception("HXI array index out of bounds"); var offset = $fieldOffset + index * ${nestedElement.size}; var bytes = ${model.name}.__hxi_struct_storage(${model.name}.__hxi_struct_slice(this, offset, ${nestedElement.size})); ${model.name}.__hxi_struct_move_roots(this, $baseSlot + index * $nestedSlots + 1, bytes, 1, $nestedSlots, ${nestedSlots + 1}); return cast bytes; }\n');
								target.append('\tpublic function set_${fieldName}(index:Int, value:${nestedElement.name}):Void { if (index < 0 || index >= ${array.length}) throw new std.Exception("HXI array index out of bounds"); var offset = $fieldOffset + index * ${nestedElement.size}; ${model.name}.__hxi_struct_copy(this, offset, value, ${nestedElement.size}); ${model.name}.__hxi_struct_move_roots(value, 1, this, $baseSlot + index * $nestedSlots + 1, $nestedSlots, ${rootSlots + 1}); }\n');
								continue;
							}
							if (HxiCNativeEmitter.arrayType(array.element, declarations) != null)
								continue;
							var element = HxiCNativeEmitter.project(abi.classify(array.element), false, profile);
							if (element == null || element.code == 11)
								continue;
							var arrayAccess = HxiCNativeEmitter.structAccess(element.code),
								stride = HxiCNativeEmitter.structSize(element.code);
							if (arrayAccess == null || stride == 0)
								continue;
							var arrayIsHandle = HxiCNativeEmitter.isHandleAbi(abi.classify(array.element)),
								arrayRead = arrayIsHandle
									? 'cast ${model.name}.__hxi_struct_get${arrayAccess}(this, $fieldOffset + index * $stride)'
									: '${model.name}.__hxi_struct_get${arrayAccess}(this, $fieldOffset + index * $stride)',
								arrayWrite = (arrayIsHandle
									|| abi.isEnumValue(abi.classify(array.element))) ? "value.rawValue" : "value";
							var nativeMask = HxiCNativeEmitter.nativeFlagsMask(abi.classify(array.element), abi);
							if (nativeMask != null)
								arrayRead = HxiCNativeEmitter.nativeFlagsRead(element.haxeType, arrayRead, nativeMask);
							var decoder = HxiCNativeEmitter.nativeEnumDecoder(abi.classify(array.element), abi,
								profile);
							if (decoder != null)
								arrayRead = '$decoder($arrayRead)';
							usage.structAccesses.set(arrayAccess, {
								type: HxiCNativeEmitter.structAccessHaxeType(arrayAccess),
								setterType: HxiCNativeEmitter.structAccessHaxeType(arrayAccess)
							});
							HxiNameValidator.emitDocumentation(target, model, '$name.${field.name}', "\t");
							target.append('\tpublic inline function get_${fieldName}(index:Int):${element.haxeType} { if (index < 0 || index >= ${array.length}) throw new std.Exception("HXI array index out of bounds"); return $arrayRead; }\n');
							target.append('\tpublic inline function set_${fieldName}(index:Int, value:${element.haxeType}):Void { if (index < 0 || index >= ${array.length}) throw new std.Exception("HXI array index out of bounds"); ${model.name}.__hxi_struct_set${arrayAccess}(this, $fieldOffset + index * $stride, $arrayWrite); }\n');
							if (element.code == 1 || element.code == 2) {
								usage.usesNestedStructures = true;
								target.append('\tpublic inline function get_${fieldName}_bytes():std.bytes.Bytes return ${model.name}.__hxi_struct_slice(this, $fieldOffset, ${array.length});\n');
								target.append('\tpublic inline function set_${fieldName}_bytes(value:std.bytes.Bytes):Void ${model.name}.__hxi_struct_copy(this, $fieldOffset, value, ${array.length});\n');
							}
							continue;
						}
						var nested = HxiCNativeEmitter.structureType(field.type, declarations, profile, abi);
						if (nested != null) {
							usage.usesNestedStructures = true;
							var nestedSlots = Math.ceil(nested.size / pointerSize),
								baseSlot = Math.trunc(fieldOffset / pointerSize);
							HxiNameValidator.emitDocumentation(target, model, '$name.${field.name}', "\t");
							if (HxiCNativeEmitter.pointerFreeValue(field.type, declarations, [])) {
								target.append('\tpublic inline function get_$fieldName():${nested.name} return cast ${model.name}.__hxi_struct_slice(this, $fieldOffset, ${nested.size});\n');
								target.append('\tpublic inline function set_$fieldName(value:${nested.name}):Void ${model.name}.__hxi_struct_copy(this, $fieldOffset, value, ${nested.size});\n');
								continue;
							}
							target.append('\tpublic function get_$fieldName():${nested.name} { var bytes = ${model.name}.__hxi_struct_storage(${model.name}.__hxi_struct_slice(this, $fieldOffset, ${nested.size})); ${model.name}.__hxi_struct_move_roots(this, $baseSlot + 1, bytes, 1, $nestedSlots, ${nestedSlots + 1}); return cast bytes; }\n');
							target.append('\tpublic function set_$fieldName(value:${nested.name}):Void { ${model.name}.__hxi_struct_copy(this, $fieldOffset, value, ${nested.size}); ${model.name}.__hxi_struct_move_roots(value, 1, this, $baseSlot + 1, $nestedSlots, ${rootSlots + 1}); }\n');
							continue;
						}
						var value = HxiCNativeEmitter.project(abi.classify(field.type), false, profile);
						if (value != null && value.code == 15) {
							usage.structAccesses.set("I32", {type: "Int", setterType: "Int"});
							emitScalarProperty(target, model, name, field,
								HxiNameValidator.scalarPropertyName(fieldName, fieldNames), "Bool",
								'${model.name}.__hxi_struct_getI32(this, $fieldOffset) != 0',
								'${model.name}.__hxi_struct_setI32(this, $fieldOffset, value ? 1 : 0)', declarations);
							continue;
						}
						if (value != null && value.code == 13) {
							usage.usesUtf8Fields = true;
							emitScalarProperty(target, model, name, field,
								HxiNameValidator.scalarPropertyName(fieldName, fieldNames), value.haxeType,
								'cast ${model.name}.__hxi_struct_get_utf8(this, $fieldOffset, ${value.nullable})',
								'{ ${model.name}.__hxi_struct_roots(this, ${rootSlots + 1}); ${model.name}.__hxi_struct_set_utf8(this, $fieldOffset, value, ${value.nullable}); }',
								declarations);
							continue;
						}
						if (value != null && value.code == 11 && value.nativePointer && (switch (field.ownership) {
							case Borrowed: true;
							default: false;
						})) {
							usage.usesPointerFields = true;
							emitScalarProperty(target, model, name, field,
								HxiNameValidator.scalarPropertyName(fieldName, fieldNames), value.haxeType,
								'cast ${model.name}.__hxi_struct_get_pointer(this, $fieldOffset, ${value.nullable})',
								'${model.name}.__hxi_struct_set_pointer(this, $fieldOffset, cast value, ${value.nullable})',
								declarations);
							continue;
						}
						if (value == null || value.code == 11)
							continue;
						var access = HxiCNativeEmitter.structAccess(value.code);
						if (access == null)
							continue;
						var isHandle = HxiCNativeEmitter.isHandleAbi(abi.classify(field.type)),
							readExpression = isHandle
								? 'cast ${model.name}.__hxi_struct_get${access}(this, $fieldOffset)'
								: '${model.name}.__hxi_struct_get${access}(this, $fieldOffset)',
							writeExpression = (isHandle
								|| abi.isEnumValue(abi.classify(field.type))) ? "value.rawValue" : "value";
						var nativeMask = HxiCNativeEmitter.nativeFlagsMask(abi.classify(field.type), abi);
						if (nativeMask != null)
							readExpression = HxiCNativeEmitter.nativeFlagsRead(value.haxeType, readExpression,
								nativeMask);
						var decoder = HxiCNativeEmitter.nativeEnumDecoder(abi.classify(field.type), abi, profile);
						if (decoder != null)
							readExpression = '$decoder($readExpression)';
						usage.structAccesses.set(access, {
							type: HxiCNativeEmitter.structAccessHaxeType(access),
							setterType: HxiCNativeEmitter.structAccessHaxeType(access)
						});
						emitScalarProperty(target, model, name, field,
							HxiNameValidator.scalarPropertyName(fieldName, fieldNames), value.haxeType,
							readExpression,
							'${model.name}.__hxi_struct_set${access}(this, $fieldOffset, $writeExpression)',
							declarations);
					}
					target.append('}\n');
					var bufferSizeOffset = sizeField == null ? -1 : abi.fieldOffset(name, sizeField.name);
					if (pointerFree) {
						target.append('/** Owned contiguous records. The typed wrapper is erased; storage and bounds logic are shared. */\n@:forward(length, capacity) abstract ${projectedName}Buffer(runtime.StructBufferStorage) {\n');
						target.append('\tpublic function new(length:Int = 0) { this = new runtime.StructBufferStorage(length, $size, $bufferSizeOffset); }\n');
						target.append('\tpublic inline function __hxi_bytes():std.bytes.Bytes return this.bytes;\n');
						target.append('\tpublic inline function reserve(minCapacity:Int):Void this.reserve(minCapacity);\n');
						target.append('\tpublic inline function resize(newLength:Int):Void this.resize(newLength);\n');
						target.append('\tpublic inline function truncate(newLength:Int):Void this.truncate(newLength);\n');
						target.append('\tpublic inline function clear():Void this.clear();\n');
						target.append('\tpublic function copy(index:Int):$projectedName return cast ${model.name}.__hxi_struct_slice(this.bytes, this.offset(index), $size);\n');
						target.append('\tpublic function set(index:Int, value:$projectedName):Void ${model.name}.__hxi_struct_copy(this.bytes, this.offset(index), value, $size);\n');
					} else {
						var managedPointerOffsets:Array<Int> = [];
						collectManagedPointerOffsets(Named(name), 0, declarations, abi, managedPointerOffsets, []);
						if (managedPointerOffsets.length > 0)
							usage.usesUtf8Fields = true;
						target.append('/** Owned contiguous records with managed root tracking. The typed wrapper is erased; storage and bounds logic are shared. */\n@:forward(length, capacity) abstract ${projectedName}Buffer(runtime.StructBufferStorage) {\n');
						target.append('\tpublic function new(length:Int = 0) { this = new runtime.StructBufferStorage(length, $size, $bufferSizeOffset, $rootSlots); }\n');
						target.append('\tpublic inline function __hxi_bytes():std.bytes.Bytes return this.bytes;\n');
						target.append('\tpublic inline function reserve(minCapacity:Int):Void this.reserve(minCapacity);\n');
						target.append('\tpublic function copy(index:Int):$projectedName { var offset = this.offset(index); var bytes = ${model.name}.__hxi_struct_storage(${model.name}.__hxi_struct_slice(this.bytes, offset, $size)); ${model.name}.__hxi_struct_move_roots(this.bytes, index * $rootSlots + 1, bytes, 1, $rootSlots, ${rootSlots + 1}); return cast bytes; }\n');
						target.append('\tpublic function set(index:Int, value:$projectedName):Void { var offset = this.offset(index); ${model.name}.__hxi_struct_copy(this.bytes, offset, value, $size); ${model.name}.__hxi_struct_move_roots(value, 1, this.bytes, index * $rootSlots + 1, $rootSlots, this.rootSlotCount()); }\n');
						target.append('\tpublic function truncate(newLength:Int):Void { this.checkTruncate(newLength); if (newLength < this.length) {');
						if (managedPointerOffsets.length > 0) {
							target.append(' if (${model.name}.__hxi_struct_get_roots(this.bytes) != null) for (index in newLength...this.length) { var base = index * $size;');
							for (ptrOffset in managedPointerOffsets)
								target.append(' ${model.name}.__hxi_struct_set_utf8(this.bytes, base + $ptrOffset, null, true);');
							target.append(' }');
						}
						target.append(' this.clearRootsRange(newLength, this.length); this.finishTruncate(newLength); } }\n');
						target.append('\tpublic inline function clear():Void truncate(0);\n');
						target.append('\tpublic function resize(newLength:Int):Void { if (newLength < this.length) truncate(newLength); else this.growTo(newLength); }\n');
					}
					for (field in fields) {
						var projectedField = projectedStruct.fields.find(value -> value.nativeName == field.name);
						if (projectedField == null)
							continue;
						var fieldName = projectedField.name,
							fieldOffset = abi.fieldOffset(name, field.name);
						if (field.lengthField != null) {
							var pointed = HxiCNativeEmitter.structurePointerType(field.type, declarations, profile);
							var lengthField = fields.find(candidate -> candidate.name == field.lengthField);
							if (lengthField == null)
								continue;
							var lengthValue = abi.classify(lengthField.type),
								lengthAccess = switch lengthValue {
									case IntegerValue(64, _): "I64";
									case IntegerValue(_, _): "I32";
									case _: continue;
								},
									lengthOffset = abi.fieldOffset(name, lengthField.name),
									rootSlot = Math.trunc(fieldOffset / pointerSize) + 1;
							if (pointed != null) {
								target.append('\tpublic function set_$fieldName(index:Int, values:Array<$pointed>):Void { var offset = this.offset(index); var bytes = $pointed.arrayOf(values); ${model.name}.__hxi_struct_roots(this.bytes, this.rootSlotCount())[index * $rootSlots + $rootSlot] = bytes; ${model.name}.__hxi_struct_set_borrowed_bytes(this.bytes, offset + $fieldOffset, bytes); ${model.name}.__hxi_struct_set$lengthAccess(this.bytes, offset + $lengthOffset, values.length); }\n');
								target.append('\tpublic function set_${fieldName}_packed(index:Int, values:${pointed}Buffer):Void { var offset = this.offset(index); var bytes = values.__hxi_bytes(); ${model.name}.__hxi_struct_roots(this.bytes, this.rootSlotCount())[index * $rootSlots + $rootSlot] = bytes; ${model.name}.__hxi_struct_set_borrowed_bytes(this.bytes, offset + $fieldOffset, bytes); ${model.name}.__hxi_struct_set$lengthAccess(this.bytes, offset + $lengthOffset, values.length); }\n');
								continue;
							}
							if (!HxiCNativeEmitter.utf8PointerArray(field.type))
								target.append('\tpublic function set_${fieldName}_bytes(index:Int, value:std.bytes.Bytes):Void { var offset = this.offset(index); ${model.name}.__hxi_struct_roots(this.bytes, this.rootSlotCount())[index * $rootSlots + $rootSlot] = value; ${model.name}.__hxi_struct_set_borrowed_bytes(this.bytes, offset + $fieldOffset, value); ${model.name}.__hxi_struct_set$lengthAccess(this.bytes, offset + $lengthOffset, value.length); }\n');
							continue;
						}
						var array = HxiCNativeEmitter.arrayType(field.type, declarations);
						if (array != null) {
							var nestedElement = HxiCNativeEmitter.structureType(array.element, declarations, profile,
								abi);
							if (nestedElement != null) {
								if (HxiCNativeEmitter.pointerFreeValue(array.element, declarations, [])) {
									target.append('\tpublic function set_$fieldName(index:Int, elementIndex:Int, value:${nestedElement.name}):Void { if (elementIndex < 0 || elementIndex >= ${array.length}) throw new std.Exception("HXI array index out of bounds"); ${model.name}.__hxi_struct_copy(this.bytes, this.offset(index) + $fieldOffset + elementIndex * ${nestedElement.size}, value, ${nestedElement.size}); }\n');
								} else {
									var nestedSlots = Math.ceil(nestedElement.size / pointerSize),
										baseSlot = Math.trunc(fieldOffset / pointerSize);
									target.append('\tpublic function set_$fieldName(index:Int, elementIndex:Int, value:${nestedElement.name}):Void { if (elementIndex < 0 || elementIndex >= ${array.length}) throw new std.Exception("HXI array index out of bounds"); var offset = this.offset(index) + $fieldOffset + elementIndex * ${nestedElement.size}; ${model.name}.__hxi_struct_copy(this.bytes, offset, value, ${nestedElement.size}); ${model.name}.__hxi_struct_move_roots(value, 1, this.bytes, index * $rootSlots + $baseSlot + elementIndex * $nestedSlots + 1, $nestedSlots, this.rootSlotCount()); }\n');
								}
								continue;
							}
							if (HxiCNativeEmitter.arrayType(array.element, declarations) != null)
								continue;
							var element = HxiCNativeEmitter.project(abi.classify(array.element), false, profile);
							if (element == null || element.code == 11)
								continue;
							var arrayAccess = HxiCNativeEmitter.structAccess(element.code),
								elementStride = HxiCNativeEmitter.structSize(element.code);
							if (arrayAccess == null || elementStride == 0)
								continue;
							var arrayWrite = (HxiCNativeEmitter.isHandleAbi(abi.classify(array.element))
								|| abi.isEnumValue(abi.classify(array.element))) ? "value.rawValue" : "value";
							target.append('\tpublic function set_$fieldName(index:Int, elementIndex:Int, value:${element.haxeType}):Void { if (elementIndex < 0 || elementIndex >= ${array.length}) throw new std.Exception("HXI array index out of bounds"); ${model.name}.__hxi_struct_set${arrayAccess}(this.bytes, this.offset(index) + $fieldOffset + elementIndex * $elementStride, $arrayWrite); }\n');
							if (element.code == 1 || element.code == 2)
								target.append('\tpublic function set_${fieldName}_bytes(index:Int, value:std.bytes.Bytes):Void ${model.name}.__hxi_struct_copy(this.bytes, this.offset(index) + $fieldOffset, value, ${array.length});\n');
							continue;
						}
						var nested = HxiCNativeEmitter.structureType(field.type, declarations, profile, abi);
						if (nested != null) {
							if (HxiCNativeEmitter.pointerFreeValue(field.type, declarations, [])) {
								target.append('\tpublic function set_$fieldName(index:Int, value:${nested.name}):Void ${model.name}.__hxi_struct_copy(this.bytes, this.offset(index) + $fieldOffset, value, ${nested.size});\n');
							} else {
								var nestedSlots = Math.ceil(nested.size / pointerSize),
									baseSlot = Math.trunc(fieldOffset / pointerSize);
								target.append('\tpublic function set_$fieldName(index:Int, value:${nested.name}):Void { var offset = this.offset(index) + $fieldOffset; ${model.name}.__hxi_struct_copy(this.bytes, offset, value, ${nested.size}); ${model.name}.__hxi_struct_move_roots(value, 1, this.bytes, index * $rootSlots + $baseSlot + 1, $nestedSlots, this.rootSlotCount()); }\n');
							}
							continue;
						}
						if (HxiCNativeEmitter.isConstFieldType(field.type, declarations))
							continue;
						var value = HxiCNativeEmitter.project(abi.classify(field.type), false, profile);
						if (value == null)
							continue;
						if (value.code == 13) {
							var skipNull = value.nullable
								? ' if (value == null && ${model.name}.__hxi_struct_get_roots(this.bytes) == null) return;'
								: "";
							target.append('\tpublic function set_$fieldName(index:Int, value:${value.haxeType}):Void { var offset = this.offset(index) + $fieldOffset;$skipNull ${model.name}.__hxi_struct_roots(this.bytes, this.rootSlotCount()); ${model.name}.__hxi_struct_set_utf8(this.bytes, offset, value, ${value.nullable}); }\n');
							continue;
						}
						if (value.code == 11 && value.nativePointer && (switch (field.ownership) {
							case Borrowed: true;
							default: false;
						})) {
							target.append('\tpublic function set_$fieldName(index:Int, value:${value.haxeType}):Void ${model.name}.__hxi_struct_set_pointer(this.bytes, this.offset(index) + $fieldOffset, cast value, ${value.nullable});\n');
							continue;
						}
						if (value.code == 11)
							continue;
						var access = value.code == 15 ? "I32" : HxiCNativeEmitter.structAccess(value.code);
						if (access == null)
							continue;
						var write = value.code == 15
							? "value ? 1 : 0" : (HxiCNativeEmitter.isHandleAbi(abi.classify(field.type))
							|| abi.isEnumValue(abi.classify(field.type))) ? "value.rawValue" : "value";
						target.append('\tpublic function set_$fieldName(index:Int, value:${value.haxeType}):Void ${model.name}.__hxi_struct_set${access}(this.bytes, this.offset(index) + $fieldOffset, $write);\n');
					}
					target.append('}\n');
				case _:
			}
	}

	public static function collectFunctionHelperUsage(functionDeclarations:Array<HxiDeclaration>, abi:HxiAbi,
			profile:HxiProjectionProfile, usage:HxiStructHelperUsage):Void {
		for (declaration in functionDeclarations)
			switch declaration {
				case Function(_, parameters, _, _, _, _, _, _):
					for (parameter in parameters)
						switch parameter.direction {
							case Out | InOut:
								var value = HxiWrapperEmitter.outputInfo(parameter, abi, profile);
								if (value.opaquePointer) {
									usage.usesPointerFields = true;
									if (value.owned)
										usage.usesOwnedPointerSlots = true;
								} else if (!value.structure) {
									var access = HxiCNativeEmitter.structAccess(value.code);
									if (access != null)
										usage.structAccesses.set(access, {
											type: HxiCNativeEmitter.structAccessHaxeType(access),
											setterType: HxiCNativeEmitter.structAccessHaxeType(access)
										});
								}
							case InArray(_) if (HxiCNativeEmitter.utf8ArrayPointer(parameter.type)):
								usage.usesNestedStructures = true;
								usage.usesUtf8StringCopies = true;
								usage.usesPointerFields = true;
							case OutBuffer(_):
								usage.usesNestedStructures = true;
							case InArray(_) if (!HxiCNativeEmitter.utf8ArrayPointer(parameter.type)
								&& !HxiWrapperEmitter.isByteArray(parameter.type)):
								usage.usesNestedStructures = true;
								var element = HxiWrapperEmitter.arrayElementInfo(parameter.type, abi, profile);
								if (!element.structure) {
									var access = HxiCNativeEmitter.structAccess(element.code);
									if (access != null)
										usage.structAccesses.set(access, {
											type: HxiCNativeEmitter.structAccessHaxeType(access),
											setterType: HxiCNativeEmitter.structAccessHaxeType(access)
										});
								}
							case InArray(_):
								usage.usesNestedStructures = true;
							case OutArray(_) if (HxiCNativeEmitter.utf8ArrayPointer(parameter.type)):
								usage.usesNestedStructures = true;
								usage.usesUtf8Fields = true;
							case OutArray(_):
								usage.usesNestedStructures = true;
								var element = HxiWrapperEmitter.arrayElementInfo(parameter.type, abi, profile);
								if (!element.structure) {
									var access = HxiCNativeEmitter.structAccess(element.code);
									if (access != null)
										usage.structAccesses.set(access, {
											type: HxiCNativeEmitter.structAccessHaxeType(access),
											setterType: HxiCNativeEmitter.structAccessHaxeType(access)
										});
								}
							case In:
						}
				case _:
			}
	}

	public static function emitStructRuntimeHelpers(output:StringBuilder, structureCount:Int, hasCallbacks:Bool,
			pointerOwnedSlotHelper:String, usage:HxiStructHelperUsage):Void {
		if (usage.usesNestedStructures) {
			output.append('@:hlNative("haxeon_runtime", "__bytes_alloc") extern function __hxi_struct_alloc(length:Int):std.bytes.Bytes;\n');
			output.append('@:hlNative("haxeon_runtime", "structSlice") extern function __hxi_struct_slice(bytes:std.bytes.Bytes, offset:Int, length:Int):std.bytes.Bytes;\n');
			output.append('@:hlNative("haxeon_runtime", "structCopy") extern function __hxi_struct_copy(bytes:std.bytes.Bytes, offset:Int, value:std.bytes.Bytes, length:Int):Void;\n');
		}
		if (structureCount > 0 || usage.usesUtf8StringCopies) {
			output.append('@:hlNative("haxeon_runtime", "structStorage") extern function __hxi_struct_storage(bytes:std.bytes.Bytes):std.bytes.Bytes;\n');
			output.append('@:hlNative("haxeon_runtime", "structGetRoots") extern function __hxi_struct_get_roots(bytes:std.bytes.Bytes):Null<Array<Null<std.bytes.Bytes>>>;\n');
			output.append('@:hlNative("haxeon_runtime", "structSetRoots") extern function __hxi_struct_set_roots(bytes:std.bytes.Bytes, roots:Array<Null<std.bytes.Bytes>>):Void;\n');
			output.append('/** The roots of structure storage `bytes`, made with `count` empty slots when it has none yet. */\n');
			output.append('function __hxi_struct_roots(bytes:std.bytes.Bytes, count:Int):Array<Null<std.bytes.Bytes>> { var roots = __hxi_struct_get_roots(bytes); if (roots != null) return roots; var made:Array<Null<std.bytes.Bytes>> = []; made.resize(count); __hxi_struct_set_roots(bytes, made); return made; }\n');
			output.append('/** Copies `count` root slots of `source` from `from` over those of `target` from `to`, making the target\'s (`targetSlots`) only when there is one to copy or to clear. */\n');
			output.append('function __hxi_struct_move_roots(source:std.bytes.Bytes, from:Int, target:std.bytes.Bytes, to:Int, count:Int, targetSlots:Int):Void { var sourceRoots = __hxi_struct_get_roots(source); if (sourceRoots == null && __hxi_struct_get_roots(target) == null) return; var targetRoots = __hxi_struct_roots(target, targetSlots); for (slot in 0...count) targetRoots[to + slot] = sourceRoots == null ? null : sourceRoots[from + slot]; }\n');
		}
		if (usage.usesPointerFields) {
			output.append('@:hlNative("haxeon_runtime", "structGetPointer") extern function __hxi_struct_get_pointer(bytes:std.bytes.Bytes, offset:Int, nullable:Bool):runtime.NativeHandle<"native_pointer">;\n');
			output.append('@:hlNative("haxeon_runtime", "structSetPointer") extern function __hxi_struct_set_pointer(bytes:std.bytes.Bytes, offset:Int, value:runtime.NativeHandle<"native_pointer">, nullable:Bool):Void;\n');
			output.append('@:hlNative("haxeon_runtime", "structSetBorrowedBytes") extern function __hxi_struct_set_borrowed_bytes(bytes:std.bytes.Bytes, offset:Int, value:std.bytes.Bytes):Void;\n');
		}
		if (usage.usesOwnedPointerSlots)
			output.append('@:hlNative("haxeon_runtime", "native_pointer_owned_from_slot") extern function $pointerOwnedSlotHelper(bytes:std.bytes.Bytes, offset:Int, library:String, symbol:String, signature:String, release:String, nullable:Bool):runtime.NativeHandle<"native_pointer">;\n');
		if (usage.usesUtf8Fields) {
			output.append('@:hlNative("haxeon_runtime", "structGetUtf8") extern function __hxi_struct_get_utf8(bytes:std.bytes.Bytes, offset:Int, nullable:Bool):Null<String>;\n');
			output.append('@:hlNative("haxeon_runtime", "structSetUtf8") extern function __hxi_struct_set_utf8(bytes:std.bytes.Bytes, offset:Int, value:Null<String>, nullable:Bool):Void;\n');
		}
		if (usage.usesUtf8StringCopies)
			output.append('@:hlNative("haxeon_runtime", "structUtf8Copy") extern function __hxi_struct_utf8_copy(value:String):std.bytes.Bytes;\n');
		if (usage.usesBorrowedBuffers)
			output.append('@:hlNative("haxeon_runtime", "structCopyPointer") extern function __hxi_struct_copy_pointer(bytes:std.bytes.Bytes, pointerOffset:Int, lengthOffset:Int, lengthBytes:Int):std.bytes.Bytes;\n');
		if (hasCallbacks)
			HxiCallbackEmitter.emitCallbackCreateExtern(output);
		for (access in ["I8", "U8", "I16", "U16", "I32", "I64", "F32", "F64"]) {
			var types = usage.structAccesses.get(access);
			if (types == null)
				continue;
			output.append('@:hlNative("haxeon_runtime", "get$access") extern function __hxi_struct_get$access(bytes:std.bytes.Bytes, offset:Int):${types.type};\n');
			output.append('@:hlNative("haxeon_runtime", "set$access") extern function __hxi_struct_set$access(bytes:std.bytes.Bytes, offset:Int, value:${types.setterType}):Void;\n');
		}
	}

	static function emitScalarProperty(output:StringBuilder, model:HxiInterface, recordName:String, field:HxiField,
			name:String, type:String, read:String, write:String, declarations:Map<String, HxiDeclaration>):Void {
		var writable = !HxiCNativeEmitter.isConstFieldType(field.type, declarations);
		HxiNameValidator.emitDocumentation(output, model, '$recordName.${field.name}', "\t");
		output.append('\tpublic var $name(get, ${writable ? "set" : "never"}):$type;\n');
		output.append('\tpublic inline function get_$name():$type return $read;\n');
		if (writable)
			output.append('\tpublic inline function set_$name(value:$type):$type { $write; return value; }\n');
	}

	static function collectManagedPointerOffsets(type:compiler.ffi.hxi.HxiModel.HxiType, baseOffset:Int,
			declarations:Map<String, HxiDeclaration>, abi:HxiAbi, outOffsets:Array<Int>,
			visiting:Map<String, Bool>):Void {
		switch type {
			case Const(element) | Nullable(element):
				collectManagedPointerOffsets(element, baseOffset, declarations, abi, outOffsets, visiting);
			case Named(name):
				if (visiting.exists(name))
					return;
				visiting.set(name, true);
				switch declarations.get(name) {
					case Alias(_, target, _):
						collectManagedPointerOffsets(target, baseOffset, declarations, abi, outOffsets, visiting);
					case Structure(_, fields, _):
						for (field in fields) {
							var fieldOffset = baseOffset + abi.fieldOffset(name, field.name);
							if (field.lengthField != null) {
								outOffsets.push(fieldOffset);
								continue;
							}
							var array = HxiCNativeEmitter.arrayType(field.type, declarations);
							if (array != null) {
								var elementName = HxiCNativeEmitter.structureName(array.element, declarations);
								if (elementName != null) {
									var elementSize = abi.structLayout(elementName).size;
									for (elementIndex in 0...array.length)
										collectManagedPointerOffsets(Named(elementName),
											fieldOffset + elementIndex * elementSize, declarations, abi, outOffsets,
											visiting);
								}
								continue;
							}
							var nestedName = HxiCNativeEmitter.structureName(field.type, declarations);
							if (nestedName != null) {
								collectManagedPointerOffsets(Named(nestedName), fieldOffset, declarations, abi,
									outOffsets, visiting);
								continue;
							}
							switch abi.classify(field.type) {
								case Utf8Value(_):
									outOffsets.push(fieldOffset);
								case _:
							}
						}
					case _:
				}
				visiting.remove(name);
			case _:
		}
	}
}
