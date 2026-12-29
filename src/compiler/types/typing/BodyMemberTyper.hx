package compiler.types.typing;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.EnumConstants;
import compiler.semantic.LambdaName;
import compiler.semantic.LambdaName.DeclaredLambda;
import compiler.semantic.SemanticSignature;
import compiler.semantic.TypeStatics;
import compiler.syntax.ArgumentFlags;
import compiler.syntax.Ast.AstArgument;
import compiler.types.CompilerTypes;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.TypeRelations;

import compiler.syntax.Ast;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.AstBody.AstStmtKind;
import compiler.syntax.AstPredicates;
import compiler.types.InlineConstantEvaluator;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.runtime.PlatformAbi;
import compiler.types.typing.InlineConstantState.ResolvedInlineConstant;
import compiler.types.typing.TypeRepresentation.TypeRepresentationResult;
import compiler.types.analysis.BindingWalker;
import compiler.types.analysis.FlowAnalysis;
import compiler.types.analysis.Scope;
import compiler.types.TypedAst.DecisionShape;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.core.Diagnostic;
import compiler.core.UnresolvedNameKind;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceSpan;
import compiler.types.typing.NullSafety.NullSafetyUse;
import compiler.core.StdlibNames;
import compiler.types.IntrinsicMembers;
import compiler.types.typing.calls.CallResolver;
import compiler.types.typing.calls.BuiltinMethodCalls;
import compiler.types.typing.enums.EnumAbstractValues;
import compiler.types.typing.calls.DefaultArguments;

/** Types function and expression bodies using the current compilation session. */

/** Variable resolution, member/field/property access, inline initializers, and enum value lookup for `BodyTyper`. */
@:allow(compiler.types.typing)
class BodyMemberTyper {
	/**
	 * The binding a read of `name` at `span` refers to: the resolution's declaration there (none: not a local), or the
	 * receiver for `this`. `referenceName` is the name as the resolution saw it, when the typer reads it under another.
	 */
	static function referenceBinding(typer:BodyTyper, referenceName:String, referenceSpan:SourceSpan, name:String,
			scope:Scope):Null<compiler.types.analysis.Scope.LocalBinding> {
		if (name == "this")
			return scope.receiverBinding();
		if (name.contains("."))
			return null;
		var resolution = typer.context.resolution;
		if (resolution == null)
			throw new InternalError('"$referenceName" is read in ${typer.context.name}, which has no resolution',
				referenceSpan);
		// Every local the resolution has not seen is in syntax the typer built, which reads locals as temporaries or by their
		// declaration: a name it has not seen is a function, field or type.
		var declaration = resolution.declarationAt(referenceSpan.start, referenceName);
		return declaration == BindingWalker.NONE || declaration == compiler.types.analysis.BodyResolution.UNSEEN ? null
			: scope.bindingOf(declaration);
	}

	/** The local `expression` reads, when it is one: a variable the resolution resolves, a temporary or a declared local. */
	static function localAt(typer:BodyTyper, expression:AstExpression,
			scope:Scope):Null<compiler.types.analysis.Scope.LocalBinding>
		return switch expression {
			case Variable(name, span): referenceBinding(typer, name, span, name, scope);
			case TemporaryVariable(local, _): scope.bindingOfTemporary(local);
			case DeclaredVariable(_, declaration, _): scope.bindingOf(declaration);
			default: null;
		};

	static function typeBoundVariableId(typer:BodyTyper, binding:Null<compiler.types.analysis.Scope.LocalBinding>,
			name:String,
			span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>):compiler.types.TypedBody.TypedExprId {
		if (binding == null)
			throw new InternalError('Generated syntax reads "$name" before its declaration', span);
		return typeVariableExpressionId(typer, name, span, null, scope, expectedType, binding);
	}

