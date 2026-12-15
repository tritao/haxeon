package compiler.types.typing.calls;

import compiler.syntax.ArgumentFlags;
import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstExprList;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.core.DiagnosticCode;
import compiler.core.Diagnostic;
import compiler.core.UnresolvedNameKind;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceSpan;
import compiler.runtime.PlatformAbi;
import compiler.syntax.Ast.AstAbstract;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.AstTypeConstraint;
import compiler.syntax.AstPredicates;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.analysis.Scope;
import compiler.types.analysis.AbstractConstructorNormalizer;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedExpressionKind;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.DeclarationIndex;
import compiler.semantic.SemanticSignature;
import compiler.types.typing.BodyTyping;
import compiler.types.typing.GenericInstantiation;
import compiler.types.typing.TypingSession;
import compiler.types.typing.ConversionResolver;
import compiler.types.typing.MemberAccess;
import compiler.types.typing.AnonymousTypeRegistry;

/**
 * Constructions (`CallResolver`): `new` of a class, an alias or an abstract, its type arguments written or inferred from the
 * constructor's arguments and checked against their constraints, and a struct's copy with fields replaced (`with`).
 */
@:nullSafety(Strict)
class ConstructionCalls {
	final calls:CallResolver;
	final session:TypingSession;
	final genericInstantiation:GenericInstantiation;
	final bodyTyper:BodyTyping;

	public function new(calls:CallResolver, session:TypingSession, genericInstantiation:GenericInstantiation,
			bodyTyper:BodyTyping) {
		this.calls = calls;
		this.session = session;
		this.genericInstantiation = genericInstantiation;
		this.bodyTyper = bodyTyper;
	}

	/**
	 * `value.with(field: replacement, ...)` on a struct with a memberwise constructor and no `with` of its own: a copy of
	 * `value` with the named fields replaced, as `new S(...)` from the replacements and `value`'s other fields. The value is
	 * evaluated once, first, then the replacements in the order written, which names fields in their declared order. Null
	 * when the value is no such struct.
	 */
	public function typeStructWith(receiver:TypedExpression, arguments:AstExprList, span:SourceSpan,
			scope:Scope):Null<TypedExpression> {
		var typeName = switch receiver.type {
			case TInstance(_, name, _): name.name;
			default: null;
		};
		if (typeName == null)
			return null;
		var constructor = session.signatureOf(typeName + ".new");
		if (constructor == null)
			return null;
		if (!compiler.semantic.ImplicitConstructors.isMemberwise(constructor))
			return null;
		for (index in 0...arguments.length)
			if (arguments.kind(index) != KNamedArgument)
				fail(DiagnosticCode.CALL_FORM, '`with` on "$typeName" takes the fields it replaces by name',
					arguments.span(index));
		// Every field may be left as it is.
		var fields:Array<AstArgument> = [
			for (argument in constructor.arguments)
				{name: argument.name, type: argument.type, span: argument.span, optional: true}
		];
		var bound = NamedArguments.bind(fields, arguments, 0, typeName + ".with"),
			held = session.numberedTemporary("__haxeon_with"),
			inner = new Scope(scope);
		var heldBinding = inner.define(held.name, receiver.type, span, true, null, false, null, held);
		var passed:Array<AstExpression> = [
			for (index in 0...fields.length)
				index < bound.length
				&& !NamedArguments.isDefault(bound, index) ? bound.syntax(index) : Member(TemporaryVariable(held,
				span), fields[index].name, span)
		];
		var made = bodyTyper.typeExpression(New(typeName, passed, span), inner, receiver.type);
		return new TypedExpression(TBlockExpression([TVar(heldBinding.local, receiver, span)], made), made.type, span);
	}

	public static inline function hasRuntimeConstructor(hasExplicit:Bool,
			decl:Null<compiler.syntax.Ast.AstClass>):Bool
		return hasExplicit
			|| (decl != null && decl.isStruct == true
			&& compiler.semantic.ImplicitConstructors.hasInstanceInitializers(decl));

