package compiler.types.typing.enums;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Provides;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Source.SourceSpan;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.analysis.Scope;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.DeclaredConformance;
import compiler.types.typing.HelperNames;
import compiler.types.typing.HelperRequests.EqualityRequest;
import compiler.types.typing.HelperRequests.HelperRequest;
import compiler.types.typing.TypingSession;
import compiler.types.typing.calls.VoidArguments;
import compiler.types.typing.generators.ValueEqualityGenerator;

/**
 * Generates declared enum equality and the separate structural Type.enumEq operation, and, beside the latter, what reads and
 * makes values of an enum known only at run time: the reader of a value's arguments that `Type.enumParameters` calls, and the
 * creator `Type.createEnumIndex` and `Type.allEnums` call on an enum held as a value (`Enum<T>`).
 */
class EnumEqualityGenerator {
	public static inline final EQUALS_PREFIX = "$enum-equals:";
	public static inline final REFLECTIVE_PREFIX = "$enum-reflect-equals:";
	public static inline final PARAMETERS_PREFIX = "$enum-parameters:";
	public static inline final CREATE_PREFIX = "$enum-create:";

	/** Both generated operations keep a semantic value signature when eligible enums become inline values. */
	public static function equalsName(type:CompilerType):String
		return HelperNames.nameOf(EQUALS_PREFIX, type);

	public static function reflectiveName(type:CompilerType):String
		return HelperNames.nameOf(REFLECTIVE_PREFIX, type);

	/** Requests the helper comparing values of `type`, and returns the type it is keyed by (see `ValueEqualityGenerator.request`). */
	public static function request(session:TypingSession, type:CompilerType, origin:String,
			span:SourceSpan):CompilerType {
		type = session.helperType(type);
		requestNamed(session, session.helperNames.named(EQUALS_PREFIX, type), type, origin, span);
		return type;
	}

	/**
	 * Requests the structural comparison of values of `type` and, of an enum with arguments, the reader of its values' arguments
	 * (one without has `[]` for every value, which `runtime.EnumOf` gives with no helper): what the
	 * operations on a value known only at run time to be of the enum call (`IrEnumDynamicDispatch`, `runtime.EnumOf`). The
	 * code asking for them is what puts the enum's values in `Dynamic`, so a warm build asks again exactly when it should; one
	 * no such operation reaches is dropped from the program.
	 */
	public static function requestReflective(session:TypingSession, type:CompilerType, origin:String,
			span:SourceSpan):CompilerType {
		type = session.helperType(type);
		// Asked for with the comparison, by the code that first asks for that: each build's program-wide requests repeat it.
		if (requestNamed(session, session.helperNames.named(REFLECTIVE_PREFIX, type), type, origin, span)
			&& hasArguments(session, type))
			requestNamed(session, session.helperNames.named(PARAMETERS_PREFIX, type), type, origin, span);
		return type;
	}

	/**
	 * The type the creator of the enum `declaration` is made for, and the IR finds it by (`creatorName`): the enum at `Dynamic`
	 * arguments, as one creator serves every `Enum<T>` of the declaration.
	 */
	public static function creatorType(declaration:String, arity:Int):CompilerType
		return TInstance(NominalKind.Enum, compiler.types.DeclarationIndex.DeclarationId.of(declaration),
			[for (_ in 0...arity) TDynamic]);

	/** The name of the creator made for `type` (`creatorType`). */
	public static function creatorName(type:CompilerType):String
		return HelperNames.nameOf(CREATE_PREFIX, type);

	/**
	 * Requests the creator of every enum of the program: what the native making a held enum's values
	 * (`EnumCreation.CREATE_NATIVE`) calls on the descriptor it is given. The code that calls the native asks for them, so a
	 * program that never makes a value of a held enum types none, however many enums it names as values or puts in `Dynamic`.
	 * Any enum the program has can be the one held, and only the program's descriptors tell which are (`IrTypeDescriptors`), so
	 * it asks for them all and reads the program's enums as a whole: a warm build types the caller again, and asks again, once
	 * one is added or removed, and the dispatch the IR makes calls only the creators of the enums with a descriptor.
	 */
	public static function requestCreators(session:TypingSession, span:SourceSpan):Void {
		var origin = session.currentContext.name,
			names = [for (name in session.enumDecls.readAll().keys()) name];
		names.sort(Reflect.compare);
		for (name in names) {
			var type = creatorType(name, session.enumDecls.get(name).typeParameters.length);
			requestNamed(session, session.helperNames.named(CREATE_PREFIX, type), type, origin, span);
		}
	}