	static function typeVariableExpressionId(typer:BodyTyper, name:String, span:SourceSpan,
			reference:Null<AstReference>, scope:Scope,
			expectedType:Null<CompilerType>, ?bound:compiler.types.analysis.Scope.LocalBinding,
			rawGeneric:Bool = false, receiver:Bool = false):compiler.types.TypedBody.TypedExprId {
		var b = typer.activeBuilder;
		var referenceName = name, referenceSpan = span;
		var owner = typer.context.lexicalOwner, thisType = scope.receiverType();
		var asAbstract = name == "abstract" && bound == null && owner != null
			&& typer.session.declarations.abstracts.exists(owner) && scope.receiverBinding() != null;
		var resolvedName = asAbstract ? "this" : name;
		var member = resolvedName == "this" ? null : typer.writtenMemberName(AstReference.bareName(reference), scope);
		if (member != null)
			resolvedName = member;
		var prefixSpan = BodyTyper.referencePrefixSpan(resolvedName, span);
		if (resolvedName == "this" && typer.context.memberInitializer)
			BodyTyper.fail(DiagnosticCode.NAME_OR_MEMBER,
				"Cannot access this or other member field in variable initialization",
				prefixSpan);
		var binding = bound != null ? bound : referenceBinding(typer, referenceName, referenceSpan, resolvedName,
			scope);
		var type = binding == null ? null : scope.typeOf(binding);
		if (type != null && typer.session.monomorphs.active())
			type = compiler.types.Monomorphs.resolve(type);
		if (binding != null && type != null) {
			var called = binding.localFunction;
			if (called != null && called.isInline == true)
				BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER, "Cannot create closure on inline closure",
					prefixSpan);
			if (!scope.privateMapUseIsKnownFor(binding, prefixSpan))
				BodyTyper.fail(DiagnosticCode.INTERNAL_ANALYSIS,
					'Internal compiler error: "$resolvedName" was analysed as a map nothing else can reach, but this use was not seen by that analysis',
					prefixSpan);
			if (!scope.isAssignedBinding(binding))
				BodyTyper.fail(DiagnosticCode.DEFINITE_ASSIGNMENT,
					'Local "$resolvedName" may be used before assignment',
					prefixSpan);
			var pathConstant = binding.keyPathConstant;
			if (pathConstant != null)
				return b.emitCallIds(pathConstant, 0, 0, type, prefixSpan);
			// A local proven null has no value of its own to read; the null itself has no ABI cast from the local's storage.
			if (type.match(TNull)) {
				var declared = scope.declaredTypeOf(binding);
				if (declared != null && declared.match(TNullable(_)))
					return b.emitNullableWrapId(b.emitNullLiteral(TNull, prefixSpan), declared, prefixSpan);
			}
			// A local or capture in a cell reads as its declared type, which is what the cell holds, and so does a Dynamic that
			// flow has proved a number, to pass that Dynamic on (`FlowAnalysis.narrowedSourceId`).
			var captured = scope.isCaptured(binding),
				mapKeyId = scope.mapKeySourceOf(binding),
				declaredType = scope.declaredTypeOf(binding),
				// A narrowed type parameter's value is read as the parameter's and converted from there.
				proved = (FlowAnalysis.isTypeParameter(declaredType)
					&& !FlowAnalysis.isTypeParameter(type)) ? type : null,
				storageType = (captured || typer.context.storage.cell(binding.local) != null
					|| FlowAnalysis.unboxesDynamic(declaredType, type)) ? declaredType : null,
				valueId = captured
					? b.emitCaptured(resolvedName, proved == null ? type : declaredType, prefixSpan)
					: b.emitLocal(resolvedName == "this" ? TypedLocal.RECEIVER : binding.local,
					proved == null ? type : declaredType, prefixSpan);
			if (mapKeyId != TypedExprId.NONE || storageType != null)
				b.attachExprExtra(valueId, mapKeyId, storageType);
			if (proved != null)
				valueId = FlowAnalysis.refinedId(b, valueId, proved, prefixSpan);
			var views = scope.viewsOf(binding);
			if (views != null)
				b.setExprViews(valueId, views);
			if (proved != null)
				return valueId;
			// An abstract's implementation reads `this` as its underlying value.
			// Keep the nominal receiver in scope for calls to its own methods.
			// A raw-value enum's `this` is the enum value, as in any enum; rawValue reaches the code.
			if (resolvedName == "this" && !asAbstract && owner != null) {
				var abstractDecl = typer.session.declarations.abstracts.get(owner);
				if (abstractDecl != null && abstractDecl.isRawEnum != true)
					switch type {
						case TAbstract(_, _, representation):
							valueId = typer.session.representation.boundaryCastId(b, valueId, representation);
						default:
					}
			}
			var generic = called == null ? null : called.generic;
			return generic == null || rawGeneric
				? valueId
				: typer.callResolver.functionValues.instantiateLocalValueId(generic, valueId, expectedType);
		}
		// Fast path 0: Own-class `this.field` and own-class static field reads (bare identifier inside a class).
		if (bound == null && !resolvedName.contains(".")) {
			if (thisType != null && !thisType.match(TNullable(_))) {
				switch thisType {
					case TInstance(NominalKind.Class, className, args)
						if (args.length == 0 && PlatformAbi.field(thisType, resolvedName) == null
						&& DynamicMethods.declarationById(typer.session, className, resolvedName, false) == null
						&& ClassProperties.instanceField(typer.session, thisType, resolvedName) == null):
						var fieldType = findFieldType(typer, thisType, resolvedName);
						if (fieldType != null && typer.isFastIdentityType(fieldType)) {
							var recvId = b.emitLocal(TypedLocal.RECEIVER, thisType, prefixSpan);
							var isStable = isFinalInstanceField(typer, thisType, resolvedName);
							var fieldId = b.emitField(recvId, resolvedName, fieldType, prefixSpan, isStable);
							return FlowAnalysis.refinedAccessId(b, scope, fieldId);
						}
					default:
				}
			}
			if (owner != null && !typer.session.enumAbstractDecls.exists(owner) && !typer.session.hasEnum(owner)
				&& DynamicMethods.declaration(typer.session, owner, resolvedName, true) == null) {
				var ownStatic = findStaticFieldNullable(typer, owner, resolvedName);
				if (ownStatic != null && typer.isFastIdentityType(ownStatic.type)) {
					var ownerDecl = typer.session.classForField(DeclarationId.of(ownStatic.owner), resolvedName);
					var isPlain = false;
					if (ownerDecl != null)
						for (f in ownerDecl.fields)
							if (f.isStatic && f.name == resolvedName) {
								isPlain = f.readAccess == null && !f.isInline;
								break;
							}
					if (isPlain) {
						var sfId = b.emitStaticField(ownStatic.owner, resolvedName, ownStatic.type, prefixSpan);
						return FlowAnalysis.refinedAccessId(b, scope, sfId);
					}
				}
			}
		}
		var resolvedStatic = typer.session.staticReference(resolvedName);
		if (owner != null && !resolvedStatic.contains(".")) {
			var ownStatic = findStaticFieldNullable(typer, owner, resolvedStatic);
			if (ownStatic != null) {
				var inlineId = inlineStaticFieldExpressionId(typer, b, ownStatic.owner, resolvedStatic, prefixSpan);
				return inlineId == TypedExprId.NONE
					? staticFieldValueId(typer, ownStatic.owner, resolvedStatic, ownStatic.type, prefixSpan, scope)
					: inlineId;
			}
			if (thisType != null
				&& (findFieldType(typer, thisType, resolvedStatic) != null
				|| enumConstantOwner(typer, thisType, resolvedStatic) != null))
				return typedMemberWithFlowId(typer, implicitReceiverId(typer, prefixSpan, scope), resolvedStatic,
					prefixSpan, scope);
		}
		var isBare = reference != null && reference.isBare,
			enumLiteralId = isBare ? expectedEnumLiteralId(typer, resolvedStatic, expectedType,
				prefixSpan) : TypedExprId.NONE;
		if (enumLiteralId != TypedExprId.NONE)
			return enumLiteralId;
		// A value of the enum abstract that is expected here outranks a class of the same name, as a
		// value of an expected enum does above; the class stays reachable wherever no value is expected.
		var abstractValueId = isBare ? expectedEnumAbstractValueId(typer, resolvedStatic, expectedType,
			prefixSpan) : TypedExprId.NONE;
		if (abstractValueId != TypedExprId.NONE)
			return abstractValueId;
		var inferredEnumLiteralId = uniqueEnumLiteralId(typer, resolvedStatic, prefixSpan);
		if (inferredEnumLiteralId != TypedExprId.NONE)
			return inferredEnumLiteralId;
		var localMethod = typer.lexicalMethod(resolvedStatic);
		if (localMethod != null && !localMethod.isStatic)
			return memberOrExtensionId(typer,
				typeVariableExpressionId(typer, "this", prefixSpan, null, scope, null, null, false,
				true), resolvedStatic, prefixSpan, scope);
		var functionName = localMethod == null ? resolvedStatic : localMethod.owner + "." + resolvedStatic;
		var expectedFunction = BodyTyper.expectedFunctionType(expectedType);
		var fn:Null<AstFunction>, abstractName:Null<String>;
		if (resolvedStatic == StdlibNames.REFLECT_COMPARE
			&& expectedFunction != null
			&& expectedFunction.arguments.length == 2
			&& BodyTyper.sameType(expectedFunction.arguments[0], TString)
			&& BodyTyper.sameType(expectedFunction.arguments[1], TString)
			&& BodyTyper.sameType(expectedFunction.result, TInt)) {
			var compareTarget = "__string_compare_full";
			if (typer.session.signatureOf(StdlibNames.WASM_STRINGS_COMPARE) != null) {
				typer.session.runtimeDependencyTracker.record(typer.session.currentContext.name,
					StdlibNames.WASM_STRINGS);
				compareTarget = StdlibNames.WASM_STRINGS_COMPARE;
			}
			return b.emitFunctionRef(compareTarget,
				CompilerTypes.fn([TString, TString], TInt, CompilerTypes.EMPTY_FLAGS), prefixSpan);
		}
		if ((fn = typer.session.signatureOf(functionName)) != null) {
			var sig:AstFunction = cast fn;
			var methodInfo = typer.session.methodInfoOf(functionName);
			if (sig.isExtern == true && BuiltinMethodCalls.expandsEachCall(functionName))
				BodyTyper.fail(DiagnosticCode.VALUE_CONVERSION,
					'"$functionName" is expanded by the compiler at each call and has no function value; call it in a lambda',
					prefixSpan);
			// A static method value of a class or abstract (`C.m`); a module function has no method info.
			if (methodInfo == null && sig.visibility.isInternal())
				compiler.types.InternalAccess.require(typer.session.declarations.sourcePackages, functionName, sig.span,
					prefixSpan);
			if (methodInfo != null) {
				var memberName = compiler.core.QualifiedName.last(functionName);
				MemberAccess.method(typer.session, methodInfo.owner, memberName, prefixSpan);
				if (sig.isDynamic == true) {
					var dynType = DynamicMethods.functionType(typer.session, sig,
						DynamicMethods.eraseParameters(sig, [])),
						valueId = b.emitStaticField(DynamicMethods.staticOwner(typer.session, methodInfo.owner),
							memberName,
							dynType, prefixSpan);
					return DynamicMethods.methodValueId(typer.session, b, valueId, sig, []);
				}
			}
			var types = BodyCallTyper.argumentTypesOf(typer, sig);
			// A function value is the dispatch entry when the function has one: a call through it may omit an argument.
			return b.emitFunctionRef(DefaultArguments.hasDispatchEntry(sig.arguments, types,
				typer.session.relations) ? DefaultArguments.dispatchName(functionName) : functionName,
				BodyCallTyper.dispatchFunctionType(typer, sig, types, typer.functionResultType(sig, sig.span)),
				prefixSpan);
		}
		if (typer.session.env.externals.exists(resolvedStatic)) {
			var external = typer.session.env.externals.get(resolvedStatic);
			if (external == null)
				throw new InternalError('Missing external "$resolvedStatic"');
			return b.emitFunctionRef(resolvedStatic,
				CompilerTypes.fn(external.arguments, external.result, CompilerTypes.EMPTY_FLAGS), prefixSpan);
		}
		if ((abstractName = typer.session.enumAbstractName(resolvedStatic)) != null) {
			var resolvedAbstract = typer.session.enumAbstractName(resolvedStatic);
			if (resolvedAbstract == null)
				throw new InternalError('Missing enum abstract "$resolvedStatic"');
			if (!receiver)
				RuntimeTypes.rejectAbstract(resolvedAbstract, prefixSpan);
			return b.emitClassRef(resolvedAbstract, CompilerTypes.classValue(DeclarationId.of(resolvedAbstract)),
				prefixSpan);
		}
		if (!receiver && RuntimeTypes.coreType(resolvedStatic) != null)
			return RuntimeTypes.coreValueId(b, resolvedStatic, prefixSpan);
		if (typer.session.hasClass(resolvedStatic) || PlatformAbi.isType(resolvedStatic))
			return b.emitClassRef(resolvedStatic, CompilerTypes.classValue(DeclarationId.of(resolvedStatic)),
				prefixSpan);
		if (typer.session.hasEnum(resolvedStatic))
			return TypeValues.enumReferenceId(b, resolvedStatic, prefixSpan);
		if (typer.session.hasInterface(resolvedStatic))
			return TypeValues.interfaceReferenceId(b, resolvedStatic, prefixSpan);
		if (resolvedStatic == "String")
			return b.emitClassRef("String", TypeValues.classType(TString), prefixSpan);
		if (typer.session.hasStatics(resolvedStatic)) {
			// An abstract's statics, read through it (`Counter.count`), are its storage class's.
			if (!receiver)
				RuntimeTypes.rejectAbstract(resolvedStatic, prefixSpan);
			var storage = TypeStatics.storageName(resolvedStatic);
			return b.emitClassRef(storage, CompilerTypes.classValue(DeclarationId.of(storage)), prefixSpan);
		}
		var staticField:Null<{owner:String, type:CompilerType}> = null;
		if (owner != null)
			staticField = findStaticFieldNullable(typer, owner, resolvedStatic);
		if (staticField != null) {
			var inlineId = inlineStaticFieldExpressionId(typer, b, staticField.owner, resolvedStatic, prefixSpan);
			return inlineId == TypedExprId.NONE
				? staticFieldValueId(typer, staticField.owner, resolvedStatic, staticField.type, prefixSpan, scope)
				: inlineId;
		}
		if (!resolvedStatic.contains(".") || resolvedStatic.startsWith(".")) {
			var expectedEnumId = BodyTyper.enumId(expectedType);
			if (expectedEnumId != null && typer.session.enumDecls.existsById(expectedEnumId.symbol)) {
				var expectedEnum = typer.session.enumDecls.getById(expectedEnumId.symbol);
				for (index in 0...expectedEnum.cases.length) {
					var enumCase = expectedEnum.cases[index];
					if (enumCase.name == resolvedStatic && enumCase.params.length == 0)
						return b.emitEnumLiteral(expectedEnum.name, index,
							enumLiteralType(typer, expectedEnum, expectedType, prefixSpan), prefixSpan);
				}
			}
			var expectedAbstractId = switch expectedType {
				case TAbstract(declaration, _, _): declaration;
				default: null;
			};
			var expectedAbstract = expectedAbstractId == null
				? null : typer.session.enumAbstractDecls.getById(expectedAbstractId.symbol);
			if (expectedAbstract == null && expectedAbstractId != null
				&& !typer.session.declarations.abstracts.hasById(expectedAbstractId.symbol))
				for (candidateName => candidate in typer.session.enumAbstractDecls.readAll())
					if (BodyTyper.lastPathSegment(candidateName) == BodyTyper.lastPathSegment(expectedAbstractId.name))
						{
						expectedAbstract = candidate;
						break;
					}
			if (expectedAbstract != null) {
				var values = expectedAbstract.values;
				if (values != null)
					for (value in values)
						if (value.name == resolvedStatic)
							return EnumAbstractValues.typedId(typer, b, expectedAbstract, value, prefixSpan);
			}
			// Without an expected type, resolve a uniquely visible constant.
			var unqualifiedAbstract = findBareEnumAbstract(typer, resolvedStatic, prefixSpan);
			if (unqualifiedAbstract != null) {
				var values = unqualifiedAbstract.values;
				if (values != null)
					for (value in values)
						if (value.name == resolvedStatic)
							return EnumAbstractValues.typedId(typer, b, unqualifiedAbstract, value, prefixSpan);
			}
			var payloadCase = namedPayloadCase(typer, resolvedStatic, expectedType, prefixSpan);
			if (payloadCase != null)
				return enumConstructorFunctionId(typer, payloadCase.enumName, payloadCase.enumName, payloadCase.index,
					expectedType, prefixSpan, reference, scope);
			var field = thisType == null ? null : findFieldType(typer, thisType, resolvedStatic);
			if (field == null && typer.session.declarations.aliases.exists(resolvedStatic)) {
				if (typer.session.declarations.isPlaceholderAlias(resolvedStatic))
					return b.emitNullLiteral(TDynamic, prefixSpan);
				return RuntimeTypes.aliasValueId(typer.session, b, resolvedStatic, prefixSpan);
			}
			if (field == null) {
				// A sized scalar names a type with no runtime type (ADR 0024), not a missing variable.
				if (compiler.ffi.NativeLayout.scalarTag(resolvedStatic) != null)
					throw RuntimeTypes.scalarError(resolvedStatic, prefixSpan);
				var unknown = Diagnostic.unresolved(DiagnosticCode.NAME_OR_MEMBER,
					UnresolvedNameKind.WantedVariable, resolvedStatic, prefixSpan);
				// An editor's analysis types a name there is not as Dynamic, so the rest of the body is typed.
				if (typer.session.declarations.tolerate(unknown))
					return b.emitNullLiteral(TDynamic, prefixSpan);
				throw new CompileError(unknown);
			}
			return typedMemberWithFlowId(typer, implicitReceiverId(typer, prefixSpan, scope), resolvedStatic,
				prefixSpan, scope);
		}
		var parts = BodyTyper.splitPath(resolvedStatic),
			objectName = parts[0],
			_ = parts[1],
			enumName = BodyTyper.leadingParts(resolvedStatic, parts, parts.length - 1),
			enumCaseName = parts[parts.length - 1];
		// The canonical program names a built-in type's static by its module's member (`Int.MAX`).
		if (parts.length == 2 && compiler.runtime.BuiltinMethods.isType(objectName)
			&& !scope.hasVisibleLocal(objectName))
			throw CallResolver.missingBuiltinStatic(objectName, enumCaseName, prefixSpan);
		var enumAbstractName = typer.session.enumAbstractName(enumName);
		if (enumAbstractName != null) {
			var enumAbstract = typer.session.enumAbstractDecls.required(enumAbstractName);
			var values = enumAbstract.values;
			if (values != null)
				for (value in values)
					if (value.name == enumCaseName)
						return EnumAbstractValues.typedId(typer, b, enumAbstract, value, prefixSpan);
		}
		var qualifiedEnum = typer.session.declarations.enumQualifierType(enumName),
			resolvedEnumName = BodyTyper.enumName(qualifiedEnum),
			qualifierName = enumName,
			isEnumAlias = resolvedEnumName != null && resolvedEnumName != enumName;
		// A name that is no case of an enum with statics is one of them, read below through its storage class.
		if (resolvedEnumName != null && !enumDeclaresCase(typer, resolvedEnumName, enumCaseName)
			&& typer.session.hasStatics(resolvedEnumName))
			resolvedEnumName = null;
		if (resolvedEnumName != null) {
			enumName = resolvedEnumName;
			var enumDecl = typer.session.enumConstructorDeclaration(enumName, enumCaseName);
			var index = -1;
			for (i in 0...enumDecl.cases.length)
				if (enumDecl.cases[i].name == enumCaseName)
					index = i;
			if (index < 0)
				BodyTyper.fail(DiagnosticCode.NAME_OR_MEMBER, 'Unknown enum case "$resolvedStatic"', prefixSpan);
			if (enumDecl.cases[index].params.length > 0)
				return enumConstructorFunctionId(typer, isEnumAlias ? qualifierName : enumName, enumName, index,
					expectedType, prefixSpan, reference, scope);
			var literalType:CompilerType = isEnumAlias && qualifiedEnum != null ? qualifiedEnum
				: enumLiteralType(typer, enumDecl, expectedType, prefixSpan);
			var litId = b.emitEnumLiteral(enumName, index, literalType, prefixSpan);
			if (isEnumAlias)
				b.attachExprExtra(litId, TypedExprId.NONE, null, qualifierName);
			return litId;
		}
		// A member of an enum's case (`Fill.None.layers`): the case, then the rest as its members.
		var caseEnd = parts.length - 1;
		while (caseEnd >= 2) {
			var caseEnum = BodyTyper.enumName(typer.session.declarations
				.enumQualifierType(BodyTyper.leadingParts(resolvedStatic, parts,
				caseEnd - 1))),
				caseName = parts[caseEnd - 1];
			if (caseEnum != null && enumDeclaresCase(typer, caseEnum, caseName)) {
				var caseReference = BodyTyper.leadingParts(resolvedStatic, parts, caseEnd),
					valueId = typeVariableExpressionId(typer, caseReference,
						BodyTyper.referencePrefixSpan(caseReference, prefixSpan), reference, scope, null);
				for (index in caseEnd...parts.length)
					valueId = typedMemberWithFlowId(typer, valueId, parts[index],
						BodyTyper.referencePrefixSpan(BodyTyper.leadingParts(resolvedStatic, parts, index + 1),
						prefixSpan), scope);
				return valueId;
			}
			caseEnd--;
		}
		if (typer.session.declarations.isPlaceholderAlias(resolvedStatic))
			return b.emitNullLiteral(TDynamic, prefixSpan);
		var classEnd = parts.length - 1;
		while (classEnd > 0) {
			var className = BodyTyper.leadingParts(resolvedStatic, parts, classEnd);
			if (typer.session.declarations.isPlaceholderAlias(className)) {
				var objId = b.emitNullLiteral(TDynamic, BodyTyper.referencePrefixSpan(className, prefixSpan));
				for (index in classEnd...parts.length)
					objId = memberOrExtensionId(typer, objId, parts[index],
						BodyTyper.referencePrefixSpan(BodyTyper.leadingParts(resolvedStatic, parts, index + 1),
						prefixSpan), scope);
				return objId;
			}
			var classAbstractName = typer.session.enumAbstractName(className);
			if (classAbstractName != null)
				className = classAbstractName;
			else if (typer.session.hasStatics(className))
				className = TypeStatics.storageName(className);
			if (typer.session.hasClass(className) || classAbstractName != null || PlatformAbi.isType(className)) {
				var classObjId = b.emitClassRef(className, CompilerTypes.classValue(DeclarationId.of(className)),
					prefixSpan);
				for (index in classEnd...parts.length)
					classObjId = typedMemberWithFlowId(typer, classObjId, parts[index],
						BodyTyper.referencePrefixSpan(BodyTyper.leadingParts(resolvedStatic, parts, index + 1),
						prefixSpan), scope);
				return classObjId;
			}
			var leftOut = typer.session.declarations.leftOutDeclaration(className);
			if (leftOut != null)
				BodyTyper.fail(DiagnosticCode.NAME_OR_MEMBER, compiler.semantic.TargetOnly.unavailable(leftOut),
					BodyTyper.referencePrefixSpan(BodyTyper.leadingParts(resolvedStatic, parts, classEnd), prefixSpan));
			classEnd--;
		}
		var objId = typeVariableExpressionId(typer, objectName, prefixSpan, reference, scope, null, null, false, true);
		for (index in 1...parts.length)
			objId = memberOrExtensionId(typer, objId, parts[index],
				BodyTyper.referencePrefixSpan(BodyTyper.leadingParts(resolvedStatic, parts, index + 1), prefixSpan),
				scope);
		return objId;
	}

	static function typeColumnarReceiverId(typer:BodyTyper, body:AstBody, id:AstExprId,
			scope:Scope):compiler.types.TypedBody.TypedExprId
		return body.exprKindAt(id) == KVariable ? typeVariableExpressionId(typer, body.strings[body.exprArg0At(id)],
			body.exprSpanAt(id), body.decodeReference(body.exprArg1At(id)), scope, null, null, false,
			true) : typer.typeColumnarExpressionId(body, id, scope);

	/**
	 * The enum that declares the per-case constant `name`, when `type` is that enum's: a read of the constant's getter, so code
	 * that names it is typed again when the constant changes.
	 */
	static function enumConstantOwner(typer:BodyTyper, type:CompilerType, name:String):Null<String> {
		return switch type {
			case TInstance(NominalKind.Enum, owner, _):
				var declaration = typer.session.enumDecls.headerById(owner.symbol);
				if (declaration == null || declaration.constants == null)
					return null;
				typer.session.readMemberById(FactAspect.Signature, owner, EnumConstants.getterName(name));
				EnumConstants.declared(declaration, name) == null ? null : owner.name;
			default: null;
		};
	}

	/** Whether the enum declares the case `caseName`: a read of that case alone, as naming it is. */
	static function enumDeclaresCase(typer:BodyTyper, enumName:String, caseName:String):Bool {
		for (constructor in typer.session.enumConstructorDeclaration(enumName, caseName).cases)
			if (constructor.name == caseName)
				return true;
		return false;
	}

	static function typeColumnarMemberId(typer:BodyTyper, body:AstBody, id:AstExprId,
			scope:Scope):compiler.types.TypedBody.TypedExprId {
		var objExprId:AstExprId = body.exprArg0At(id);
		var name = body.strings[body.exprArg1At(id)];
		var span = body.exprSpanAt(id);
		if (body.exprKindAt(objExprId) == KVariable) {
			var owner = body.strings[body.exprArg0At(objExprId)];
			if (compiler.runtime.BuiltinMethods.isType(owner) && !scope.hasVisibleLocal(owner))
				throw CallResolver.missingBuiltinStatic(owner, name, span);
		}
		return finishMemberId(typer, typeColumnarReceiverId(typer, body, objExprId, scope), name, span, scope);
	}

	static function finishMemberId(typer:BodyTyper, objId:compiler.types.TypedBody.TypedExprId, name:String,
			span:SourceSpan,
			scope:Scope):compiler.types.TypedBody.TypedExprId {
		var b = typer.activeBuilder;
		var objType = b.exprTypeAt(objId);
		if (name == "length") {
			if (objType.match(TArray(_)))
				return b.emitArrayLength(objId, span);
			if (objType.match(TString)) {
				HaxeStringApi.require(typer.session, name, span);
				return b.emitStringLength(objId, span);
			}
		}
		if (b.exprKindAt(objId) == KClassRef) {
			var className = b.stringAt(b.exprArg0At(objId));
			if (typer.session.hasEnum(className)) {
				var enumDecl = typer.session.enumDecls.required(className);
				if (enumDecl.typeParameters == null || enumDecl.typeParameters.length == 0) {
					for (cIdx in 0...enumDecl.cases.length) {
						var c = enumDecl.cases[cIdx];
						if (c.name == name && c.params.length == 0)
							return b.emitEnumLiteral(className, cIdx,
								CompilerTypes.bareInstance(NominalKind.Enum, DeclarationId.of(className)), span);
					}
				}
			}
			if (!typer.session.enumAbstractDecls.exists(className) && !typer.session.hasEnum(className)
				&& DynamicMethods.declaration(typer.session, className, name, true) == null) {
				var staticField = findStaticFieldNullable(typer, className, name);
				if (staticField != null && !staticField.type.match(TNullable(_))
					&& typer.isFastIdentityType(staticField.type)) {
					var ownerDecl = typer.session.classForField(DeclarationId.of(staticField.owner), name);
					var isPlain = false;
					if (ownerDecl != null)
						for (f in ownerDecl.fields)
							if (f.isStatic && f.name == name) {
								isPlain = f.readAccess == null && !f.isInline;
								break;
							}
					if (isPlain) {
						MemberAccess.field(typer.session, staticField.owner, name, true, span);
						return b.emitStaticField(staticField.owner, name, staticField.type, span);
					}
				}
			}
		}
		switch objType {
			case TInstance(NominalKind.Class, className, args)
				if (args.length == 0 && b.exprKindAt(objId) != KClassRef && name != "rawValue" && name != "ref"
				&& PlatformAbi.field(objType, name) == null
				&& DynamicMethods.declarationById(typer.session, className, name, false) == null
				&& ClassProperties.instanceField(typer.session, objType, name) == null):
				var fieldType = findFieldType(typer, objType, name);
				if (fieldType != null && typer.isFastIdentityType(fieldType)) {
					MemberAccess.fieldById(typer.session, className, name, false, span);
					var isStable = (b.exprKindAt(objId) == KLocal || b.exprStableFlowAt(objId))
						&& isFinalInstanceField(typer, objType, name);
					var fieldId = b.emitField(objId, name, fieldType, span, isStable);
					return FlowAnalysis.refinedAccessId(b, scope, fieldId);
				}
			case TAnonymous(_, fields) if (name != "rawValue" && name != "ref"):
				for (field in fields)
					if (field.name == name && !StructureProperties.callsGetter(field)
						&& StructureProperties.canRead(field) && typer.isFastIdentityType(field.type)) {
						var isStable = (b.exprKindAt(objId) == KLocal || b.exprStableFlowAt(objId)) && field.isFinal;
						var fieldId = b.emitField(objId, name, field.type, span, isStable);
						return FlowAnalysis.refinedAccessId(b, scope, fieldId);
					}
			default:
		}
		return memberOrExtensionId(typer, objId, name, span, scope);
	}

	static function memberOrExtensionId(typer:BodyTyper, objId:TypedExprId, name:String, span:SourceSpan,
			scope:Scope):TypedExprId {
		try
			return typedMemberWithFlowId(typer, objId, name, span, scope)
		catch (error:CompileError) {
			var boundId = typer.callResolver.functionValues.boundBuiltinMethodId(objId, name, span, scope);
			if (boundId == TypedExprId.NONE)
				boundId = typer.callResolver.functionValues.boundStaticExtensionId(objId, name, span, scope);
			if (boundId == TypedExprId.NONE)
				throw error;
			return boundId;
		}
	}

	/** Columnar version of `typedMemberWithFlow`. */
	static function typedMemberWithFlowId(typer:BodyTyper, objId:TypedExprId, name:String, span:SourceSpan,
			scope:Scope):TypedExprId {
		var b = typer.activeBuilder;
		objId = memberReceiverId(typer, objId, name, span, scope);
		var objType = b.exprTypeAt(objId);
		var isOwnStatic = b.exprKindAt(objId) == KClassRef
			&& MemberAccess.classField(typer.session, b.stringAt(b.exprArg0At(objId)), name, true) != null;
		var property = isOwnStatic ? null : AbstractProperties.find(typer.session, objType, name);
		if (property != null)
			return typer.callResolver.abstracts.typeAbstractAccessorCallId(objId,
				AbstractProperties.accessor(typer.session, property, true, span), [], span, scope);
		if (name == "rawValue") {
			var rawId = typer.callResolver.abstracts.synthesizedRawValueId(objId, span);
			if (rawId != TypedExprId.NONE)
				return rawId;
		}
		if (enumConstantOwner(typer, objType, name) != null)
			return typer.callResolver.typeMethodCallId(objId, EnumConstants.getterName(name),
				compiler.syntax.AstExprList.empty(), span, scope, null);
		var memberId = typedMemberId(typer, objId, name, span, scope);
		return FlowAnalysis.refinedAccessId(b, scope, memberId);
	}

	/** Columnar version of `typedMember`. A read that calls a getter forgets in `scope` what the getter can change. */
	static function typedMemberId(typer:BodyTyper, objId:TypedExprId, name:String, span:SourceSpan,
			scope:Scope):TypedExprId {
		var b = typer.activeBuilder;
		var objType = b.exprTypeAt(objId);
		switch objType {
			case TTypeParameter(_, _):
				objId = TypeParameterMembers.receiverId(typer.session, typer, b, objId, name, span);
				objType = b.exprTypeAt(objId);
			default:
		}
		if (b.exprKindAt(objId) == KClassRef) {
			var className = b.stringAt(b.exprArg0At(objId));
			if (DynamicMethods.declaration(typer.session, className, name, true) != null) {
				var dynamicMethodId = DynamicMethods.readId(typer.session, b, objId, name, span);
				if (dynamicMethodId != TypedExprId.NONE)
					return dynamicMethodId;
			}
		} else {
			switch objType {
				case TInstance(NominalKind.Class, owner, _), TInstance(NominalKind.Interface, owner, _):
					if (DynamicMethods.declarationById(typer.session, owner, name, false) != null) {
						var dynamicMethodId = DynamicMethods.readId(typer.session, b, objId, name, span);
						if (dynamicMethodId != TypedExprId.NONE)
							return dynamicMethodId;
					}
				default:
			}
		}
		if (BodyTyper.sameType(objType, TDynamic)) {
			typer.session.runtimeDependencyTracker.record(typer.session.currentContext.name,
				StdlibNames.DYNAMIC_ACCESS);
			var checkedId = b.emitCall1("$receiver.checked", objId, TDynamic, b.exprSpanAt(objId));
			return b.emitCall2(StdlibNames.DYNAMIC_ACCESS_FIELD, checkedId, b.emitStringLiteral(name, TString, span),
				TDynamic, span);
		}
		switch objType {
			case TNullable(_):
				BodyTyper.fail(DiagnosticCode.NAME_OR_MEMBER, 'Field "$name" requires an object', span);
			default:
		}
		if (name == "ref") {
			var pointee = rawPointerPointeeType(typer, objType);
			if (pointee != null) {
				if (!TypeRepresentation.mentionsTypeParameter(pointee))
					return typer.callResolver.rawMemory.rawPointerOperationId("ref", [objId], span);
				return b.emitParameterOperationIds(RawPointer("ref"), b.commitExprIds([objId]), 1, pointee, span);
			}
		}
		if (b.exprKindAt(objId) == KClassRef) {
			var className = b.stringAt(b.exprArg0At(objId));
			if (typer.session.enumAbstractDecls.exists(className)) {
				var abstractDecl = typer.session.enumAbstractDecls.required(className);
				var values = abstractDecl.values;
				if (values != null)
					for (value in values)
						if (value.name == name)
							return EnumAbstractValues.typedId(typer, b, abstractDecl, value, span);
			}
			var staticField = findStaticField(typer, className, name, span);
			MemberAccess.field(typer.session, staticField.owner, name, true, span);
			var propertyId = ClassProperties.readStaticId(typer.session, typer, b, staticField.owner, name,
				staticField.type,
				span, scope);
			if (propertyId != TypedExprId.NONE)
				return propertyId;
			var inlineId = inlineStaticFieldExpressionId(typer, b, staticField.owner, name, span);
			return inlineId == TypedExprId.NONE ? b.emitStaticField(staticField.owner, name, staticField.type, span)
				: inlineId;
		}
		if (name == "length" && BodyTyper.isArray(objType))
			return b.emitArrayLength(objId, span);
		var forwardedArray = AbstractForwarding.arrayStorage(typer.session, objType, name);
		if (name == "length" && forwardedArray != null)
			return b.emitArrayLength(typer.session.representation.boundaryCastId(b, objId, forwardedArray), span);
		var forwardedClass = AbstractForwarding.classStorage(typer.session, objType, name);
		if (forwardedClass != null)
			return typedMemberId(typer, typer.session.representation.boundaryCastId(b, objId, forwardedClass), name,
				span,
				scope);
		if (name == "length" && BodyTyper.sameType(objType, TString)) {
			HaxeStringApi.require(typer.session, name, span);
			return b.emitStringLength(objId, span);
		}
		if (name == "code" && b.exprKindAt(objId) == KStringLiteral) {
			var value = b.stringAt(b.exprArg0At(objId));
			// One UTF-16 unit: a single code point of the basic plane.
			if (!value.isEmpty() && value.indexAfter(value.startIndex()) == value.endIndex()
				&& value.codePointAt(value.startIndex()) < 0x10000)
				return b.emitIntLiteral(value.codePointAt(value.startIndex()), TInt, span);
			BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
				"String literal .code requires exactly one character", span);
		}
		var platformField = PlatformAbi.field(objType, name);
		if (platformField != null) {
			var module = PlatformAbi.sourceModule(platformField.get);
			if (module != null)
				typer.session.runtimeDependencyTracker.record(typer.session.currentContext.name, module);
			return b.emitCall1(platformField.get, objId, platformField.type, span);
		}
		var representation = typer.session.representation;
		var nominalOwnerId:Null<DeclarationId> = switch objType {
			case TInstance(Class, className, _): className;
			default: null;
		};
		var property = ClassProperties.instanceField(typer.session, objType, name);
		if (property != null) {
			MemberAccess.requireField(typer.session, property.declaration, property.field, span);
			ClassProperties.requireInstanceAccessFor(typer.session, property, name, true, span);
		}
		var interfaceProperty = InterfaceProperties.find(typer.session, objType, name);
		var getter = interfaceProperty != null ? InterfaceProperties.accessor(typer.session, interfaceProperty, true,
			span) : ClassProperties.instanceAccessorId(typer.session, objType, name, true, b, objId, span);
		if (getter == null) {
			var structureProperty = StructureProperties.find(objType, name);
			if (structureProperty != null) {
				var structureReadId = StructureProperties.readId(typer.session, typer, b, objId, structureProperty,
					span, scope);
				if (structureReadId != TypedExprId.NONE)
					return structureReadId;
			}
		}
		if (getter != null) {
			final getterName:String = getter;
			var method = typer.session.signatures.required(getterName);
			var methodInfo = typer.session.methodInfoOf(getterName),
				owner = methodInfo == null
					? BodyTyper.requiredString(BodyTyper.parentPath(getterName)) : methodInfo.owner;
			typer.session.invalidateCallEffects(getterName, scope);
			return representation.throughOwnerId(b, objType, [objId],
				representation.resolveMethodResult(objType, owner, method).semantic, Calls(getterName), span,
				(tb, ownerType, valueIds) -> {
					var methodResult = representation.resolveMethodResult(ownerType, owner, method),
						callId = tb.emitMethodCallIds(valueIds[0], getterName, 0, 0, methodResult.physical, span);
					return representation.memberResultBoundaryId(tb, callId, methodResult, ownerType, owner, method);
				});
		}
		var ownerId:Null<DeclarationId> = switch objType {
			case TInstance(Class, className, _), TInstance(Interface, className, _): className;
			default: null;
		};
		if (ownerId != null) {
			var resolvedMethodInfo = MemberAccess.methodInfoById(typer.session, ownerId, name);
			if (resolvedMethodInfo != null && !resolvedMethodInfo.isStatic) {
				var methodKey = resolvedMethodInfo.qualifiedName,
					method = resolvedMethodInfo.signature;
				MemberAccess.methodDeclared(typer.session, resolvedMethodInfo.owner, name, method, span);
				if (IntrinsicMembers.isMember(methodKey, method))
					BodyTyper.fail(DiagnosticCode.VALUE_CONVERSION,
						'"$methodKey" is expanded by the compiler at each call and has no function value; call it in a lambda',
						span);
				if (typer.session.relations.isValueClass(objType)
					&& !typer.session.isPureCall(methodKey)
					&& !typer.session.isReadOnlyReceiver(methodKey))
					ValuePlaceRules.rejectObservableMutationId(typer.session, b, objId, span);
				if (BodyTyper.isGeneric(method))
					BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
						"Generic instance method values are not supported yet",
						span);
				var substitutions = representation.nominalSubstitutions(typer.projectNominal(objType,
					resolvedMethodInfo.owner)),
					arguments = typer.session.declarations.types.argumentTypes(method, substitutions),
					result = typer.session.declarations.types.resultType(method, substitutions);
				if (DefaultArguments.hasDispatchEntry(method.arguments, arguments, typer.session.relations))
					return b.emitMethodRef(objId, DefaultArguments.dispatchName(methodKey),
						BodyCallTyper.dispatchFunctionType(typer, method, arguments, result), span);
				return b.emitMethodRef(objId, methodKey,
					CompilerTypes.fn(arguments, result, ArgumentFlags.ofArguments(method.arguments)), span);
			}
		}
		if (nominalOwnerId != null && property == null)
			MemberAccess.fieldById(typer.session, nominalOwnerId, name, false, span);
		var stableFlowValue = isStableFlowReceiverId(b, objId) && isFinalInstanceField(typer, objType, name);
		var resolved = representation.resolveField(objType, name, span);
		if (!representation.dependsOnRepresentation(objType))
			return fieldReadId(representation, b, objType, objId, name, resolved, span, stableFlowValue);
		return representation.throughOwnerId(b, objType, [objId], resolved.semantic, Reads(name, stableFlowValue),
			span,
			(tb, ownerType, valueIds) -> fieldReadId(representation, tb, ownerType, valueIds[0], name,
			representation.resolveField(ownerType, name, span), span, stableFlowValue));
	}

	/** Field `name` of `objId`, an `ownerType`, as `resolved` says its type is stored and read. */
	static function fieldReadId(representation:TypeRepresentation, b:TypedBodyBuilder, ownerType:CompilerType,
			objId:TypedExprId, name:String, resolved:TypeRepresentationResult, span:SourceSpan,
			stableFlowValue:Bool):TypedExprId
		return representation.memberFieldBoundaryId(b,
			b.emitField(objId, name, resolved.physical, span, stableFlowValue), resolved, ownerType, name);

	static function isStableFlowReceiverId(b:TypedBodyBuilder, id:TypedExprId):Bool
		return switch b.exprKindAt(id) {
			case KLocal | KCaptured: true;
			case KCast | KAbiCast | KParameterConversion: isStableFlowReceiverId(b, b.exprArg0At(id));
			case KField | KIndex if (b.exprStableFlowAt(id)): true;
			default: false;
		};

	static function staticFieldValueId(typer:BodyTyper, owner:String, name:String, type:CompilerType, span:SourceSpan,
			scope:Scope):TypedExprId {
		var b = typer.activeBuilder,
			propertyId = ClassProperties.readStaticId(typer.session, typer, b, owner, name, type, span, scope);
		if (propertyId != TypedExprId.NONE)
			return propertyId;
		var fieldId = b.emitStaticField(owner, name, type, span);
		return FlowAnalysis.refinedAccessId(b, scope, fieldId);
	}

	/**
	 * The object whose member `name` is read or written, as flow has narrowed it. Where null safety checks, a nullable one is
	 * its finding, as in Haxe; elsewhere it needs a null check first, for a write as for a read (`requiredReceiver`).
	 */
	static function memberReceiverId(typer:BodyTyper, objectId:TypedExprId, name:String, span:SourceSpan,
			scope:Scope):TypedExprId {
		var b = typer.activeBuilder;
		var refinedObject = scope.resolveAccessId(b, objectId);
		if (refinedObject != null && !BodyTyper.sameType(b.exprTypeAt(objectId), refinedObject))
			objectId = FlowAnalysis.withViewsId(b, scope, FlowAnalysis.accessPlaceId(b, objectId, scope, false),
				FlowAnalysis.refinedId(b, objectId, refinedObject, b.exprSpanAt(objectId)));
		objectId = TypeParameterMembers.viewId(typer.session, typer, b, objectId, name);
		typer.session.nullSafety.checkReceiverId(b, objectId, name, span);
		if (typer.session.nullSafety.active())
			objectId = unwrapNullableId(b, objectId, typer.session.relations);
		switch b.exprTypeAt(objectId) {
			case TNullable(_): explainNullableReceiverId(typer, b, objectId, name, span, scope);
			default:
		}
		return objectId;
	}

	static function explainNullableReceiverId(typer:BodyTyper, b:TypedBodyBuilder, objectId:TypedExprId, name:String,
			span:SourceSpan,
			scope:Scope):Void {
		var unwrappedId = b.exprKindAt(objectId) == KCast ? b.exprArg0At(objectId) : objectId;
		var reason = switch b.exprKindAt(unwrappedId) {
			case KLocal | KCaptured:
				var binding = scope.typedBindingId(b, unwrappedId);
				if (binding != null && typer.session.closureWritableBindings(scope).indexOf(binding) >= 0) {
					var local = writtenNameId(b, unwrappedId);
					'"$local" is assigned by a closure, so a call that may run an escaped closure clears its null check';
				} else
					null;
			case KField:
				var described = describeAccessId(b, unwrappedId);
				if (described != null && !scope.accessWasClearedId(b, unwrappedId))
					BodyTyper.fail(DiagnosticCode.NAME_OR_MEMBER,
						'Field "$name" requires an object: "$described" may be null. Check it first ("if (value != null) ...").',
						span);
				described == null ? null
					: 'the null check on "$described" no longer holds after an assignment or call that may have changed it';
			default:
				null;
		};
		if (reason != null)
			BodyTyper.fail(DiagnosticCode.NAME_OR_MEMBER,
				'Field "$name" requires an object: $reason. Copy the checked value into a local ("var copy = value; if (copy != null) ...") and use the copy.',
				span);
	}

	static function writtenNameId(b:TypedBodyBuilder, id:TypedExprId):String
		return switch b.exprKindAt(id) {
			case KLocal:
				var local = b.localAt(b.exprArg0At(id));
				local.sourceName ?? local.text;
			case KCaptured: b.stringAt(b.exprArg0At(id));
			default: throw new compiler.core.InternalError("Not a local or a capture");
		};

	static function describeAccessId(b:TypedBodyBuilder, id:TypedExprId):Null<String>
		return switch b.exprKindAt(id) {
			case KLocal | KCaptured: writtenNameId(b, id);
			case KField:
				var parent = describeAccessId(b, b.exprArg0At(id));
				parent == null ? null : parent + "." + b.stringAt(b.exprArg1At(id));
			default: null;
		};

	/** Columnar version of `writeReceiver`. */
	static function writeReceiverId(typer:BodyTyper, objectId:TypedExprId, name:String, span:SourceSpan,
			scope:Scope):TypedExprId
		return unwrapNullableId(typer.activeBuilder, memberReceiverId(typer, objectId, name, span, scope),
			typer.session.relations);

	/** Resolve and memoize an inline field so every use shares its typed value. */
	static function resolveInlineConstant(typer:BodyTyper, owner:String, name:String,
			span:SourceSpan):Null<ResolvedInlineConstant>
		return typer.inlineConstantResolver.resolve(owner, name, span);

	/** An inline field's initializer, against its annotation `expected`, or giving an unannotated one (`expected` null) its type. */
	static function typeInlineInitializer(typer:BodyTyper, field:compiler.syntax.Ast.AstField, owner:String,
			expected:Null<CompilerType>,
			typeParameters:Array<String>):{
				initializer:TypedBody,
				value:Null<TypedExpression>
			} {
		var expression = BodyTyper.requiredInitializer(field), name = field.name;
		var body = typer.enterBody(owner + ".__inline", BodyTyper.declarationTypeSubstitutions(owner, typeParameters),
			owner);
		body.resolution = typer.session.syntaxResolutions.ofInitializer(field);
		var b = typer.pushBuilder(),
			initializer:TypedBody,
			targetType:CompilerType,
			evalValue:Null<TypedExpression> = null;
		try {
			var valueId = typer.expressionTyper.typedValueId(typer.typeExpressionId(expression, new Scope(), expected));
			targetType = expected == null ? b.exprTypeAt(valueId) : expected;
			var initId = typer.coerceId(valueId, targetType, 'inline field "$owner.$name"',
				DiagnosticCode.ASSIGNMENT_OR_BINDING);
			evalValue = InlineConstantEvaluator.evaluateId(b, initId);
			var rootMark = b.markStmts();
			b.pushStmt(b.emitExpressionStmtId(initId, b.exprSpanAt(initId)));
			initializer = typer.finishBuilder(b.commitStmts(rootMark), 1);
		} catch (error:Exception) {
			typer.abortBuilder();
			typer.leaveBody(body);
			throw error;
		}
		var value:Null<TypedExpression> = null;
		if (evalValue != null) {
			var vb = typer.pushBuilder();
			try {
				var litId = InlineConstantEvaluator.emitLocatedId(vb, evalValue, evalValue.span),
					coercedId = typer.coerceId(litId, targetType, 'inline field "$owner.$name"',
						DiagnosticCode.ASSIGNMENT_OR_BINDING),
					valMark = vb.markStmts();
				vb.pushStmt(vb.emitExpressionStmtId(coercedId, vb.exprSpanAt(coercedId)));
				var valBody = typer.finishBuilder(vb.commitStmts(valMark), 1);
				value = TypedBody.decodeInitializer(valBody);
				valBody.release();
			} catch (error:Exception) {
				typer.abortBuilder();
				typer.leaveBody(body);
				throw error;
			}
		}
		typer.leaveBody(body);
		return {initializer: initializer, value: value};
	}

	static function rawPointerPointeeType(typer:BodyTyper, type:CompilerType):Null<CompilerType>
		return switch type {
			case TAbstract(name, arguments, _) if (name.name == "RawPtr" || name.name.endsWith(".RawPtr")):
				arguments.length == 1 ? arguments[0] : null;
			case _:
				null;
		};

	/** Resolve an inline static field to its memoized compile-time value directly into `b`. */
	static function inlineStaticFieldExpressionId(typer:BodyTyper, b:TypedBodyBuilder, owner:String, name:String,
			span:SourceSpan):TypedExprId {
		var resolved = resolveInlineConstant(typer, owner, name, span);
		if (resolved != null) {
			recordInlineConstantDependency(typer, owner + "." + name);
			for (target in resolved.dependencies)
				recordInlineConstantDependency(typer, target);
		}
		if (resolved == null)
			return TypedExprId.NONE;
		return InlineConstantEvaluator.emitLocatedId(b, resolved.value, span, owner + "." + name);
	}

	/**
	 * Substitution must retain the dependencies erased by constant folding, including inside default arguments: the unit reads the
	 * constant's initializer, with its position, which its code holds.
	 */
	static function recordInlineConstantDependency(typer:BodyTyper, target:String):Void {
		typer.inlineConstantResolver.recordDependency(target);
		var recorder = typer.session.declarations.reads;
		if (recorder != null)
			recorder.read(FactAspect.Initializer, target);
	}

	/** An enum abstract's value substituted at a use: the unit reads the abstract, whose shape holds its values and their lines. */
	static function recordEnumAbstractValue(typer:BodyTyper, abstractName:String):Void {
		typer.inlineConstantResolver.recordDependency(abstractName);
		var recorder = typer.session.declarations.reads;
		if (recorder != null)
			recorder.read(compiler.semantic.DeclarationFacts.FactAspect.Shape, abstractName);
	}

	/** Columnar `typedMember`: public entry for `FunctionValueCalls`. */
	static function isFinalInstanceField(typer:BodyTyper, type:CompilerType, name:String):Bool
		return switch type {
			case TInstance(NominalKind.Class, className, _):
				var declaration = typer.session.classForField(className, name);
				if (declaration == null) false;
				else {
					var found = false;
					for (field in declaration.fields)
						if (field.name == name && !field.isStatic) {
							found = true;
							if (field.isFinal)
								return true;
						}
					if (found || declaration.base == null)
						false;
					else
						isFinalInstanceField(typer,
							typer.session.declarations.resolve(declaration.base, declaration.span,
							typer.session.representation.nominalSubstitutions(type)), name);
				}
			default: false;
		};

	/**
	 * `valueId` as its non-null type, for a use that reads it (a receiver, an iterable, an array). A nullable scalar, a nullable
	 * value struct, or an abstract over either has a boxed/optional representation that differs from its plain type, so it is
	 * unwrapped with a cast; any other nullable is the same reference as its plain type, and only its type changes.
	 */
	static function unwrapNullableId(b:TypedBodyBuilder, valueId:TypedExprId,
			relations:TypeRelations):TypedExprId
		return switch b.exprTypeAt(valueId) {
			case TNullable(element) if (boxedWhenNullable(element)
				|| relations.isValueClass(TypeRelations.abstractRepresentation(element))):
				b.emitCastId(valueId, element, b.exprSpanAt(valueId));
			case TNullable(element):
				b.cloneExprWithType(valueId, element);
			default:
				valueId;
		};

	/**
	 * `declaredId`, the receiver of a method call, as the value the method is called on. A nullable number reads as the number,
	 * null giving its default with W1001, as it does wherever a number is needed. A nullable abstract over a number is not
	 * read as the abstract, here as in an assignment (E1002): its null has no default, so it is checked first.
	 */
	static function methodReceiverId(typer:BodyTyper, declaredId:TypedExprId):TypedExprId {
		var b = typer.activeBuilder,
			declaredType = b.exprTypeAt(declaredId);
		switch declaredType {
			case TNullable(element = TAbstract(_, _, _)) if (boxedWhenNullable(element)):
				BodyTyper.fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
					'${SemanticSignature.display(declaredType)} may be null: check it before calling a method on it',
					b.exprSpanAt(declaredId));
			case TNullable(element) if (boxedWhenNullable(element)):
				return typer.coerceId(declaredId, element, "method receiver");
			default:
		}
		return unwrapNullableId(b, declaredId, typer.session.relations);
	}

	static function boxedWhenNullable(type:CompilerType):Bool
		return switch type {
			case TInt | TInt64 | TBool | TFloat | TNativeScalar(_): true;
			case TAbstract(_, _, representation): boxedWhenNullable(representation);
			default: false;
		};

	/**
	 * A call of the property setter `setter` on `objectId` with `valueId`. As for a getter, the setter of a
	 * generic class takes and returns its type parameter's representation, not the substituted type.
	 */
	static function propertySetterCallId(typer:BodyTyper, objectId:TypedExprId, setter:String, valueId:TypedExprId,
			span:SourceSpan):TypedExprId {
		var b = typer.activeBuilder,
			objectType = b.exprTypeAt(objectId),
			representation = typer.session.representation,
			method = typer.session.signatures.required(setter),
			methodInfo = typer.session.methodInfoOf(setter),
			owner = methodInfo == null ? BodyTyper.requiredString(BodyTyper.parentPath(setter)) : methodInfo.owner;
		return representation.throughOwnerId(b, objectType, [objectId, valueId],
			representation.resolveMethodResult(objectType, owner, method).physical, Calls(setter), span,
			(tb, ownerType, valueIds) -> {
				var adaptedArgId = representation.adaptSingleMethodArgumentId(tb, ownerType, owner, method,
					valueIds[1]),
					methodResult = representation.resolveMethodResult(ownerType, owner, method),
					mark = tb.markExprs();
				tb.pushExpr(adaptedArgId);
				var start = tb.commitExprs(mark);
				return tb.emitMethodCallIds(valueIds[0], setter, start, 1, methodResult.physical, span);
			});
	}

	static function findStaticField(typer:BodyTyper, className:String, name:String, span:SourceSpan):{
		owner:String,
		type:CompilerType
	} {
		var result = findStaticFieldNullable(typer, className, name);
		if (result != null)
			return result;
		var leftOut = typer.session.declarations.leftOutDeclaration(className, name);
		if (leftOut != null)
			throw MissingMember.leftOut(leftOut, span);
		throw new CompileError(new Diagnostic(DiagnosticCode.NAME_OR_MEMBER,
			'Unknown static field "${TypeStatics.displayOwner(className)}.$name"', span));
	}

	static function findStaticFieldNullable(typer:BodyTyper, className:String, name:String):Null<{
		owner:String,
		type:CompilerType
	}> {
		var found = MemberAccess.classField(typer.session, className, name, true);
		return found == null ? null : {
			owner: found.declaration.name,
			type: typer.session.declarations.types.fieldType(found.declaration.name, found.field,
				typer.context.typeSubstitutions)
		};
	}

	static function rejectInlineFieldMutation(typer:BodyTyper, owner:String, name:String, span:SourceSpan):Void {
		var classDecl = typer.session.classForField(DeclarationId.of(owner), name);
		if (classDecl == null)
			return;
		for (field in classDecl.fields)
			if (field.isStatic && field.isInline && field.name == name)
				BodyTyper.fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Cannot assign to inline field "$owner.$name"',
					span);
	}

	static function expectedEnumLiteralId(typer:BodyTyper, name:String, expectedType:Null<CompilerType>,
			span:SourceSpan):TypedExprId {
		var expectedEnumId = BodyTyper.enumId(expectedType);
		if (expectedEnumId == null || !typer.session.enumDecls.existsById(expectedEnumId.symbol))
			return TypedExprId.NONE;
		var declaration = typer.session.enumDecls.getById(expectedEnumId.symbol),
			caseName = BodyTyper.lastPathSegment(name);
		for (index in 0...declaration.cases.length) {
			var enumCase = declaration.cases[index];
			if (enumCase.name == caseName && enumCase.params.length == 0)
				return typer.activeBuilder.emitEnumLiteral(declaration.name, index,
					enumLiteralType(typer, declaration, expectedType, span), span);
		}
		return TypedExprId.NONE;
	}

	/**
	 * The enum abstract value a bare name picks out where a value of `expectedType` is wanted. Enum
	 * abstracts lower to their underlying type, so the expected type only says which underlying type the
	 * value must have; the abstracts over it that declare the name compete as in `findBareEnumAbstract`.
	 * Null when nothing is expected or the name is not such a value (an ambiguous name is left to the
	 * ordinary lookup, which reports it). Only called for a bare reference.
	 */
	static function expectedEnumAbstractValueId(typer:BodyTyper, name:String, expectedType:Null<CompilerType>,
			span:SourceSpan):TypedExprId {
		var valueName = BodyTyper.lastPathSegment(name), expected = expectedType;
		if (expected != null)
			switch expected {
				case TNullable(inner):
					expected = inner;
				default:
			}
		var constantOwner = typer.session.constants.enumAbstractConstantOwner;
		var declaration = expected == null
			? (constantOwner == null ? null : typer.session.enumAbstractDecls.get(constantOwner))
			: switch expected {
				case TAbstract(id, _, _):
					var found = typer.session.enumAbstractDecls.getById(id.symbol);
					found != null ? found : constantOwner == null
						? null : typer.session.enumAbstractDecls.get(constantOwner);
				default:
					constantOwner == null ? null : typer.session.enumAbstractDecls.get(constantOwner);
			};
		if (declaration != null) {
			var values = declaration.values;
			if (values != null)
				for (value in values)
					if (value.name == valueName)
						return EnumAbstractValues.typedId(typer, typer.activeBuilder, declaration, value, span);
		}
		return TypedExprId.NONE;
	}

	/** The enum abstract value `name` names, qualified (`Color.Blue`) or bare (`Blue`), or `TypedExprId.NONE` when it names none. */
	static function enumAbstractValueReferenceId(typer:BodyTyper, name:String, span:SourceSpan):TypedExprId {
		var path = compiler.core.QualifiedName.parent(name), declaration:Null<compiler.syntax.Ast.AstAbstract> = null;
		if (path == null)
			declaration = findBareEnumAbstract(typer, name, span);
		else {
			var owner = typer.session.enumAbstractName(path);
			declaration = owner == null ? null : typer.session.enumAbstractDecls.get(owner);
		}
		if (declaration != null) {
			var valueName = compiler.core.QualifiedName.last(name);
			var values = declaration.values;
			if (values != null)
				for (value in values)
					if (value.name == valueName)
						return EnumAbstractValues.typedId(typer, typer.activeBuilder, declaration, value, span);
		}
		return TypedExprId.NONE;
	}

	/**
	 * The enum abstract an uncontextualized bare value name belongs to, among those Haxe makes visible without a qualifier: in an
	 * enum abstract's own code (its methods and its statics' initializers) its values are its own members and win; then the enum
	 * abstracts declared in the same file. An imported abstract's values reach the typer qualified (name resolution installs them as
	 * the constructors of an imported enum are), and an abstract elsewhere in the program, its package's included, is not visible.
	 * Two abstracts of the file declaring the value are an error.
	 */
	static function findBareEnumAbstract(typer:BodyTyper, name:String,
			span:SourceSpan):Null<compiler.syntax.Ast.AstAbstract> {
		var lexicalOwner = typer.context.lexicalOwner,
			own = lexicalOwner == null
				? null : typer.session.enumAbstractDecls.get(TypeStatics.displayOwner(lexicalOwner));
		if (own != null) {
			var values = own.values;
			if (values != null)
				for (value in values)
					if (value.name == name)
						return own;
		}
		var found:Null<compiler.syntax.Ast.AstAbstract> = null,
			declaredBy:Array<String> = [];
		for (candidate in typer.session.enumAbstractsInFile(span.file.path)) {
			var values = candidate.values;
			if (values != null)
				for (value in values)
					if (value.name == name) {
						found = candidate;
						declaredBy.push(candidate.name);
					}
		}
		if (declaredBy.length > 1) {
			declaredBy.sort(Reflect.compare);
			BodyTyper.fail(DiagnosticCode.NAME_OR_MEMBER,
				'Ambiguous enum abstract value "$name": it is declared by ${[for (owner in declaredBy) '"$owner"'].join(", ")}'
				+ '. Qualify it with its abstract, for example "${declaredBy[0]}.$name"',
				span);
		}
		return found;
	}

	/**
	 * The case with a payload a bare `name` picks out as a value: one of the enum the expected function type returns, else
	 * the one case of that name among the enums this file sees. Null when there is none.
	 */
	static function namedPayloadCase(typer:BodyTyper, name:String, expectedType:Null<CompilerType>,
			span:SourceSpan):Null<{
				enumName:String,
				index:Int
			}> {
		var expectedFunction = BodyTyper.expectedFunctionType(expectedType),
			expectedEnumId = expectedFunction == null ? null : BodyTyper.enumId(expectedFunction.result);
		if (expectedEnumId != null && typer.session.enumDecls.existsById(expectedEnumId.symbol)) {
			var declaration = typer.session.enumDecls.getById(expectedEnumId.symbol);
			for (index in 0...declaration.cases.length)
				if (declaration.cases[index].name == name && declaration.cases[index].params.length > 0)
					return {enumName: expectedEnumId.name, index: index};
		}
		var found:Null<{enumName:String, index:Int}> = null;
		for (entry in typer.session.enumsInFile(span.file.path)) {
			var declaration = entry.declaration;
			for (index in 0...declaration.cases.length) {
				if (declaration.cases[index].name != name || declaration.cases[index].params.length == 0)
					continue;
				if (found != null)
					BodyTyper.fail(DiagnosticCode.NAME_OR_MEMBER, 'Ambiguous enum value "$name"', span);
				found = {enumName: entry.name, index: index};
			}
		}
		return found;
	}

	/**
	 * A case with a payload named without a call: its constructor as a function, as in Haxe (`mapErr(ConfigError.Unreadable)`).
	 * It is the lambda `(a, b) -> Case(a, b)`, typed against the expected function type, else the case's own payload types;
	 * a generic enum's case needs the expected type, which alone gives its type arguments. `written` is the enum as the source
	 * names it (an alias, or the enum itself), through which the lambda's body constructs the case.
	 */
	static function enumConstructorFunctionId(typer:BodyTyper, written:String, enumName:String, index:Int,
			expectedType:Null<CompilerType>,
			span:SourceSpan, reference:Null<AstReference>, scope:Scope):TypedExprId {
		var declaration = typer.session.enumDecls.required(enumName),
			enumCase = declaration.cases[index],
			arguments:Array<AstArgument> = [],
			passed:Array<AstExpression> = [];
		for (position in 0...enumCase.params.length) {
			var local = typer.session.temporary("__haxeon_payload" + position);
			// The case keeps its payload, so the function may keep each argument.
			arguments.push({
				name: local.name,
				type: InferredType,
				span: span,
				optional: enumCase.params[position].optional,
				local: local,
				metadata: [{name: AstPredicates.ESCAPING_METADATA, arguments: [], span: span}]
			});
			passed.push(TemporaryVariable(local, span));
		}
		var expected = BodyTyper.expectedFunctionType(expectedType) == null ? null : expectedType;
		if (expected == null) {
			if (declaration.typeParameters.length > 0)
				BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
					'Cannot infer the type arguments of "$written.${enumCase.name}" used as a function; give it an expected function type or call it',
					span);
			var instance = CompilerTypes.bareInstance(NominalKind.Enum, DeclarationId.of(enumName));
			expected = CompilerTypes.fn([
				for (parameter in enumCase.params)
					typer.enumParameterType(declaration.typeParameters, parameter, instance)
			], instance, ArgumentFlags.ofArguments(arguments));
		}
		var call = Call(written + "." + enumCase.name, passed, span, reference);
		return typer.typeExpressionId(Lambda(arguments, [Return(call, span)],
			LambdaName.declared(DeclaredLambda.Case, '$enumName.${enumCase.name}', span.file.placeName(span.start)),
			span), scope, expected);
	}

	static function uniqueEnumLiteralId(typer:BodyTyper, name:String, span:SourceSpan):TypedExprId {
		var enumName:Null<String> = null, index = -1;
		for (entry in typer.session.enumsInFile(span.file.path)) {
			var declaration = entry.declaration;
			for (candidateIndex in 0...declaration.cases.length) {
				var enumCase = declaration.cases[candidateIndex];
				if (enumCase.name != name || enumCase.params.length != 0)
					continue;
				if (enumName != null)
					BodyTyper.fail(DiagnosticCode.NAME_OR_MEMBER, 'Ambiguous enum value "$name"', span);
				enumName = entry.name;
				index = candidateIndex;
			}
		}
		if (enumName == null)
			return TypedExprId.NONE;
		return typer.activeBuilder.emitEnumLiteral(enumName, index,
			enumLiteralType(typer, typer.session.enumDecls.required(enumName), null, span), span);
	}

	/**
	 * The type of a constructor without arguments of `declaration`: the instance `expectedType` names with every type argument,
	 * else one whose type parameters what the value meets fixes (`GenericInstantiation.constructedEnumType`).
	 */
	static function enumLiteralType(typer:BodyTyper, declaration:compiler.syntax.Ast.AstEnum,
			expectedType:Null<CompilerType>,
			span:SourceSpan):CompilerType {
		var expected = BodyTyper.enumInstance(expectedType);
		var result = if (expected == null)
			typer.genericInstantiation.constructedEnumType(declaration.name, declaration.typeParameters, null, span);
		else switch expected {
			case TInstance(Enum, name, arguments) if (name.name == declaration.name
				&& arguments.length == declaration.typeParameters.length):
				expected;
			default: typer.genericInstantiation.constructedEnumType(declaration.name, declaration.typeParameters, null,
				span);
		};
		typer.session.enumRepresentations.discover(result);
		return result;
	}

	/** Columnar receiver resolution; returns `TypedExprId.NONE` when `name` names no receiver. */
	static function resolveReceiverId(typer:BodyTyper, name:String, span:SourceSpan, reference:Null<AstReference>,
			scope:Scope):TypedExprId {
		var b = typer.activeBuilder;
		var thisType = scope.receiverType();
		if (referenceBinding(typer, name, span, name, scope) != null
			|| (thisType != null && findFieldType(typer, thisType, name) != null))
			return typeVariableExpressionId(typer, name, span, reference, scope, null);
		var owner = typer.context.lexicalOwner,
			staticField:Null<{owner:String, type:CompilerType}> = null;
		if (owner != null)
			staticField = findStaticFieldNullable(typer, owner, name);
		if (staticField != null)
			return typeVariableExpressionId(typer, name, span, reference, scope, null);
		if (typer.session.hasClass(name))
			return b.emitClassRef(name, CompilerTypes.classValue(DeclarationId.of(name)), span);
		return TypedExprId.NONE;
	}

	static function findFieldType(typer:BodyTyper, type:CompilerType, name:String):Null<CompilerType>
		return switch type {
			case TAnonymous(_, fields):
				var found:Null<CompilerType> = null;
				for (field in fields)
					if (field.name == name)
						found = field.type;
				found;
			case TInstance(Class, className, _):
				var found:Null<CompilerType> = null;
				var classDecl = typer.session.classForField(className, name);
				if (classDecl != null) {
					for (field in classDecl.fields)
						if (field.name == name && !field.isStatic)
							found = typer.session.declarations.types.fieldType(className.name, field,
								typer.session.representation.nominalSubstitutions(type));
					var base = classDecl.base;
					if (found == null && base != null)
						found = findFieldType(typer, typer.session.declarations.resolve(base, classDecl.span,
							typer.session.representation.nominalSubstitutions(type)), name);
				}
				found;
			case TInstance(Interface, _, _):
				var property = InterfaceProperties.find(typer.session, type, name);
				property == null ? null : InterfaceProperties.typeOf(typer.session, type, property);
			case TAbstract(_, _, _):
				var property = AbstractProperties.find(typer.session, type, name);
				property == null ? null : AbstractProperties.typeOf(typer.session, type, property);
			default: null;
		};

	/** Columnar version of `accessorPropertyWrite`; returns `TypedExprId.NONE` when `objectId` has no such property. */
	static function accessorPropertyWriteId(typer:BodyTyper, objectId:TypedExprId, name:String,
			valueExpr:compiler.syntax.AstExprRef,
			span:SourceSpan, scope:Scope, ?assigned:AssignedValue):TypedExprId {
		var b = typer.activeBuilder,
			objectType = b.exprTypeAt(objectId);
		var interfaceProperty = InterfaceProperties.find(typer.session, objectType, name);
		if (interfaceProperty != null) {
			var setter = InterfaceProperties.accessor(typer.session, interfaceProperty, false, span),
				type = InterfaceProperties.typeOf(typer.session, objectType, interfaceProperty),
				valId = typer.coerceId(typer.typeWrittenId(valueExpr, scope, type), type, 'field "$name"',
					DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span));
			if (assigned != null)
				valId = assigned.bindId(b, valId, b.exprTypeAt(valId));
			typer.session.invalidateUnknownCall(scope);
			scope.invalidateField(name);
			var callId = propertySetterCallId(typer, objectId, setter, valId, span);
			return assigned == null ? callId : assigned.setterId(b, callId);
		}
		var structureProperty = StructureProperties.find(objectType, name);
		if (structureProperty != null) {
			var structureWriteId = StructureProperties.writeId(typer.session, typer, b, objectId, structureProperty,
				valueExpr, span, scope, assigned);
			if (structureWriteId != TypedExprId.NONE)
				return structureWriteId;
		}
		var property = AbstractProperties.find(typer.session, objectType, name);
		if (property == null)
			return TypedExprId.NONE;
		var setter = AbstractProperties.accessor(typer.session, property, false, span),
			type = AbstractProperties.typeOf(typer.session, objectType, property),
			valId = typer.coerceId(typer.typeWrittenId(valueExpr, scope, type), type, 'field "$name"',
				DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span));
		if (assigned != null)
			valId = assigned.bindId(b, valId, b.exprTypeAt(valId));
		var callId = typer.callResolver.abstracts.typeAbstractAccessorCallId(objectId, setter, [valId], span, scope);
		return assigned == null ? callId : assigned.setterId(b, callId);
	}

	static function typeAssignmentValueId(typer:BodyTyper, body:AstBody, id:AstStmtId, span:SourceSpan,
			scope:Scope):TypedExprId
		return typer.statementTyper.typeAssignmentValueId(body, id, span, scope);

	/**
	 * The receiver of a member named without one: `this`, as the abstract's own type in an abstract's method (where `this` itself
	 * reads as the underlying value), so its properties are found.
	 */
	static function implicitReceiverId(typer:BodyTyper, span:SourceSpan, scope:Scope):TypedExprId {
		var receiverId = typeVariableExpressionId(typer, "this", span, null, scope, null),
			thisType = scope.receiverType();
		if (thisType == null)
			return receiverId;
		return switch thisType {
			case TAbstract(_, _, _): typer.session.representation.boundaryCastId(typer.activeBuilder, receiverId,
				thisType);
			default: receiverId;
		};
	}

	/** The index of a `Dynamic` value, which must be an Int as Haxe requires (`d["key"]` is an error there too). */
	static function dynamicIndexId(typer:BodyTyper, indexId:TypedExprId):TypedExprId
		return typer.coerceId(ConversionResolver.plainValueId(indexId, typer), TInt, "array index",
			DiagnosticCode.INDEX_OR_ITERATION);

	/**
	 * `receiver[index]` read, or with `store` `receiver[index] = value` stored, through the method its abstract declares
	 * `@:arrayAccess` (`arguments` are the index and, for a store, the value); returns `TypedExprId.NONE` when it declares none.
	 */
	static function abstractIndexCallId(typer:BodyTyper, receiverId:TypedExprId, index:compiler.syntax.AstExprRef,
			stored:Null<compiler.syntax.AstExprRef>, span:SourceSpan, scope:Scope):TypedExprId {
		var b = typer.activeBuilder,
			receiverType = b.exprTypeAt(receiverId),
			store = stored != null;
		var method = AbstractForwarding.accessMethod(typer.session, receiverType, store);
		if (method == null && store && AbstractForwarding.readsByIndex(typer.session, receiverType))
			BodyTyper.fail(DiagnosticCode.ARRAY_REQUIRED,
				'"${compiler.semantic.SemanticSignature.display(receiverType)}" is indexed for reads only: a store needs an @:arrayAccess method taking the index and the value',
				span);
		if (method == null)
			return TypedExprId.NONE;
		var callId = typer.callResolver.abstracts.typeAbstractMethodCallId(receiverId, method,
			compiler.syntax.AstExprList.ofSyntax(stored == null ? [index.syntax()] : [index.syntax(), stored.syntax()]),
			span, scope);
		if (callId == TypedExprId.NONE)
			throw new InternalError('@:arrayAccess method $method was not resolved');
		return callId;
	}

}
