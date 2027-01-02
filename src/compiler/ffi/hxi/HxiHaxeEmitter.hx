package compiler.ffi.hxi;

import compiler.ffi.HaxeProjectionModel;
import compiler.ffi.hxi.HxiAbi.HxiAbiValue;
import compiler.ffi.hxi.HxiModel.HxiDeclaration;
import compiler.ffi.hxi.HxiModel.HxiEnumValue;
import compiler.ffi.hxi.HxiModel.HxiInterface;
import compiler.ffi.hxi.HxiModel.HxiParameter;
import compiler.ffi.hxi.HxiModel.HxiType;
import compiler.ffi.hxi.HxiNativeSignature.HxiFunctionAbi;
import compiler.ffi.hxi.HxiProjectionProfile.HxiResultErrorProjection;
import compiler.ir.Ir.IrCNative;
import std.text.StringBuilder;

/** Projects bridgeable HXI functions into a synthetic, source-visible module. */
class HxiHaxeEmitter {
	public static function declarationName(declaration:HxiDeclaration):String
		return HxiNameValidator.declarationName(declaration);

	public static function functionNameForSymbol(declarations:Array<HxiDeclaration>, symbol:String):String
		return HxiNameValidator.functionNameForSymbol(declarations, symbol);

	public static function sortedKeys<T>(values:Map<String, T>):Array<String>
		return HxiNameValidator.sortedKeys(values);

	public static function isProjectedType(declaration:HxiDeclaration):Bool
		return HxiNameValidator.isProjectedType(declaration);

	public static function isEnumeration(declaration:HxiDeclaration):Bool
		return HxiNameValidator.isEnumeration(declaration);

	public static function isFunction(declaration:HxiDeclaration):Bool
		return HxiNameValidator.isFunction(declaration);

	public static function isConstant(declaration:HxiDeclaration):Bool
		return HxiNameValidator.isConstant(declaration);

	public static function validateTypePath(path:String, entry:String, projected:String, isLocal:Bool):Void
		HxiNameValidator.validateTypePath(path, entry, projected, isLocal);

	/** A function named by its full path (`pack.Type.function`), as a result policy's `failure` is. */
	public static function validateFunctionPath(path:String, entry:String, projected:String):Void
		HxiNameValidator.validateFunctionPath(path, entry, projected);

	public static function validateIdentifier(path:String, entry:String, projected:String):Void
		HxiNameValidator.validateIdentifier(path, entry, projected);

	public static function validateEnumValueIdentifier(path:String, entry:String, projected:String):Void
		HxiNameValidator.validateEnumValueIdentifier(path, entry, projected);

	public static function addProjectedName(path:String, scope:String, projected:String, origin:String,
			names:Map<String, String>, allowBuiltinTypeName:Bool = false):Void
		HxiNameValidator.addProjectedName(path, scope, projected, origin, names, allowBuiltinTypeName);

	@:noReturn
	public static function profileError(path:String, message:String):Void
		HxiNameValidator.profileError(path, message);

	public static inline function isOmitted(omitted:Null<Map<String, Bool>>, name:String):Bool
		return HxiNameValidator.isOmitted(omitted, name);

	public static function resultErrorProjection(type:HxiType,
			profile:Null<HxiProjectionProfile>):Null<HxiResultErrorProjection>
		return HxiNameValidator.resultErrorProjection(type, profile);

	public static function upperFirst(value:String):String
		return HxiNameValidator.upperFirst(value);

	public static function projectedFunctionName(value:String, profile:Null<HxiProjectionProfile>):String
		return HxiNameValidator.projectedFunctionName(value, profile);

	public static function projectedConstantName(value:String, profile:Null<HxiProjectionProfile>):String
		return HxiNameValidator.projectedConstantName(value, profile);

	public static function projectedFieldName(typeName:String, value:String,
			profile:Null<HxiProjectionProfile>):String
		return HxiNameValidator.projectedFieldName(typeName, value, profile);

	public static function scalarPropertyName(name:String, fields:Array<String>):String
		return HxiNameValidator.scalarPropertyName(name, fields);

	public static function enumTypeName(value:String, ?profile:HxiProjectionProfile):String
		return HxiNameValidator.enumTypeName(value, profile);

	public static function projectedTypeName(value:String, profile:Null<HxiProjectionProfile>):String
		return HxiNameValidator.projectedTypeName(value, profile);

	public static function projectedTypeReferenceName(value:String, profile:Null<HxiProjectionProfile>):String
		return HxiNameValidator.projectedTypeReferenceName(value, profile);

	public static function ownedTypeName(value:String, profile:Null<HxiProjectionProfile>):String
		return HxiNameValidator.ownedTypeName(value, profile);