	/**
	 * Requests the helper comparing values of `type` and returns its name, for a call of it: once the type variables `type`
	 * mentions are filled (`MonomorphFrames.knownName`), so the helper is the one for the type the values end with.
	 */
	public static function requestName(session:TypingSession, type:CompilerType, origin:String, span:SourceSpan):String
		return session.monomorphs.knownName(type,
			known -> session.helperNames.named(EQUALS_PREFIX, request(session, known, origin, span)));

	/** `requestName` for the structural comparison `Type.enumEq` makes. */
	public static function requestReflectiveName(session:TypingSession, type:CompilerType, origin:String,
			span:SourceSpan):String
		return session.monomorphs.knownName(type,
			known -> session.helperNames.named(REFLECTIVE_PREFIX, requestReflective(session, known, origin, span)));

	/** Requests helper `name`; returns whether this unit had not asked for it yet (`TypingSession.requestHelper`). */
	static function requestNamed(session:TypingSession, name:String, type:CompilerType, origin:String,
			span:SourceSpan):Bool
		return session.requestHelper(EnumEqualityHelper(name, {type: type, origin: origin, span: span}));

	public static function generate(session:TypingSession, typer:BodyTyper):Array<TypedFunction> {
		var generated:Map<String, TypedFunction> = [];
		while (true) {
			var pending = [
				for (name in session.programOutput.requests.byKind().enumEqualities.keys())
					if (!generated.exists(name)) name
			];
			if (pending.length == 0)
				break;
			pending.sort(Reflect.compare);
			for (name in pending) {
				var request = session.programOutput.requests.byKind().enumEqualities.get(name);
				if (request == null)
					throw new InternalError('Missing enum equality request "$name"');
				// Which helper it is reads from its name's prefix. One that calls the enum's own `equals` makes that method too,
				// which a kept helper would not.
				var kept = session.keptHelper(name, request.origin, session.helperSpan(request.type, request.span)),
					parameters = StringTools.startsWith(name, PARAMETERS_PREFIX),
					creator = StringTools.startsWith(name, CREATE_PREFIX),
					reflective = StringTools.startsWith(name, REFLECTIVE_PREFIX);
				if (kept != null && (parameters || creator || reflective
					|| EnumConformanceMethods.method(session, request.type, "equals") == null)) {
					generated.set(name, kept);
					continue;
				}
				var context = session.enterHelperBody(name, request.origin, "$enum-equality");
				try {
					var custom = reflective || parameters || creator ? null : EnumConformanceMethods.method(session,
						request.type, "equals");
					generated.set(name,
						parameters ? parametersFunction(session, typer, request) : creator ? creatorFunction(session,
						typer, request) : equalityFunction(session, request, reflective));
					if (custom != null) {
						var customName = EnumConformanceMethods.name(request.type, "equals");
						if (!generated.exists(customName))
							generated.set(customName,
								EnumConformanceMethods.typeMethod(session, typer, request.type, custom, name));
					}
					session.leaveBody(context);
				} catch (error:haxe.Exception) {
					session.leaveBody(context);
					throw error;
				}
			}
		}
		var names = [for (name in generated.keys()) name];
		names.sort(Reflect.compare);
		return [for (name in names) generated.get(name)];
	}