	public function typeInferredClassConstruction(typeName:String, arguments:AstExprList, span:SourceSpan,
			scope:Scope,
			expectedType:Null<CompilerType>):TypedExpression {
		var declaration = session.classDecls.required(typeName),
			parameters = declaration.typeParameters,
			substitutions:Map<String, CompilerType> = [];
		var constructorExpectation = switch expectedType {
			case TNullable(element): element;
			default: expectedType;
		};
		var contextualArguments:Null<Array<CompilerType>> = null;
		switch constructorExpectation {
			case TInstance(NominalKind.Class, expectedName, values):
				if (expectedName.name == typeName)
					contextualArguments = values;
			default:
		}
		if (contextualArguments != null)
			for (index in 0...parameters.length)
				if (index < contextualArguments.length)
					substitutions.set(parameters[index], contextualArguments[index]);

		var constructorName = typeName + ".new",
			constructor = session.signatureOf(constructorName),
			hasRuntimeCtor = hasRuntimeConstructor(constructor != null, declaration);
		if (constructor == null) {
			if (declaration.isStruct != true)
				fail(DiagnosticCode.CALL_FORM, 'Class "$typeName" does not have a constructor', span);
			if (arguments.length != 0)
				fail(DiagnosticCode.CALL_FORM, 'Constructor "$typeName" expects 0 arguments, got ${arguments.length}',
					span);
		} else {
			var required = constructor.arguments.length;
			arguments = NamedArguments.bind(constructor.arguments, arguments, 0, constructorName);
			while (required > 0 && AstPredicates.isOptionalArgument(constructor.arguments[required - 1]))
				required--;
			if (arguments.length < required || arguments.length > constructor.arguments.length) {
				var expected = required == constructor.arguments.length
					? '$required' : '$required to ${constructor.arguments.length}';
				fail(DiagnosticCode.CALL_FORM,
					'Function "$constructorName" expects $expected arguments, got ${arguments.length}', span);
			}
		}

		var typed:Array<TypedExpression> = [],
			// Parameters skipped before a named one: their defaults are typed once the arguments have fixed the types.
			skipped:Array<Int> = [];
		for (index in 0...arguments.length) {
			if (NamedArguments.isDefault(arguments, index)) {
				skipped.push(index);
				typed.push(new TypedExpression(TNullLiteral, TNull, span));
				continue;
			}
			var expectedArgument:Null<CompilerType> = null;
			if (CallArguments.allTypeParametersBound(parameters, substitutions) && constructor != null)
				expectedArgument = genericInstantiation.expectedArgumentType(constructor, index,
					constructor.arguments[index], substitutions);
			var argument = calls.callArguments.typeCallArgument(arguments, index, scope, expectedArgument);
			if (constructor != null)
				genericInstantiation.inferArgumentTypeParameters(constructor, index, constructor.arguments[index],
					argument.type, parameters, substitutions, argument.span);
			typed.push(argument);
		}
		for (parameter in parameters)
			if (!substitutions.exists(parameter))
				fail(DiagnosticCode.TYPE_CONSTRAINT,
					'Cannot infer generic type parameter "$parameter" for constructor "$typeName"', span);
		genericInstantiation.settleNullArguments(substitutions);
		validateTypeParameterConstraints(typeName, declaration.typeConstraints, substitutions, span);

		if (constructor != null) {
			var semanticExpected = bodyTyper.argumentTypesOf(constructor, substitutions);
			for (index in skipped) {
				var parameter = constructor.arguments[index];
				if (parameter.defaultValue != null)
					typed[index] = bodyTyper.typeDefaultExpression(parameter, semanticExpected[index], constructorName);
			}
			for (index in arguments.length...constructor.arguments.length) {
				var parameter = constructor.arguments[index],
					defaultValue = parameter.defaultValue;
				if (CallArguments.isSourceLocationParameter(parameter))
					typed.push(calls.callArguments.typeExpressionValue(bodyTyper.posInfosExpression(span), scope,
						semanticExpected[index]));
				else if (defaultValue == null)
					typed.push(new TypedExpression(TNullLiteral, TNull, span));
				else
					typed.push(bodyTyper.typeDefaultExpression(parameter, semanticExpected[index], constructorName));
			}
			typed = calls.callArguments.coerceArguments(typed, semanticExpected, constructorName);
			bodyTyper.recordBorrowedArguments(typed, semanticExpected,
				ArgumentFlags.ofArguments(constructor.arguments));
		}
		if (declaration.isExtern != true)
			ConversionResolver.recordTypeParameterInstantiations(session, typeName, parameters, substitutions);
		var typeArguments = [for (parameter in parameters) CallArguments.requiredMapValue(substitutions, parameter)],
			valueType = CompilerTypes.instance(NominalKind.Class, DeclarationId.of(typeName), typeArguments),
			representationArguments = session.representation.adaptConstructorArguments(valueType, typeName, constructor,
				typed);
		return new TypedExpression(TNew(typeName, representationArguments, hasRuntimeCtor),
			valueType, span);
	}