	public static function enumValuePrefix(values:Array<HxiEnumValue>, ?profile:HxiProjectionProfile,
			?enumName:String):Array<String>
		return HxiNameValidator.enumValuePrefix(values, profile, enumName);

	public static function enumValueName(value:String, prefix:Array<String>, ?enumName:String,
			?profile:HxiProjectionProfile):String
		return HxiNameValidator.enumValueName(value, prefix, enumName, profile);

	public static function cNatives(model:HxiInterface, ?omitted:Map<String, Bool>,
			?visibleDeclarations:Map<String, HxiDeclaration>, ?providedAbi:HxiAbi,
			?profile:HxiProjectionProfile):Array<IrCNative>
		return HxiCNativeEmitter.cNatives(model, omitted, visibleDeclarations, providedAbi, profile);

	/** Returns the runtime signature descriptor used by dynamic native calls. */
	public static function nativeSignature(model:HxiInterface, functionAbi:HxiFunctionAbi):String
		return HxiCNativeEmitter.nativeSignature(model, functionAbi);

	public static function project(value:HxiAbiValue, allowVoid:Bool, ?profile:HxiProjectionProfile):Null<{
		haxeType:String,
		code:Int,
		nativePointer:Bool,
		nullable:Bool
	}>
		return HxiCNativeEmitter.project(value, allowVoid, profile);

	public static function hasOutput(parameters:Array<HxiParameter>):Bool
		return HxiWrapperEmitter.hasOutput(parameters);

	public static function hasGeneratedOutputResult(parameters:Array<HxiParameter>, result:HxiType):Bool
		return HxiWrapperEmitter.hasGeneratedOutputResult(parameters, result);

	public static function spanCompanionInputs(semantics:compiler.ffi
		.hxi.HxiSemantics.HxiSemanticFunction):Null<Map<Int, String>>
		return HxiWrapperEmitter.spanCompanionInputs(semantics);

	public static function spanElementType(value:HxiAbiValue, readable:Bool = false):Null<String>
		return HxiWrapperEmitter.spanElementType(value, readable);

	public static function queriedCountParameters(parameters:Array<HxiParameter>):Map<String, String>
		return HxiWrapperEmitter.queriedCountParameters(parameters);

	public static function byteArrayParameter(parameters:Array<HxiParameter>):Null<Int>
		return HxiWrapperEmitter.byteArrayParameter(parameters);

