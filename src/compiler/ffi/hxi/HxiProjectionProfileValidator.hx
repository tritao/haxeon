package compiler.ffi.hxi;

import compiler.core.InternalError;
import compiler.ffi.hxi.HxiModel.HxiDeclaration;
import compiler.ffi.hxi.HxiModel.HxiInterface;
import compiler.ffi.hxi.HxiModel.HxiParameterDirection;
import compiler.ffi.hxi.HxiProjectionProfile;
import compiler.ffi.hxi.HxiProjectionProfile.HxiResultErrorProjection;

/** Validates the Haxe presentation profile independently from native ABI semantics. */
class HxiProjectionProfileValidator {
	/** Validate Haxe naming rules against the declarations the profile can project. */
	public static function validate(path:String, model:HxiInterface, ?omitted:Map<String, Bool>,
			?visibleDeclarations:Map<String, HxiDeclaration>,
			profile:HxiProjectionProfile):Void {
		if (profile.interfaceName != model.name)
			HxiHaxeEmitter.profileError(path,
				'names interface "${profile.interfaceName}" but was applied to "${model.name}"');
		for (dependency in HxiHaxeEmitter.sortedKeys(profile.dependencyModules)) {
			if (!model.dependencies.contains(dependency))
				HxiHaxeEmitter.profileError(path,
					'dependencyModules.$dependency does not name an HXI dependency of "${model.name}"');
			var projected = profile.dependencyModules.get(dependency);
			if (projected != null)
				HxiHaxeEmitter.validateTypePath(path, 'dependencyModules.$dependency', projected, false);
		}
		for (dependency in HxiHaxeEmitter.sortedKeys(profile.dependencyTypeModules)) {
			if (!model.dependencies.contains(dependency))
				HxiHaxeEmitter.profileError(path,
					'dependencyTypeModules.$dependency does not name an HXI dependency of "${model.name}"');
			var projected = profile.dependencyTypeModules.get(dependency);
			if (projected != null)
				HxiHaxeEmitter.validateTypePath(path, 'dependencyTypeModules.$dependency', projected, false);
		}

		var declarations:Map<String, HxiDeclaration> = [],
			local:Map<String, HxiDeclaration> = [];
		if (visibleDeclarations != null)
			for (name => declaration in visibleDeclarations)
				declarations.set(name, declaration);
		for (declaration in model.declarations) {
			var name = HxiHaxeEmitter.declarationName(declaration);
			declarations.set(name, declaration);
			local.set(name, declaration);
		}

		for (name in HxiHaxeEmitter.sortedKeys(profile.typeNames)) {
			var declaration = declarations.get(name),
				entry = 'typeNames.$name';
			if (declaration == null)
				HxiHaxeEmitter.profileError(path, '$entry references unknown HXI type "$name"');
			else {
				if (!HxiHaxeEmitter.isProjectedType(declaration))
					HxiHaxeEmitter.profileError(path, '$entry refers to "$name", which has no generated Haxe type');
				var projected = profile.typeNames.get(name);
				if (projected != null)
					HxiHaxeEmitter.validateTypePath(path, entry, projected, local.exists(name)
						&& !HxiHaxeEmitter.isOmitted(omitted, name));
			}
		}
		for (name in HxiHaxeEmitter.sortedKeys(profile.enumNames)) {
			var declaration = declarations.get(name),
				entry = 'enumNames.$name';
			if (declaration == null)
				HxiHaxeEmitter.profileError(path, '$entry references unknown HXI enum "$name"');
			else {
				if (!HxiHaxeEmitter.isEnumeration(declaration))
					HxiHaxeEmitter.profileError(path, '$entry refers to "$name", which is not an enum');
				var projected = profile.enumNames.get(name);
				if (projected != null)
					HxiHaxeEmitter.validateTypePath(path, entry, projected, local.exists(name)
						&& !HxiHaxeEmitter.isOmitted(omitted, name));
				var typeName = profile.typeNames.get(name);
				if (typeName != null && typeName != projected)
					HxiHaxeEmitter.profileError(path, '$entry conflicts with typeNames.$name');
			}
		}
		for (enumName in HxiHaxeEmitter.sortedKeys(profile.enumValueNames)) {
			var declaration = declarations.get(enumName),
				entry = 'enumValueNames.$enumName';
			if (declaration == null)
				HxiHaxeEmitter.profileError(path, '$entry references unknown HXI enum "$enumName"');
			var values = switch declaration {
				case Enumeration(_, _, _, values, _): values;
				case _:
					HxiHaxeEmitter.profileError(path, '$entry refers to "$enumName", which is not an enum');
					[];
			};
			if (!local.exists(enumName) || HxiHaxeEmitter.isOmitted(omitted, enumName))
				HxiHaxeEmitter.profileError(path,
					'$entry refers to an enum projected by a dependency; rename its values in that interface profile');
			var valueNames:Map<String, Bool> = [for (value in values) value.name => true];
			var configuredValues = profile.enumValueNames.get(enumName);
			if (configuredValues == null)
				HxiHaxeEmitter.profileError(path, '$entry must provide a value-name map');
			else {
				for (valueName in HxiHaxeEmitter.sortedKeys(configuredValues)) {
					if (!valueNames.exists(valueName))
						HxiHaxeEmitter.profileError(path, '$entry.$valueName references an unknown enum value');
					var projectedValue = configuredValues.get(valueName);
					if (projectedValue == null)
						HxiHaxeEmitter.profileError(path, '$entry.$valueName must provide a projected identifier');
					else
						HxiHaxeEmitter.validateEnumValueIdentifier(path, '$entry.$valueName', projectedValue);
				}
			}
		}
		for (name in HxiHaxeEmitter.sortedKeys(profile.functionNames)) {
			var declaration = local.get(name), entry = 'functionNames.$name';
			if (declaration == null)
				HxiHaxeEmitter.profileError(path, '$entry references an unknown function in this interface');
			else {
				if (!HxiHaxeEmitter.isFunction(declaration) || HxiHaxeEmitter.isOmitted(omitted, name))
					HxiHaxeEmitter.profileError(path,
						'$entry does not refer to a function projected by this interface');
				var projected = profile.functionNames.get(name);
				if (projected != null)
					HxiHaxeEmitter.validateIdentifier(path, entry, projected);
			}
		}
		for (key in HxiHaxeEmitter.sortedKeys(profile.fieldNames)) {
			var qualified = key.splitOnce("."),
				typeName = qualified == null ? "" : qualified.before,
				fieldName = qualified == null ? "" : qualified.after,
				entry = 'fieldNames.$typeName.$fieldName',
				declaration = local.get(typeName);
			if (typeName.isEmpty() || fieldName.isEmpty())
				HxiHaxeEmitter.profileError(path, 'fieldNames key "$key" must have the form "type.field"');
			var fields = switch declaration {
				case Structure(_, fields, _) if (!HxiHaxeEmitter.isOmitted(omitted, typeName)): fields;
				case null:
					HxiHaxeEmitter.profileError(path, '$entry references an unknown structure in this interface');
					[];
				case _:
					HxiHaxeEmitter.profileError(path,
						'$entry does not refer to a structure projected by this interface');
					[];
			};
			if (!fields.any(field -> field.name == fieldName))
				HxiHaxeEmitter.profileError(path, '$entry references an unknown structure field');
			var projectedField = profile.fieldNames.get(key);
			if (projectedField != null)
				HxiHaxeEmitter.validateIdentifier(path, entry, projectedField);
		}
		for (name in HxiHaxeEmitter.sortedKeys(profile.constantNames)) {
			var declaration = local.get(name), entry = 'constantNames.$name';
			if (declaration == null)
				HxiHaxeEmitter.profileError(path, '$entry references an unknown constant in this interface');
			else {
				if (!HxiHaxeEmitter.isConstant(declaration) || HxiHaxeEmitter.isOmitted(omitted, name))
					HxiHaxeEmitter.profileError(path,
						'$entry does not refer to a constant projected by this interface');
				var projectedConstant = profile.constantNames.get(name);
				if (projectedConstant != null)
					HxiHaxeEmitter.validateIdentifier(path, entry, projectedConstant);
			}
		}
		for (name in HxiHaxeEmitter.sortedKeys(profile.resultPolicies)) {
			var entry = 'resultPolicies.$name',
				declaration = declarations.get(name),
				policy = requiredResultPolicy(profile.resultPolicies, name, path),
				values = switch declaration {
					case Enumeration(_, _, _, values, _): values;
					case null:
						HxiHaxeEmitter.profileError(path, '$entry references an unknown result enum');
						[];
					case _:
						HxiHaxeEmitter.profileError(path, '$entry does not refer to an enum');
						[];
				};
			if (!values.any(value -> value.name == policy.successValue))
				HxiHaxeEmitter.profileError(path, '$entry.successValue references an unknown enum value');
			if (!model.declarations.any(declaration -> switch declaration {
				case Function(_, _, Named(resultName), _, _, _, _, _) if (resultName == name): true;
				case _: false;
			}))
				HxiHaxeEmitter.profileError(path,
				'$entry does not match the result type of any function in this interface');
			if (policy.checkedSuffix.isEmpty())
				HxiHaxeEmitter.profileError(path, '$entry.checkedSuffix must not be empty');
			HxiHaxeEmitter.validateFunctionPath(path, '$entry.failure', policy.failure);
			var diagnosticFunction = policy.diagnosticFunction;
			// One with a dot is a Haxe function, as `failure` is: that of an interface this one depends on.
			if (diagnosticFunction != null && diagnosticFunction.contains("."))
				HxiHaxeEmitter.validateFunctionPath(path, '$entry.diagnosticFunction', diagnosticFunction);
			else if (diagnosticFunction != null) {
				if (HxiHaxeEmitter.isOmitted(omitted, diagnosticFunction))
					HxiHaxeEmitter.profileError(path,
						'$entry cannot use omitted diagnostic function "$diagnosticFunction"');
				var diagnostic = local.get(diagnosticFunction);
				switch diagnostic {
					case Function(_, parameters, Primitive("utf8"), _, _, _, _, _) if (parameters.length == 0):
					case null:
						HxiHaxeEmitter.profileError(path,
							'$entry.diagnosticFunction references an unknown function in this interface');
					case _:
						HxiHaxeEmitter.profileError(path,
							'$entry.diagnosticFunction must be a zero-argument UTF-8 function in this interface');
				}
			}
		}

		var functionModuleNames:Map<String, String> = [],
			typeModuleNames:Map<String, String> = [],
			constantModuleNames:Map<String, String> = [],
			constantMembers:Map<String, String> = [],
			hasCallbacks = false,
			hasOpaqueTypes = false,
			hasOwnedPointerOutputs = false,
			hasConstants = false;
		var functionModule = profile.functionModule,
			typeModule = profile.typeModule;
		var splitTypes = typeModule != null && functionModule != null
			&& typeModule != functionModule,
			splitConstants = profile.constantModule != null
				&& functionModule != null
				&& profile.constantModule != functionModule,
			typeNames = splitTypes ? typeModuleNames : functionModuleNames,
			constantNames = splitConstants ? constantModuleNames : functionModuleNames;
		if (profile.packageName != null && !splitTypes && functionModule != null)
			HxiHaxeEmitter.addProjectedName(path, "module", functionModule, "generated module namespace type",
				functionModuleNames);
		if (splitTypes && typeModule != null)
			HxiHaxeEmitter.addProjectedName(path, "module", typeModule, "generated module namespace type",
				typeModuleNames);
		for (declaration in model.declarations)
			if (!HxiHaxeEmitter.isOmitted(omitted, HxiHaxeEmitter.declarationName(declaration)))
				switch declaration {
					case Callback(_, _, _, _, _):
						hasCallbacks = true;
					case Opaque(_, _):
						hasOpaqueTypes = true;
					case Function(_, parameters, _, _, _, _, _, _):
						if (parameters.any(parameter -> switch parameter.ownership {
							case Owned(_): true;
							case Borrowed | Unspecified: false;
						}))
							hasOwnedPointerOutputs = true;
					case Constant(_, _, _):
						hasConstants = true;
					case _:
				}
		if (hasCallbacks)
			HxiHaxeEmitter.addProjectedName(path,
				"module",
				profile != null && profile.callbackErrorType != null ? profile.callbackErrorType : "HxiCallbackError",
				"generated callback error type",
				typeNames);
		if (hasOpaqueTypes) {
			HxiHaxeEmitter.addProjectedName(path, "module", '__hxi_${model.name}_native_pointer_close',
				"opaque handle close helper", functionModuleNames);
			HxiHaxeEmitter.addProjectedName(path, "module", '__hxi_${model.name}_native_pointer_is_closed',
				"opaque handle state helper", functionModuleNames);
		}
		if (hasOwnedPointerOutputs)
			HxiHaxeEmitter.addProjectedName(path, "module", '__hxi_${model.name}_native_pointer_owned_from_slot',
				"owned opaque output helper",
				functionModuleNames);
		if (hasConstants)
			HxiHaxeEmitter.addProjectedName(path, "module", HxiHaxeEmitter.upperFirst(model.name) + "Constants",
				"generated constants type", constantNames);

		for (declaration in model.declarations) {
			var declarationName = HxiHaxeEmitter.declarationName(declaration);
			if (HxiHaxeEmitter.isOmitted(omitted, declarationName))
				continue;
			switch declaration {
				case Callback(name, _, _, _, _):
					var projected = HxiHaxeEmitter.projectedTypeName(name, profile);
					HxiHaxeEmitter.addProjectedName(path, "module", projected, 'callback "$name"', typeNames);
					HxiHaxeEmitter.addProjectedName(path, "module", projected + "Callback",
						'callback wrapper for "$name"', typeNames);
				case Enumeration(name, _, _, values, _):
					HxiHaxeEmitter.addProjectedName(path, "module", HxiHaxeEmitter.enumTypeName(name, profile),
						'enum "$name"', typeNames);
					var members:Map<String, String> = [],
						prefix = HxiHaxeEmitter.enumValuePrefix(values, profile, name);
					for (value in values)
						HxiHaxeEmitter.addProjectedName(path, 'enum "$name"',
							HxiHaxeEmitter.enumValueName(value.name, prefix, name, profile),
							'enum value "$name.${value.name}"', members, true);
				case Opaque(name, _):
					HxiHaxeEmitter.addProjectedName(path, "module", HxiHaxeEmitter.projectedTypeName(name, profile),
						'opaque type "$name"', typeNames);
					HxiHaxeEmitter.addProjectedName(path, "module", HxiHaxeEmitter.ownedTypeName(name, profile),
						'owned opaque type "$name"', typeNames);
				case Handle(name, _, destroySymbol, _):
					HxiHaxeEmitter.addProjectedName(path, "module", HxiHaxeEmitter.projectedTypeName(name, profile),
						'type "$name"', typeNames);
					if (destroySymbol != null) {
						HxiHaxeEmitter.addProjectedName(path, "module", HxiHaxeEmitter.ownedTypeName(name, profile),
							'owned value handle "$name"', typeNames);
						var destroyName = HxiHaxeEmitter.functionNameForSymbol(model.declarations, destroySymbol);
						if (HxiHaxeEmitter.isOmitted(omitted, destroyName))
							HxiHaxeEmitter.profileError(path,
								'cannot omit destroy function "$destroyName" while projecting owned value handle "$name"');
					}
				case Structure(name, fields, _):
					HxiHaxeEmitter.addProjectedName(path, "module", HxiHaxeEmitter.projectedTypeName(name, profile),
						'type "$name"', typeNames);
					var members:Map<String, String> = [];
					for (field in fields)
						HxiHaxeEmitter.addProjectedName(path, 'structure "$name"',
							HxiHaxeEmitter.projectedFieldName(name, field.name, profile),
							'structure field "$name.${field.name}"', members);
				case Function(name, parameters, result, _, _, _, functionPolicy, _):
					var publicName = HxiHaxeEmitter.projectedFunctionName(name, profile),
						resultSpan = functionPolicy.span;
					HxiHaxeEmitter.addProjectedName(path, "module", publicName, 'function "$name"',
						functionModuleNames);
					var resultPolicy = HxiHaxeEmitter.resultErrorProjection(result, profile);
					if (resultPolicy != null)
						HxiHaxeEmitter.addProjectedName(path, "module", publicName + resultPolicy.checkedSuffix,
							'checked result wrapper for "$name"',
							functionModuleNames);
					if (HxiHaxeEmitter.hasOutput(parameters))
						HxiHaxeEmitter.addProjectedName(path, "module", '__hxi_raw_$name', 'raw wrapper for "$name"',
							functionModuleNames);
					if (HxiHaxeEmitter.hasGeneratedOutputResult(parameters, result))
						HxiHaxeEmitter.addProjectedName(path, "module",
							HxiHaxeEmitter.upperFirst(publicName) + "OutResult", 'output result type for "$name"',
							functionModuleNames);
					if (HxiHaxeEmitter.byteArrayParameter(parameters) != null)
						HxiHaxeEmitter.addProjectedName(path, "module", publicName + "_slice",
							'byte-slice wrapper for "$name"', functionModuleNames);
					if (HxiHaxeEmitter.hasStructInputArray(parameters, declarations)) {
						HxiHaxeEmitter.addProjectedName(path, "module", publicName + "_packed",
							'packed struct-array wrapper for "$name"', functionModuleNames);
						if (resultPolicy != null)
							HxiHaxeEmitter.addProjectedName(path, "module",
								publicName + "_packed" + resultPolicy.checkedSuffix,
								'checked packed struct-array wrapper for "$name"', functionModuleNames);
					}
					if (parameters.any(parameter -> parameter.direction.match(InArray(_)))) {
						HxiHaxeEmitter.addProjectedName(path, "module", publicName + "_span",
							'span wrapper for "$name"', functionModuleNames);
						HxiHaxeEmitter.addProjectedName(path, "module", '__hxi_span_$name', 'raw span call for "$name"',
							functionModuleNames);
					}
					if (resultSpan != null)
						HxiHaxeEmitter.addProjectedName(path, "module", '__hxi_raw_$name',
							'raw span result call for "$name"', functionModuleNames);
				case Constant(name, _, _):
					HxiHaxeEmitter.addProjectedName(path, "constants",
						HxiHaxeEmitter.projectedConstantName(name, profile), 'constant "$name"',
						constantMembers);
				case _:
			}
		}
	}

	static function requiredResultPolicy(values:Map<String, HxiResultErrorProjection>, name:String,
			path:String):HxiResultErrorProjection {
		var policy = values.get(name);
		if (policy == null)
			throw new InternalError('Invalid Haxe projection profile "$path": resultPolicies.$name must provide a policy');
		return policy;
	}
}