	/** Resolves explicit and inferred class construction, including abstract constructors. */
	public function typeConstruction(typeName:String, typeArguments:Array<AstType>, arguments:AstExprList,
			span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>, hasExplicitTypeArguments:Bool):TypedExpression {
		var alias = session.declarations.aliases.get(typeName);
		if (alias != null) {
			if (compiler.types.DeclarationIndex.isPlaceholderAliasDecl(alias)) {
				for (index in 0...arguments.length)
					bodyTyper.typeArgument(arguments, index, scope, TDynamic);
				return new TypedExpression(TNullLiteral, TDynamic, span);
			}
			return typeAliasConstruction(alias, typeArguments, arguments, span, scope, expectedType,
				hasExplicitTypeArguments);
		}
		MemberAccess.method(session, typeName, "new", span);
		if (session.declarations.abstracts.exists(typeName))
			return typeAbstractConstruction(typeName, typeArguments, arguments, span, scope, expectedType);
		if (session.hasClass(typeName) && session.classDecls.required(typeName).isAbstract == true)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
				'Class "$typeName" is abstract: construct one of its subclasses', span);
		if (hasExplicitTypeArguments) {
			var classDecl = session.classDecls.get(typeName);
			if (classDecl == null && session.hasInterface(typeName))
				fail(DiagnosticCode.CALL_FORM, 'Cannot construct interface "$typeName"', span);
			if (classDecl == null)
				throw new CompileError(Diagnostic.unresolved(DiagnosticCode.DECLARATION_OR_MODIFIER,
					UnresolvedNameKind.WantedClass, typeName, span));
			var valueType = session.representation.semanticType(AppliedType(typeName, typeArguments), span,
				session.currentContext.typeSubstitutions),
				substitutions = session.representation.nominalSubstitutions(valueType),
				constructorName = typeName + ".new",
				constructor = session.signatureOf(constructorName),
				hasRuntimeCtor = hasRuntimeConstructor(constructor != null, classDecl);
			if (classDecl.isExtern != true)
				ConversionResolver.recordTypeParameterInstantiations(session, typeName, classDecl.typeParameters,
					substitutions);
			new AnonymousTypeRegistry(session).register(valueType);
			if (constructor == null) {
				if (classDecl.isStruct != true)
					fail(DiagnosticCode.CALL_FORM, 'Class "$typeName" does not have a constructor', span);
				if (arguments.length != 0)
					fail(DiagnosticCode.CALL_FORM,
						'Constructor "$typeName" expects 0 arguments, got ${arguments.length}',
						span);
			}
			var semanticArguments = constructor == null ? [] : calls.callArguments.typeDeclaredCallArguments(arguments,
				constructor, scope, constructorName, span,
				substitutions),
				typed = session.representation.adaptConstructorArguments(valueType, typeName, constructor,
					semanticArguments);
			return new TypedExpression(TNew(typeName, typed, hasRuntimeCtor), valueType, span);
		}
		var classDecl = session.classDecls.get(typeName);
		if (classDecl == null && session.hasInterface(typeName))
			fail(DiagnosticCode.CALL_FORM, 'Cannot construct interface "$typeName"', span);
		if (classDecl == null && !PlatformAbi.isType(typeName))
			throw new CompileError(Diagnostic.unresolved(DiagnosticCode.DECLARATION_OR_MODIFIER,
				UnresolvedNameKind.WantedClass, typeName, span));
		if (classDecl != null && classDecl.typeParameters.length > 0)
			return typeInferredClassConstruction(typeName, arguments, span, scope, expectedType);
		var constructorName = typeName + ".new",
			constructor = session.signatureOf(constructorName),
			hasConstructor = constructor != null,
			hasRuntimeCtor = hasRuntimeConstructor(hasConstructor, classDecl);
		var expected = hasConstructor ? null : PlatformAbi.constructorArguments(typeName),
			resolvedExpected:Array<CompilerType> = [];
		if (expected != null)
			resolvedExpected = expected;
		if (!hasConstructor && expected == null && (classDecl == null || classDecl.isStruct != true))
			fail(DiagnosticCode.CALL_FORM, 'Class "$typeName" does not have a constructor', span);
		if (!hasConstructor && arguments.length != resolvedExpected.length)
			fail(DiagnosticCode.CALL_FORM,
				'Constructor "$typeName" expects ${resolvedExpected.length} arguments, got ${arguments.length}', span);
		var typed = constructor != null ? calls.callArguments.typeDeclaredCallArguments(arguments,
			constructor, scope,
			constructorName, span) : calls.callArguments.typeCallArguments(arguments, resolvedExpected, scope,
			constructorName, span),
			nativeConstructor = PlatformAbi.constructorNative(typeName),
			valueType = PlatformAbi.valueType(typeName);
		return nativeConstructor == null
			? new TypedExpression(TNew(typeName, typed, hasRuntimeCtor), valueType,
			span) : new TypedExpression(TCall(nativeConstructor, typed), valueType, span);
	}

	/**
	 * `new` through a typedef constructs the type it names, as in Haxe. Type arguments written on the typedef are put into its
	 * target; when a generic typedef is written without them, the target's are inferred as for the target itself.
	 */
	function typeAliasConstruction(alias:compiler.syntax.Ast.AstTypeAlias, typeArguments:Array<AstType>,
			arguments:AstExprList, span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>,
			hasExplicitTypeArguments:Bool):TypedExpression {
		var target = alias.type, inferred = !hasExplicitTypeArguments && alias.typeParameters.length > 0;
		if (hasExplicitTypeArguments) {
			// Checks the arguments against the typedef's parameters and constraints before they reach the target.
			session.declarations.resolve(AppliedType(alias.name, typeArguments), span,
				session.currentContext.typeSubstitutions);
			target = compiler.semantic.ImplicitConstructors.substitute(target, [
				for (index in 0...typeArguments.length)
					alias.typeParameters[index] => typeArguments[index]
			]);
		}
		return switch target {
			case NamedType(name): typeConstruction(name, [], arguments, span, scope, expectedType, false);
			case AppliedType(name, targetArguments) if (inferred):
				if (!isDirectParameterForwarding(alias.typeParameters, targetArguments))
					fail(DiagnosticCode.TYPE_CONSTRAINT,
						'Cannot infer type parameters for typedef "${alias.name}"; specify them explicitly', span);
				typeConstruction(name, [], arguments, span, scope, expectedType, false);
			case AppliedType(name, targetArguments): typeConstruction(name, targetArguments, arguments, span, scope,
				expectedType, true);
			default:
				throw new CompileError(new Diagnostic(DiagnosticCode.CALL_FORM,
					'Type "${alias.name}" cannot be constructed', span));
		};
	}

	static function isDirectParameterForwarding(parameters:Array<String>, targetArguments:Array<AstType>):Bool {
		if (parameters.length != targetArguments.length)
			return false;
		var seen:Map<String, Bool> = [];
		for (argument in targetArguments)
			switch argument {
				case NamedType(name) if (parameters.indexOf(name) >= 0 && !seen.exists(name)):
					seen.set(name, true);
				default:
					return false;
			}
		return true;
	}

	function typeAbstractConstruction(name:String, typeArguments:Array<AstType>, arguments:AstExprList,
			span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>):TypedExpression {
		var decl = session.declarations.abstracts.required(name),
			constructorName = name + ".new",
			constructor = session.signatureOf(constructorName);
		if (constructor == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
				'Abstract "$name" has no constructor', span));
		var inferred = typeArguments.length == 0
			&& decl.typeParameters.length > 0 ? inferAbstractConstruction(decl, constructor, arguments, span, scope,
			expectedType) : null,
			valueType = inferred != null ? inferred.type : typeArguments.length == 0
				? session.representation.semanticType(NamedType(name),
				span, session.currentContext.typeSubstitutions)
				: session.representation.semanticType(AppliedType(name, typeArguments), span,
				session.currentContext.typeSubstitutions);
		if (decl.isExtern == true) {
			var typed = calls.callArguments.typeDeclaredCallArguments(arguments, constructor, scope, constructorName,
				span);
			return new TypedExpression(TCall(constructorName, typed), valueType, span);
		}
		var substitutions = switch valueType {
			case TAbstract(_, appliedArguments, _):
				session.representation.typeParameterSubstitutions(decl.typeParameters, appliedArguments);
			default: new Map<String, CompilerType>();
		}, representation = session.representation.abstractUnderlying(valueType);
		var normalized = AbstractConstructorNormalizer.normalize(constructor, decl.underlying),
			table = session.types;
		if (table != null)
			table.alias(normalized, constructor);
		var typedArguments = inferred != null ? inferred.arguments : [
			for (index in 0...arguments.length)
				bodyTyper.typeArgument(arguments, index, scope)
		],
			constructed:TypedExpression;
		try {
			constructed = genericInstantiation.specialize(constructorName, normalized, typedArguments, span, scope,
				name, true, substitutions);
		} catch (error:CompileError) {
			throw AbstractConstructorNormalizer.constructorError(error, constructorName);
		}
		return session.representation.boundaryCast(bodyTyper.coerce(constructed, representation,
			'abstract constructor "$constructorName"', DiagnosticCode.TYPE_CONSTRAINT), valueType);
	}

	/**
	 * `new Box(values)` of a generic abstract without type arguments: as Haxe infers them, from the arguments, typed against the
	 * constructor's arguments once those before bind them; a parameter they leave open takes the expected type's
	 * (`var b:Box<Int> = new Box(...)`). The expected type does not steer the arguments: `var b:Box<Float> = new Box([1])` is an
	 * error, as in Haxe.
	 */
	function inferAbstractConstruction(decl:compiler.syntax.Ast.AstAbstract, constructor:AstFunction,
			arguments:AstExprList, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):{
				type:CompilerType,
				arguments:Array<TypedExpression>
			} {
		var parameters = decl.typeParameters, substitutions:Map<String, CompilerType> = [];
		var typed:Array<TypedExpression> = [];
		for (index in 0...arguments.length) {
			var declared = index < constructor.arguments.length ? constructor.arguments[index] : null,
				expectedArgument = declared != null
					&& CallArguments.allTypeParametersBound(parameters, substitutions)
					? genericInstantiation.expectedArgumentType(constructor,
					index, declared, substitutions) : null,
				argument = bodyTyper.typeArgument(arguments, index, scope, expectedArgument);
			if (declared != null)
				genericInstantiation.inferArgumentTypeParameters(constructor, index, declared, argument.type,
					parameters,
					substitutions, argument.span);
			typed.push(argument);
		}
		switch expectedType {
			case TAbstract(expectedName, values, _),
				TNullable(TAbstract(expectedName, values, _)) if (expectedName.name == decl.name):
				for (index in 0...parameters.length)
					if (index < values.length) {
						var inferred = substitutions.get(parameters[index]);
						if (inferred == null || CallArguments.isUninferredParameter(parameters[index], substitutions))
							substitutions.set(parameters[index], values[index]);
						else if (Monomorphs.follow(inferred).match(TMonomorph(_))) {
							// An argument that left it open (`[]`) takes it, as a type variable unifies.
							Monomorphs.unify(inferred, values[index]);
							substitutions.set(parameters[index], Monomorphs.resolve(inferred));
						}
					}
			default:
		}
		for (parameter in parameters)
			if (!substitutions.exists(parameter))
				fail(DiagnosticCode.TYPE_CONSTRAINT,
					'Cannot infer generic type parameter "$parameter" for constructor "${decl.name}"', span);
		genericInstantiation.settleNullArguments(substitutions);
		validateTypeParameterConstraints(decl.name, decl.typeConstraints, substitutions, span);
		return {
			type: TAbstract(DeclarationId.of(decl.name),
				[for (parameter in parameters) CallArguments.requiredMapValue(substitutions, parameter)],
				session.representation.semanticType(decl.underlying, decl.span, substitutions)),
			arguments: typed
		};
	}

	static function pushArgIds(b:TypedBodyBuilder, ids:Array<TypedExprId>):Int {
		if (ids.length == 0)
			return 0;
		var mark = b.markExprs();
		for (id in ids)
			b.pushExpr(id);
		return b.commitExprs(mark);
	}

	/** Columnar version of `typeInferredClassConstruction`. */
	public function typeInferredClassConstructionId(typeName:String, arguments:AstExprList, span:SourceSpan,
			scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var declaration = session.classDecls.required(typeName),
			parameters = declaration.typeParameters,
			substitutions:Map<String, CompilerType> = [];
		var constructorExpectation = switch expectedType {
			case TNullable(element): element;
			default: expectedType;
		};
		var contextualArguments:Null<Array<CompilerType>> = null;
		switch constructorExpectation {
			case TInstance(NominalKind.Class, expectedName, values):
				if (expectedName.name == typeName)
					contextualArguments = values;
			default:
		}
		if (contextualArguments != null)
			for (index in 0...parameters.length)
				if (index < contextualArguments.length)
					substitutions.set(parameters[index], contextualArguments[index]);

		var constructorName = typeName + ".new",
			constructor = session.signatureOf(constructorName),
			hasRuntimeCtor = hasRuntimeConstructor(constructor != null, declaration);
		if (constructor == null) {
			if (declaration.isStruct != true)
				fail(DiagnosticCode.CALL_FORM, 'Class "$typeName" does not have a constructor', span);
			if (arguments.length != 0)
				fail(DiagnosticCode.CALL_FORM, 'Constructor "$typeName" expects 0 arguments, got ${arguments.length}',
					span);
		} else {
			var required = constructor.arguments.length;
			arguments = NamedArguments.bind(constructor.arguments, arguments, 0, constructorName);
			while (required > 0 && AstPredicates.isOptionalArgument(constructor.arguments[required - 1]))
				required--;
			if (arguments.length < required || arguments.length > constructor.arguments.length) {
				var expected = required == constructor.arguments.length
					? '$required' : '$required to ${constructor.arguments.length}';
				fail(DiagnosticCode.CALL_FORM,
					'Function "$constructorName" expects $expected arguments, got ${arguments.length}', span);
			}
		}

		var typed:Array<TypedExprId> = [],
			// Parameters skipped before a named one: their defaults are typed once the arguments have fixed the types.
			skipped:Array<Int> = [];
		for (index in 0...arguments.length) {
			if (NamedArguments.isDefault(arguments, index)) {
				skipped.push(index);
				typed.push(b.emitNullLiteral(TNull, span));
				continue;
			}
			var expectedArgument:Null<CompilerType> = null;
			if (CallArguments.allTypeParametersBound(parameters, substitutions) && constructor != null)
				expectedArgument = genericInstantiation.expectedArgumentType(constructor, index,
					constructor.arguments[index], substitutions);
			var argumentId = calls.callArguments.typeCallArgumentId(arguments, index, scope, expectedArgument);
			if (constructor != null)
				genericInstantiation.inferArgumentTypeParameters(constructor, index, constructor.arguments[index],
					b.exprTypeAt(argumentId), parameters, substitutions, b.exprSpanAt(argumentId));
			typed.push(argumentId);
		}
		for (parameter in parameters)
			if (!substitutions.exists(parameter))
				fail(DiagnosticCode.TYPE_CONSTRAINT,
					'Cannot infer generic type parameter "$parameter" for constructor "$typeName"', span);
		genericInstantiation.settleNullArguments(substitutions);
		validateTypeParameterConstraints(typeName, declaration.typeConstraints, substitutions, span);

		if (constructor != null) {
			var semanticExpected = bodyTyper.argumentTypesOf(constructor, substitutions);
			for (index in skipped) {
				var parameter = constructor.arguments[index];
				if (parameter.defaultValue != null)
					typed[index] = bodyTyper.typeDefaultExpressionId(parameter, semanticExpected[index],
						constructorName);
			}
			for (index in arguments.length...constructor.arguments.length) {
				var parameter = constructor.arguments[index],
					defaultValue = parameter.defaultValue;
				if (CallArguments.isSourceLocationParameter(parameter)) {
					session.immediateLambda = null;
					typed.push(bodyTyper.typeExpressionId(bodyTyper.posInfosExpression(span), scope,
						semanticExpected[index]));
				} else if (defaultValue == null)
					typed.push(b.emitNullLiteral(TNull, span));
				else
					typed.push(bodyTyper.typeDefaultExpressionId(parameter, semanticExpected[index], constructorName));
			}
			for (i in 0...typed.length)
				typed[i] = bodyTyper.coerceArgumentId(typed[i], semanticExpected[i], constructorName, i + 1);
			bodyTyper.recordBorrowedArgumentsId(typed, semanticExpected,
				ArgumentFlags.ofArguments(constructor.arguments));
		}
		if (declaration.isExtern != true)
			ConversionResolver.recordTypeParameterInstantiations(session, typeName, parameters, substitutions);
		var typeArguments = [for (parameter in parameters) CallArguments.requiredMapValue(substitutions, parameter)],
			valueType = CompilerTypes.instance(NominalKind.Class, DeclarationId.of(typeName), typeArguments),
			representationArguments = session.representation.adaptConstructorArgumentsId(b, valueType, typeName,
				constructor, typed);
		var argsStart = pushArgIds(b, representationArguments);
		return b.emitNewIds(typeName, hasRuntimeCtor, argsStart, representationArguments.length, valueType, span);
	}

	/** Columnar version of `typeConstruction`: emits directly onto `bodyTyper.activeBuilder`. */
	public function typeConstructionId(typeName:String, typeArguments:Array<AstType>, arguments:AstExprList,
			span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>, hasExplicitTypeArguments:Bool):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var alias = session.declarations.aliases.get(typeName);
		if (alias != null) {
			if (compiler.types.DeclarationIndex.isPlaceholderAliasDecl(alias)) {
				for (index in 0...arguments.length)
					bodyTyper.typeArgumentId(arguments, index, scope, TDynamic);
				return b.emitNullLiteral(TDynamic, span);
			}
			return typeAliasConstructionId(alias, typeArguments, arguments, span, scope, expectedType,
				hasExplicitTypeArguments);
		}
		MemberAccess.method(session, typeName, "new", span);
		if (session.declarations.abstracts.exists(typeName))
			return typeAbstractConstructionId(typeName, typeArguments, arguments, span, scope, expectedType);
		if (session.hasClass(typeName) && session.classDecls.required(typeName).isAbstract == true)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
				'Class "$typeName" is abstract: construct one of its subclasses', span);
		if (hasExplicitTypeArguments) {
			var classDecl = session.classDecls.get(typeName);
			if (classDecl == null && session.hasInterface(typeName))
				fail(DiagnosticCode.CALL_FORM, 'Cannot construct interface "$typeName"', span);
			if (classDecl == null)
				throw new CompileError(Diagnostic.unresolved(DiagnosticCode.DECLARATION_OR_MODIFIER,
					UnresolvedNameKind.WantedClass, typeName, span));
			var valueType = session.representation.semanticType(AppliedType(typeName, typeArguments), span,
				session.currentContext.typeSubstitutions),
				substitutions = session.representation.nominalSubstitutions(valueType),
				constructorName = typeName + ".new",
				constructor = session.signatureOf(constructorName),
				hasRuntimeCtor = hasRuntimeConstructor(constructor != null, classDecl);
			if (classDecl.isExtern != true)
				ConversionResolver.recordTypeParameterInstantiations(session, typeName, classDecl.typeParameters,
					substitutions);
			new AnonymousTypeRegistry(session).register(valueType);
			if (constructor == null) {
				if (classDecl.isStruct != true)
					fail(DiagnosticCode.CALL_FORM, 'Class "$typeName" does not have a constructor', span);
				if (arguments.length != 0)
					fail(DiagnosticCode.CALL_FORM,
						'Constructor "$typeName" expects 0 arguments, got ${arguments.length}',
						span);
			}
			var semanticArguments:Array<TypedExprId> = constructor == null ? []
				: calls.callArguments.typeDeclaredCallArgumentsId(arguments, constructor, scope, constructorName, span,
					substitutions),
				typed = session.representation.adaptConstructorArgumentsId(b, valueType, typeName, constructor,
					semanticArguments);
			var argsStart = pushArgIds(b, typed);
			return b.emitNewIds(typeName, hasRuntimeCtor, argsStart, typed.length, valueType, span);
		}
		var classDecl = session.classDecls.get(typeName);
		if (classDecl == null && session.hasInterface(typeName))
			fail(DiagnosticCode.CALL_FORM, 'Cannot construct interface "$typeName"', span);
		if (classDecl == null && !PlatformAbi.isType(typeName))
			throw new CompileError(Diagnostic.unresolved(DiagnosticCode.DECLARATION_OR_MODIFIER,
				UnresolvedNameKind.WantedClass, typeName, span));
		if (classDecl != null && classDecl.typeParameters.length > 0)
			return typeInferredClassConstructionId(typeName, arguments, span, scope, expectedType);
		var constructorName = typeName + ".new",
			constructor = session.signatureOf(constructorName),
			hasConstructor = constructor != null,
			hasRuntimeCtor = hasRuntimeConstructor(hasConstructor, classDecl);
		var expected = hasConstructor ? null : PlatformAbi.constructorArguments(typeName),
			resolvedExpected:Array<CompilerType> = [];
		if (expected != null)
			resolvedExpected = expected;
		if (!hasConstructor && expected == null && (classDecl == null || classDecl.isStruct != true))
			fail(DiagnosticCode.CALL_FORM, 'Class "$typeName" does not have a constructor', span);
		if (!hasConstructor && arguments.length != resolvedExpected.length)
			fail(DiagnosticCode.CALL_FORM,
				'Constructor "$typeName" expects ${resolvedExpected.length} arguments, got ${arguments.length}', span);
		var typed = constructor != null ? calls.callArguments.typeDeclaredCallArgumentsId(arguments,
			constructor, scope,
			constructorName, span) : calls.callArguments.typeCallArgumentsId(arguments, resolvedExpected, scope,
			constructorName, span),
			nativeConstructor = PlatformAbi.constructorNative(typeName),
			valueType = PlatformAbi.valueType(typeName);
		var argsStart = pushArgIds(b, typed);
		return nativeConstructor == null
			? b.emitNewIds(typeName, hasRuntimeCtor, argsStart, typed.length, valueType, span)
			: b.emitCallIds(nativeConstructor, argsStart, typed.length, valueType, span);
	}

	function typeAliasConstructionId(alias:compiler.syntax.Ast.AstTypeAlias, typeArguments:Array<AstType>,
			arguments:AstExprList, span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>,
			hasExplicitTypeArguments:Bool):TypedExprId {
		var target = alias.type, inferred = !hasExplicitTypeArguments && alias.typeParameters.length > 0;
		if (hasExplicitTypeArguments) {
			session.declarations.resolve(AppliedType(alias.name, typeArguments), span,
				session.currentContext.typeSubstitutions);
			target = compiler.semantic.ImplicitConstructors.substitute(target, [
				for (index in 0...typeArguments.length)
					alias.typeParameters[index] => typeArguments[index]
			]);
		}
		return switch target {
			case NamedType(name): typeConstructionId(name, [], arguments, span, scope, expectedType, false);
			case AppliedType(name, targetArguments) if (inferred):
				if (!isDirectParameterForwarding(alias.typeParameters, targetArguments))
					fail(DiagnosticCode.TYPE_CONSTRAINT,
						'Cannot infer type parameters for typedef "${alias.name}"; specify them explicitly', span);
				typeConstructionId(name, [], arguments, span, scope, expectedType, false);
			case AppliedType(name, targetArguments): typeConstructionId(name, targetArguments, arguments, span, scope,
				expectedType, true);
			default:
				throw new CompileError(new Diagnostic(DiagnosticCode.CALL_FORM,
					'Type "${alias.name}" cannot be constructed', span));
		};
	}

	function typeAbstractConstructionId(name:String, typeArguments:Array<AstType>, arguments:AstExprList,
			span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var decl = session.declarations.abstracts.required(name),
			constructorName = name + ".new",
			constructor = session.signatureOf(constructorName);
		if (constructor == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
				'Abstract "$name" has no constructor', span));
		var inferred = typeArguments.length == 0
			&& decl.typeParameters.length > 0 ? inferAbstractConstructionId(decl, constructor, arguments, span, scope,
			expectedType) : null,
			valueType = inferred != null ? inferred.type : typeArguments.length == 0
				? session.representation.semanticType(NamedType(name),
				span, session.currentContext.typeSubstitutions)
				: session.representation.semanticType(AppliedType(name, typeArguments), span,
				session.currentContext.typeSubstitutions);
		if (decl.isExtern == true) {
			var typed = calls.callArguments.typeDeclaredCallArgumentsId(arguments, constructor, scope, constructorName,
				span);
			var argsStart = pushArgIds(b, typed);
			return b.emitCallIds(constructorName, argsStart, typed.length, valueType, span);
		}
		var substitutions = switch valueType {
			case TAbstract(_, appliedArguments, _):
				session.representation.typeParameterSubstitutions(decl.typeParameters, appliedArguments);
			default: new Map<String, CompilerType>();
		}, representation = session.representation.abstractUnderlying(valueType);
		var normalized = AbstractConstructorNormalizer.normalize(constructor, decl.underlying),
			table = session.types;
		if (table != null)
			table.alias(normalized, constructor);
		var typedArguments = inferred != null ? inferred.arguments : [
			for (index in 0...arguments.length)
				bodyTyper.typeArgumentId(arguments, index, scope)
		],
			constructed:TypedExpression;
		try {
			constructed = genericInstantiation.specialize(constructorName, normalized,
				[for (id in typedArguments) b.decodeExpr(id)], span, scope,
				name, true, substitutions);
		} catch (error:CompileError) {
			throw AbstractConstructorNormalizer.constructorError(error, constructorName);
		}
		var constructedId = b.encodeExpr(constructed);
		return session.representation.boundaryCastId(b, bodyTyper.coerceId(constructedId, representation,
			'abstract constructor "$constructorName"', DiagnosticCode.TYPE_CONSTRAINT), valueType);
	}

	function inferAbstractConstructionId(decl:compiler.syntax.Ast.AstAbstract, constructor:AstFunction,
			arguments:AstExprList, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):{
				type:CompilerType,
				arguments:Array<TypedExprId>
			} {
		var b = bodyTyper.activeBuilder;
		var parameters = decl.typeParameters, substitutions:Map<String, CompilerType> = [];
		var typed:Array<TypedExprId> = [];
		for (index in 0...arguments.length) {
			var declared = index < constructor.arguments.length ? constructor.arguments[index] : null,
				expectedArgument = declared != null
					&& CallArguments.allTypeParametersBound(parameters, substitutions)
					? genericInstantiation.expectedArgumentType(constructor,
					index, declared, substitutions) : null,
				argumentId = bodyTyper.typeArgumentId(arguments, index, scope, expectedArgument);
			if (declared != null)
				genericInstantiation.inferArgumentTypeParameters(constructor, index, declared,
					b.exprTypeAt(argumentId), parameters, substitutions, b.exprSpanAt(argumentId));
			typed.push(argumentId);
		}
		switch expectedType {
			case TAbstract(expectedName, values, _),
				TNullable(TAbstract(expectedName, values, _)) if (expectedName.name == decl.name):
				for (index in 0...parameters.length)
					if (index < values.length) {
						var inferred = substitutions.get(parameters[index]);
						if (inferred == null || CallArguments.isUninferredParameter(parameters[index], substitutions))
							substitutions.set(parameters[index], values[index]);
						else if (Monomorphs.follow(inferred).match(TMonomorph(_))) {
							// An argument that left it open (`[]`) takes it, as a type variable unifies.
							Monomorphs.unify(inferred, values[index]);
							substitutions.set(parameters[index], Monomorphs.resolve(inferred));
						}
					}
			default:
		}
		for (parameter in parameters)
			if (!substitutions.exists(parameter))
				fail(DiagnosticCode.TYPE_CONSTRAINT,
					'Cannot infer generic type parameter "$parameter" for constructor "${decl.name}"', span);
		genericInstantiation.settleNullArguments(substitutions);
		validateTypeParameterConstraints(decl.name, decl.typeConstraints, substitutions, span);
		return {
			type: TAbstract(DeclarationId.of(decl.name),
				[for (parameter in parameters) CallArguments.requiredMapValue(substitutions, parameter)],
				session.representation.semanticType(decl.underlying, decl.span, substitutions)),
			arguments: typed
		};
	}

	function validateTypeParameterConstraints(name:String, constraints:Null<Array<AstTypeConstraint>>,
			substitutions:Map<String, CompilerType>,
			span:SourceSpan):Void {
		if (constraints == null)
			return;
		for (constraint in constraints) {
			var actual = CallArguments.requiredMapValue(substitutions, constraint.parameter),
				expected = session.declarations.resolve(constraint.type, constraint.span, substitutions);
			if ((switch (actual) {
				case TDynamic: true;
				default: false;
			}))
				fail(DiagnosticCode.TYPE_CONSTRAINT,
				'Cannot construct "$name" with Dynamic for constrained type parameter "${constraint.parameter}"; its conformance must be known',
				span);
			if (!session.relations.satisfiesConstraint(actual, expected)) {
				var detail = session.relations.constraintFailure(actual, expected);
				fail(session.relations.recursiveCapabilityFailure(actual, expected)
					? DiagnosticCode.CONFORMANCE : DiagnosticCode.TYPE_CONSTRAINT,
					'Type argument for "${constraint.parameter}" on "$name" does not satisfy constraint "${SemanticSignature.type(expected)}"'
					+ (detail == null ? "" : ': $detail'),
					span);
			}
		}
	}

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