	public static function hasStructInputArray(parameters:Array<HxiParameter>,
			declarations:Map<String, HxiDeclaration>):Bool
		return HxiWrapperEmitter.hasStructInputArray(parameters, declarations);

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
		if (splitTypes && typeModule != null)
			result.push({
				path: packagePrefix + typeModule,
				source: sourceRaw(plan, "types"),
				origins: HxiSourceOrigins.forModule(plan, "types")
			});
		if (splitConstants && constantModule != null)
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
			emitTypes = moduleKind == null || moduleKind == "all" || moduleKind == "types" || (moduleKind == "functions"
				&& !splitTypes),
			emitConstants = moduleKind == null || moduleKind == "all" || moduleKind == "constants"
				|| (moduleKind == "functions" && !splitConstants);
		// On Wasm, native code calls a callback through an exported entry function, named as a module-level function.
		var callbackEntryModule = (profile == null || profile.packageName == null ? "" : profile.packageName + ".")
			+ functionModule;
		var callbackErrorType = (profile != null
			&& profile.callbackErrorType != null) ? profile.callbackErrorType : "HxiCallbackError",
			pointerCloseHelper = '__hxi_${model.name}_native_pointer_close',
			pointerIsClosedHelper = '__hxi_${model.name}_native_pointer_is_closed',
			pointerOwnedSlotHelper = '__hxi_${model.name}_native_pointer_owned_from_slot',
			output = new StringBuilder(),
			aggregateDescriptors:Map<String, String> = [],
			usage = HxiTypeEmitter.createHelperUsage();
		var declarations:Map<String, HxiDeclaration> = [],
			opaqueDeclarations:Array<HxiDeclaration> = [],
			functions:Map<String, HxiDeclaration> = [],
			constants:Array<{name:String, value:String}> = [],
			callbackDeclarations:Array<HxiDeclaration> = [],
			enumDeclarations:Array<HxiDeclaration> = [],
			handleDeclarations:Array<HxiDeclaration> = [],
			structureDeclarations:Array<HxiDeclaration> = [],
			functionDeclarations:Array<HxiDeclaration> = [],
			hasCallbacks = false;
		var pointerSize = Math.trunc(abi.pointerBits / 8);
		if (visibleDeclarations != null)
			for (name => declaration in visibleDeclarations)
				declarations.set(name, declaration);
		for (declaration in model.declarations)
			switch declaration {
				case Opaque(name, _):
					declarations.set(name, declaration);
					if (!HxiNameValidator.isOmitted(omitted, name))
						opaqueDeclarations.push(declaration);
				case Alias(name, _, _):
					declarations.set(name, declaration);
				case Function(name, _, _, _, _, _, _, _):
					functions.set(name, declaration);
					if (!HxiNameValidator.isOmitted(omitted, name))
						functionDeclarations.push(declaration);
				case Callback(name, _, _, _, _):
					declarations.set(name, declaration);
					if (!HxiNameValidator.isOmitted(omitted, name)) {
						callbackDeclarations.push(declaration);
						hasCallbacks = true;
					}
				case Constant(name, value, _):
					if (!HxiNameValidator.isOmitted(omitted, name))
						constants.push({name: name, value: value});
				case Enumeration(name, _, _, _, _):
					declarations.set(name, declaration);
					if (!HxiNameValidator.isOmitted(omitted, name))
						enumDeclarations.push(declaration);
				case Handle(name, _, _, _):
					declarations.set(name, declaration);
					if (!HxiNameValidator.isOmitted(omitted, name))
						handleDeclarations.push(declaration);
				case Structure(name, _, _):
					declarations.set(name, declaration);
					if (!HxiNameValidator.isOmitted(omitted, name))
						structureDeclarations.push(declaration);
				case _:
			}
		if (profile != null && profile.packageName != null)
			output.append('package ${profile.packageName};\n\n');
		output.append('// Generated semantic projection of ${model.name}. Do not edit.\n');
		for (dependency in model.dependencies) {
			var projectedDependency = profile == null ? null : profile.dependencyModules.get(dependency);
			output.append(projectedDependency == null
				? 'import $dependency;\n' : 'import $projectedDependency as $dependency;\n');
		}
		if (profile != null)
			for (dependency in HxiNameValidator.sortedKeys(profile.dependencyTypeModules))
				output.append('import ${profile.dependencyTypeModules.get(dependency)};\n');
		if (emitFunctions && splitTypes)
			output.append('import ${profile.packageName}.${profile.typeModule};\n');
		if (moduleKind == "types" && splitTypes)
			output.append('import ${profile.packageName}.${profile.functionModule} as ${model.name};\n');
		if (emitFunctions && profile != null && profile.packageName != null && !splitTypes)
			output.append('class ${profile.functionModule} {}\n');
		if (moduleKind == "types" && splitTypes)
			output.append('class ${profile.typeModule} {}\n');
		if (emitConstants)
			HxiTypeEmitter.emitConstants(output, model, constants, profile);
		if (emitFunctions)
			HxiTypeEmitter.emitFlagsHelpers(output, enumDeclarations, abi, profile);
		if (emitTypes)
			HxiTypeEmitter.emitEnumDecoders(output, plan, functionModule, splitTypes);
		HxiCallbackEmitter.emitCallbackErrorHelpers(output, emitFunctions, emitTypes, hasCallbacks, callbackErrorType);
		if (emitTypes)
			HxiTypeEmitter.emitOpaqueHandles(output, plan, opaqueDeclarations, pointerCloseHelper,
				pointerIsClosedHelper);
		if (emitFunctions)
			HxiTypeEmitter.emitOpaqueHandleHelpers(output, opaqueDeclarations, pointerCloseHelper,
				pointerIsClosedHelper);
		if (emitTypes)
			HxiCallbackEmitter.emitCallbackTypes(output, plan, callbackDeclarations, declarations,
				aggregateDescriptors, callbackErrorType, callbackEntryModule);
		if (emitFunctions) {
			HxiCallbackEmitter.emitWasmCallbackEntries(output, plan, callbackDeclarations, declarations,
				aggregateDescriptors);
			HxiCallbackEmitter.emitNativeCallbackEntries(output, plan, callbackDeclarations, declarations);
			HxiCallbackEmitter.emitCallbackExterns(output, plan, callbackDeclarations, declarations);
		}
		if (emitTypes) {
			HxiTypeEmitter.emitEnums(output, plan, enumDeclarations);
			HxiTypeEmitter.emitValueHandles(output, plan, handleDeclarations);
		}
		HxiTypeEmitter.emitStructures(output, emitTypes, plan, structureDeclarations, declarations, pointerSize, usage);
		HxiTypeEmitter.collectFunctionHelperUsage(functionDeclarations, abi, profile, usage);
		if (emitFunctions) {
			HxiTypeEmitter.emitStructRuntimeHelpers(output, structureDeclarations.length, hasCallbacks,
				pointerOwnedSlotHelper, usage);
			HxiWrapperEmitter.emitFunctions(output, plan, library, functionModule, pointerOwnedSlotHelper, functions,
				declarations, aggregateDescriptors);
		}
		var source = output.toString();
		if (moduleKind == "types" && splitTypes)
			source = source.replace('${profile.packageName}.${profile.typeModule}.', "");
		return source;
	}
}