	/** Whether a case of the enum `type` has an argument. */
	static function hasArguments(session:TypingSession, type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Enum, name, _):
				var declaration = session.enumDecls.getById(name.symbol);
				declaration != null && Lambda.exists(declaration.cases, constructor -> constructor.params.length != 0);
			default: false;
		};

	/** `Type.enumParameters` of a value of the enum `req.type`, as the call reads it where the enum is known (`EnumReflection`). */
	static function parametersFunction(session:TypingSession, typer:BodyTyper, req:EqualityRequest):TypedFunction {
		var valueLocal = new TypedLocal("value");
		var type = req.type,
			span = session.helperSpan(type, req.span),
			result = TArray(TDynamic),
			value = new TypedExpression(TLocal(valueLocal), type, span);
		return {
			name: session.helperNames.named(PARAMETERS_PREFIX, type),
			role: ProviderFunction(type, ReflectParameters),
			origin: req.origin,
			originKind: Helper,
			typeArguments: null,
			owner: null,
			isStatic: true,
			isConstructor: false,
			arguments: [{local: valueLocal, type: type}],
			result: result,
			statements: [TReturn(EnumReflection.parameters(session, typer, value, new Scope(), span), span)],
			cells: [],
			cellCaptures: [],
			span: span
		};
	}

	/**
	 * The creator of the enum `req.type` (`creatorType`): `(index, arguments)` to the case `index` made with `arguments`, as
	 * `Type.createEnumIndex` makes it on the enum named, as `Dynamic`; null for a case with arguments given none
	 * (`EnumCreation.creator`).
	 */
	static function creatorFunction(session:TypingSession, typer:BodyTyper, req:EqualityRequest):TypedFunction {
		var type = req.type,
			span = session.helperSpan(type, req.span),
			declaration = switch type {
				case TInstance(NominalKind.Enum, name, _): name.name;
				default: throw new InternalError("An enum creator of a type that is no enum");
			},
				scope = new Scope(),
				index = session.temporary("$enum-create:index"),
				given = session.temporary("$enum-create:arguments"),
				givenType = TNullable(TArray(TDynamic)),
				indexBinding = scope.define(index.name, TInt, span, true, null, false, null, index),
				givenBinding = scope.define(given.name, givenType, span, true, null, false, null, given);
		// Its syntax is the typer's own, which reads no source local: its names are the enum's.
		session.currentContext.resolution = compiler.types.analysis.BodyResolution.empty();
		var value = typer.coerce(typer.typeExpression(EnumCreation.creator(session, declaration, index, given, span),
			scope, TDynamic), TDynamic, "created enum value", DiagnosticCode.ASSIGNMENT_OR_BINDING);
		return {
			name: session.helperNames.named(CREATE_PREFIX, type),
			role: ProviderFunction(type, ReflectCreate),
			origin: req.origin,
			originKind: Helper,
			typeArguments: null,
			owner: null,
			isStatic: true,
			isConstructor: false,
			arguments: [{local: indexBinding.local, type: TInt}, {local: givenBinding.local, type: givenType}],
			result: TDynamic,
			statements: [TReturn(value, span)],
			cells: [],
			cellCaptures: [],
			span: span
		};
	}

	static function equalityFunction(session:TypingSession, req:EqualityRequest, reflective:Bool):TypedFunction {
		var leftLocal = new TypedLocal("left");
		var rightLocal = new TypedLocal("right");
		var type = req.type,
			span = session.helperSpan(type, req.span),
			left = new TypedExpression(TLocal(leftLocal), type, span),
			right = new TypedExpression(TLocal(rightLocal), type, span),
			statements:Array<TypedStatement> = [];
		switch type {
			case TNullable(element) if (enumType(element)):
				var nil = new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)), type,
					span),
					leftAbsent = new TypedExpression(TEqual(left, nil), TBool, span),
					rightAbsent = new TypedExpression(TEqual(right, nil), TBool, span),
					leftValue = new TypedExpression(TCast(left), element, span),
					rightValue = new TypedExpression(TCast(right), element, span);
				if (reflective)
					requestReflective(session, element, req.origin, span);
				else
					request(session, element, req.origin, span);
				statements.push(TIf(leftAbsent, [TReturn(rightAbsent, span)], [], span));
				statements.push(TIf(rightAbsent, [TReturn(new TypedExpression(TBoolLiteral(false), TBool, span), span)],
					[], span));
				statements.push(TReturn(call(session, element, leftValue, rightValue, span, reflective), span));
			case TInstance(NominalKind.Enum, name, _):
				var declaration = session.enumDecls.getById(name.symbol);
				if (declaration == null)
					BodyTyper.fail(DiagnosticCode.CONFORMANCE, 'Type.enumEq cannot resolve enum "$name"', span);
				var custom = reflective ? null : EnumConformanceMethods.method(session, type, "equals");
				if (custom != null) {
					statements.push(TReturn(new TypedExpression(TCall(EnumConformanceMethods.name(type, "equals"), [
						left,
						right
					]), TBool, span), span));
				} else if (!Lambda.exists(declaration.cases, constructor -> constructor.params.length != 0)) {
					// A nominal tag has no payload to inspect. Keep this constant-size even when
					// a Dynamic/reflection adapter needs a callable equality implementation.
					statements.push(TReturn(new TypedExpression(TEqual(left, right), TBool, span), span));
				} else {
					var leftIndex = new TypedExpression(TEnumIndex(left), TInt, span),
						rightIndex = new TypedExpression(TEnumIndex(right), TInt, span);
					statements.push(TIf(new TypedExpression(TNot(new TypedExpression(TEqual(leftIndex, rightIndex),
						TBool, span)), TBool, span),
						[TReturn(new TypedExpression(TBoolLiteral(false), TBool, span), span)], [], span));
					for (constructorIndex in 0...declaration.cases.length) {
						var constructor = declaration.cases[constructorIndex],
							body:Array<TypedStatement> = [];
						for (fieldIndex in 0...constructor.params.length) {
							var parameter = constructor.params[fieldIndex],
								fieldType = session.representation.enumParameterType(declaration.typeParameters,
									parameter, type);
							// A `Void` payload is the unit value: two of them are equal.
							if (VoidArguments.isVoid(fieldType))
								continue;
							var storageType = session.representation.enumStorageType(declaration.typeParameters,
								parameter, type),
								leftField = session.representation
									.boundaryCast(new TypedExpression(TEnumField(left, constructorIndex, fieldIndex),
									storageType, span), fieldType),
								rightField = session.representation
									.boundaryCast(new TypedExpression(TEnumField(right, constructorIndex, fieldIndex),
									storageType, span), fieldType),
								comparison = compareField(session, fieldType, leftField, rightField, req, reflective);
							body.push(TIf(new TypedExpression(TNot(comparison), TBool, span),
								[TReturn(new TypedExpression(TBoolLiteral(false), TBool, span), span)], [], span));
						}
						body.push(TReturn(new TypedExpression(TBoolLiteral(true), TBool, span), span));
						var selected = new TypedExpression(TEqual(leftIndex,
							new TypedExpression(TIntLiteral(constructorIndex), TInt, span)), TBool, span);
						statements.push(TIf(selected, body, [], span));
					}
					statements.push(TReturn(new TypedExpression(TBoolLiteral(false), TBool, span), span));
				}
			default:
				BodyTyper.fail(DiagnosticCode.CONFORMANCE,
					'Type.enumEq requires an enum value, got "${compiler.semantic.SemanticSignature.display(type)}"',
					span);
		}
		return {
			name: session.helperNames.named(reflective ? REFLECTIVE_PREFIX : EQUALS_PREFIX, type),
			role: ProviderFunction(type, reflective ? ReflectEquals : Equals),
			origin: req.origin,
			originKind: Helper,
			typeArguments: null,
			owner: null,
			isStatic: true,
			isConstructor: false,
			arguments: [
				{
					local: leftLocal,
					type: type
				},
				{local: rightLocal, type: type}
			],
			result: TBool,
			statements: statements,
			cells: [],
			cellCaptures: [],
			span: span
		};
	}

	static function compareField(session:TypingSession, type:CompilerType, left:TypedExpression, right:TypedExpression,
			requestInfo:EqualityRequest,
			reflective:Bool):TypedExpression {
		// The helper's own span (its enum's declaration), never the span of whichever code asked for it first: the helper is the
		// same whoever asks.
		var span = left.span;
		if (enumType(type)) {
			if (reflective)
				requestReflective(session, type, requestInfo.origin, span);
			else
				request(session, type, requestInfo.origin, span);
			return call(session, type, left, right, span, reflective);
		}
		if (DeclaredConformance.usesEquality(session, type)) {
			ValueEqualityGenerator.request(session, type, requestInfo.origin, span);
			var helper = session.helperNames.named(ValueEqualityGenerator.PREFIX, type);
			return new TypedExpression(TCall(helper, [left, right]), TBool, span);
		}
		return switch type {
			case TNullable(element) if (enumType(element)):
				if (reflective)
					requestReflective(session, element, requestInfo.origin, span);
				else
					request(session, element, requestInfo.origin, span);
				var nil = new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, left.span)), type,
					left.span),
					leftAbsent = new TypedExpression(TEqual(left, nil), TBool, left.span),
					rightAbsent = new TypedExpression(TEqual(right, nil), TBool, left.span),
					leftValue = new TypedExpression(TCast(left), element, left.span),
					rightValue = new TypedExpression(TCast(right), element, left.span),
					absentResult = new TypedExpression(TEqual(leftAbsent, rightAbsent), TBool, left.span),
					presentResult = call(session, element, leftValue, rightValue, left.span, reflective);
				new TypedExpression(TConditional(leftAbsent, absentResult,
					new TypedExpression(TConditional(rightAbsent,
					new TypedExpression(TBoolLiteral(false), TBool, left.span), presentResult), TBool,
					left.span)),
					TBool, left.span);
			case _: new TypedExpression(TEqual(left, right), TBool, left.span);
		};
	}

	static function enumType(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Enum, _, _): true;
			default: false;
		};

	static function call(session:TypingSession, type:CompilerType, left:TypedExpression, right:TypedExpression,
			span:SourceSpan, reflective:Bool):TypedExpression {
		var helper = session.helperNames.named(reflective ? REFLECTIVE_PREFIX : EQUALS_PREFIX, type);
		return new TypedExpression(TCall(helper, [left, right]), TBool, span);
	}
}
