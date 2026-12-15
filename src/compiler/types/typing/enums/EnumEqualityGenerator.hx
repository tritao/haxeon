package compiler.types.typing.enums;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Provides;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Source.SourceSpan;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.analysis.Scope;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.DeclaredConformance;
import compiler.types.typing.HelperNames;
import compiler.types.typing.HelperRequests.EqualityRequest;
import compiler.types.typing.HelperRequests.HelperRequest;
import compiler.types.typing.HelperRequests;
import compiler.types.typing.TypingSession;
import compiler.types.typing.calls.VoidArguments;
import compiler.types.typing.generators.ValueEqualityGenerator;

/**
 * Generates declared enum equality and the separate structural Type.enumEq operation, and, beside the latter, what reads and
 * makes values of an enum known only at run time: the reader of a value's arguments that `Type.enumParameters` calls, and the
 * creator `Type.createEnumIndex` and `Type.allEnums` call on an enum held as a value (`Enum<T>`).
 */
@:nullSafety(Strict)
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
	public static function request(session:TypingSession, type:CompilerType, span:SourceSpan):CompilerType {
		type = session.helperType(type);
		requestNamed(session, session.helperNames.named(EQUALS_PREFIX, type), type, span);
		return type;
	}

	/**
	 * Requests the structural comparison of values of `type` and, of an enum with arguments, the reader of its values' arguments
	 * (one without has `[]` for every value, which `runtime.EnumOf` gives with no helper): what the
	 * operations on a value known only at run time to be of the enum call (`IrEnumDynamicDispatch`, `runtime.EnumOf`). The
	 * code asking for them is what puts the enum's values in `Dynamic`, so a warm build asks again exactly when it should; one
	 * no such operation reaches is dropped from the program.
	 */
	public static function requestReflective(session:TypingSession, type:CompilerType, span:SourceSpan):CompilerType {
		type = session.helperType(type);
		// Asked for with the comparison: each build's program-wide requests repeat it.
		if (requestNamed(session, session.helperNames.named(REFLECTIVE_PREFIX, type), type, span)
			&& hasArguments(session, type))
			requestNamed(session, session.helperNames.named(PARAMETERS_PREFIX, type), type, span);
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
		var names = [for (name in session.enumDecls.readAll().keys()) name];
		names.sort(Reflect.compare);
		for (name in names) {
			var type = creatorType(name, session.enumDecls.get(name).typeParameters.length);
			requestNamed(session, session.helperNames.named(CREATE_PREFIX, type), type, span);
		}
	}

	/**
	 * Requests the helper comparing values of `type` and returns its name, for a call of it: once the type variables `type`
	 * mentions are filled (`TypingSession.representedName`), so the helper is the one for the type the values end with.
	 */
	public static function requestName(session:TypingSession, type:CompilerType, span:SourceSpan):String
		return session.representedName(type,
			known -> session.helperNames.named(EQUALS_PREFIX, request(session, known, span)));

	/** `requestName` for the structural comparison `Type.enumEq` makes. */
	public static function requestReflectiveName(session:TypingSession, type:CompilerType, span:SourceSpan):String
		return session.representedName(type,
			known -> session.helperNames.named(REFLECTIVE_PREFIX, requestReflective(session, known, span)));

	/** Requests helper `name`; returns whether this unit had not asked for it yet (`TypingSession.requestHelper`). */
	static function requestNamed(session:TypingSession, name:String, type:CompilerType, span:SourceSpan):Bool
		return session.requestHelper(EnumEqualityHelper(name, {type: type, span: span}));

	public static function generate(session:TypingSession, typer:BodyTyper):Array<TypedFunction> {
		var generated:Map<String, TypedFunction> = [];
		var builder = new TypedBodyBuilder();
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
				var kept = session.keptHelper(name, session.helperSpan(request.type, request.span)),
					parameters = StringTools.startsWith(name, PARAMETERS_PREFIX),
					creator = StringTools.startsWith(name, CREATE_PREFIX),
					reflective = StringTools.startsWith(name, REFLECTIVE_PREFIX);
				if (kept != null && (parameters || creator || reflective
					|| EnumConformanceMethods.method(session, request.type, "equals") == null)) {
					generated.set(name, kept);
					continue;
				}
				var context = session.enterHelperBody(name, request.type, "$enum-equality");
				try {
					generated.set(name,
						parameters ? parametersFunction(session, typer, request) : creator ? creatorFunction(session,
						typer, request, builder) : equalityFunction(session, request, reflective, builder));
					session.leaveBody(context);
				} catch (error:haxe.Exception) {
					builder.abort();
					session.leaveBody(context);
					throw error;
				}
			}
		}
		builder.release();
		var names = [for (name in generated.keys()) name];
		names.sort(Reflect.compare);
		return [for (name in names) generated.get(name) ?? throw new InternalError('Missing generated enum helper "$name"')];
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
			b = typer.pushBuilder(),
			compactBody:Null<TypedBody> = null;
		try {
			var valueId = b.emitLocal(valueLocal, type, span),
				rootMark = b.markStmts();
			b.pushStmt(b.emitReturnId(EnumReflection.parametersId(session, typer, valueId, type, new Scope(), span),
				span));
			var rootCount = b.stmtStack.length - rootMark,
				rootStart = b.commitStmts(rootMark);
			compactBody = typer.finishBuilder(rootStart, rootCount);
		} catch (error:haxe.Exception) {
			typer.abortBuilder();
			throw error;
		}
		var statements:Array<TypedStatement> = [];
		if (session.keepsCheckedBodies && compactBody != null) {
			statements = compactBody.decode();
			compactBody.release();
			compactBody = null;
		}
		return {
			name: session.helperNames.named(PARAMETERS_PREFIX, type),
			role: ProviderFunction(type, ReflectParameters),
			origin: HelperRequests.subjectOrigin(req.type),
			originKind: Helper,
			typeArguments: null,
			owner: null,
			isStatic: true,
			isConstructor: false,
			arguments: [{local: valueLocal, type: type}],
			result: result,
			statements: statements,
			body: compactBody,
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
	static function creatorFunction(session:TypingSession, typer:BodyTyper, req:EqualityRequest,
			b:TypedBodyBuilder):TypedFunction {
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
		b.begin();
		var valueId = typer.withBuilder(b,
			() -> typer.coerceId(typer.typeExpressionId(EnumCreation.creator(session, declaration, index, given, span),
				scope, TDynamic), TDynamic, "created enum value", DiagnosticCode.ASSIGNMENT_OR_BINDING));
		var rootMark = b.markStmts();
		b.pushStmt(b.emitReturnId(valueId, span));
		var rootCount = b.stmtStack.length - rootMark,
			rootStart = b.commitStmts(rootMark),
			finished = b.finishForSession(rootStart, rootCount, session.keepsCheckedBodies);
		return {
			name: session.helperNames.named(CREATE_PREFIX, type),
			role: ProviderFunction(type, ReflectCreate),
			origin: HelperRequests.subjectOrigin(req.type),
			originKind: Helper,
			typeArguments: null,
			owner: null,
			isStatic: true,
			isConstructor: false,
			arguments: [{local: indexBinding.local, type: TInt}, {local: givenBinding.local, type: givenType}],
			result: TDynamic,
			statements: finished.statements,
			body: finished.body,
			cells: [],
			cellCaptures: [],
			span: span
		};
	}

	static function equalityFunction(session:TypingSession, req:EqualityRequest, reflective:Bool,
			b:TypedBodyBuilder):TypedFunction {
		var leftLocal = new TypedLocal("left");
		var rightLocal = new TypedLocal("right");
		var type = req.type,
			span = session.helperSpan(type, req.span);
		b.begin();
		var leftId = b.emitLocal(leftLocal, type, span),
			rightId = b.emitLocal(rightLocal, type, span),
			rootMark = b.markStmts();
		switch type {
			case TNullable(element) if (enumType(element)):
				var nil = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), type, span),
					leftAbsent = b.emitBinary(KEqual, leftId, nil, TBool, span),
					rightAbsent = b.emitBinary(KEqual, rightId, nil, TBool, span),
					leftValue = b.emitCastId(leftId, element, span),
					rightValue = b.emitCastId(rightId, element, span);
				if (reflective)
					requestReflective(session, element, span);
				else
					request(session, element, span);
				b.pushStmt(b.emitIfSingle(leftAbsent, b.emitReturnId(rightAbsent, span), span));
				b.pushStmt(b.emitIfSingle(rightAbsent, b.emitReturnId(b.emitBoolLiteral(false, TBool, span), span),
					span));
				b.pushStmt(b.emitReturnId(call(b, session, element, leftValue, rightValue, span, reflective), span));
			case TInstance(NominalKind.Enum, name, _):
				var declaration = session.enumDecls.getById(name.symbol);
				if (declaration == null)
					BodyTyper.fail(DiagnosticCode.CONFORMANCE, 'Type.enumEq cannot resolve enum "$name"', span);
				var custom = reflective ? null : EnumConformanceMethods.method(session, type, "equals");
				if (custom != null) {
					// The enum's own method is a shared helper of its own, asked for as any code calling it asks.
					EnumConformanceMethods.request(session, type, "equals", span);
					b.pushStmt(b.emitReturnId(b.emitCall2(EnumConformanceMethods.name(type, "equals"), leftId, rightId,
						TBool, span), span));
				} else if (!Lambda.exists(declaration.cases, constructor -> constructor.params.length != 0)) {
					// A nominal tag has no payload to inspect. Keep this constant-size even when
					// a Dynamic/reflection adapter needs a callable equality implementation.
					b.pushStmt(b.emitReturnId(b.emitBinary(KEqual, leftId, rightId, TBool, span), span));
				} else {
					var leftIndex = b.emitEnumIndexId(leftId, span),
						rightIndex = b.emitEnumIndexId(rightId, span);
					b.pushStmt(b.emitIfSingle(b.emitUnary(KNot,
						b.emitBinary(KEqual, leftIndex, rightIndex, TBool, span), TBool, span),
						b.emitReturnId(b.emitBoolLiteral(false, TBool, span), span), span));
					for (constructorIndex in 0...declaration.cases.length) {
						var constructor = declaration.cases[constructorIndex],
							bodyMark = b.markStmts();
						for (fieldIndex in 0...constructor.params.length) {
							var parameter = constructor.params[fieldIndex],
								fieldType = session.representation.enumParameterType(declaration.typeParameters,
									parameter, type);
							// A `Void` payload is the unit value: two of them are equal.
							if (VoidArguments.isVoid(fieldType))
								continue;
							var storageType = session.representation.enumStorageType(declaration.typeParameters,
								parameter, type),
								leftField = session.representation.boundaryCastId(b,
									b.emitEnumFieldId(leftId, constructorIndex, fieldIndex, storageType, span),
									fieldType),
								rightField = session.representation.boundaryCastId(b,
									b.emitEnumFieldId(rightId, constructorIndex, fieldIndex, storageType, span),
									fieldType),
								comparison = compareField(b, session, fieldType, leftField, rightField, span,
									reflective);
							b.pushStmt(b.emitIfSingle(b.emitUnary(KNot, comparison, TBool, span),
								b.emitReturnId(b.emitBoolLiteral(false, TBool, span), span), span));
						}
						b.pushStmt(b.emitReturnId(b.emitBoolLiteral(true, TBool, span), span));
						var bodyCount = b.stmtStack.length - bodyMark,
							bodyStart = b.commitStmts(bodyMark),
							selected = b.emitBinary(KEqual, leftIndex, b.emitIntLiteral(constructorIndex, TInt, span),
								TBool, span);
						b.pushStmt(b.emitIfId(selected, bodyStart, bodyCount, 0, 0, span));
					}
					b.pushStmt(b.emitReturnId(b.emitBoolLiteral(false, TBool, span), span));
				}
			default:
				BodyTyper.fail(DiagnosticCode.CONFORMANCE,
					'Type.enumEq requires an enum value, got "${compiler.semantic.SemanticSignature.display(type)}"',
					span);
		}
		var rootCount = b.stmtStack.length - rootMark,
			rootStart = b.commitStmts(rootMark),
			finished = b.finishForSession(rootStart, rootCount, session.keepsCheckedBodies);
		return {
			name: session.helperNames.named(reflective ? REFLECTIVE_PREFIX : EQUALS_PREFIX, type),
			role: ProviderFunction(type, reflective ? ReflectEquals : Equals),
			origin: HelperRequests.subjectOrigin(req.type),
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
			statements: finished.statements,
			body: finished.body,
			cells: [],
			cellCaptures: [],
			span: span
		};
	}

	static function compareField(b:TypedBodyBuilder, session:TypingSession, type:CompilerType, leftId:TypedExprId,
			rightId:TypedExprId, span:SourceSpan, reflective:Bool):TypedExprId {
		// The helper's own span (its enum's declaration), never the span of whichever code asked for it first: the helper is the
		// same whoever asks.
		if (enumType(type)) {
			if (reflective)
				requestReflective(session, type, span);
			else
				request(session, type, span);
			return call(b, session, type, leftId, rightId, span, reflective);
		}
		if (DeclaredConformance.usesEquality(session, type)) {
			ValueEqualityGenerator.request(session, type, span);
			var helper = session.helperNames.named(ValueEqualityGenerator.PREFIX, type);
			return b.emitCall2(helper, leftId, rightId, TBool, span);
		}
		return switch type {
			case TNullable(element) if (enumType(element)):
				if (reflective)
					requestReflective(session, element, span);
				else
					request(session, element, span);
				var nil = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), type, span),
					leftAbsent = b.emitBinary(KEqual, leftId, nil, TBool, span),
					rightAbsent = b.emitBinary(KEqual, rightId, nil, TBool, span),
					leftValue = b.emitCastId(leftId, element, span),
					rightValue = b.emitCastId(rightId, element, span),
					absentResult = b.emitBinary(KEqual, leftAbsent, rightAbsent, TBool, span),
					presentResult = call(b, session, element, leftValue, rightValue, span, reflective);
				b.emitConditional(leftAbsent, absentResult,
					b.emitConditional(rightAbsent, b.emitBoolLiteral(false, TBool, span), presentResult, TBool, span),
					TBool, span);
			case _: b.emitBinary(KEqual, leftId, rightId, TBool, span);
		};
	}

	static function enumType(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Enum, _, _): true;
			default: false;
		};

	static function call(b:TypedBodyBuilder, session:TypingSession, type:CompilerType, leftId:TypedExprId,
			rightId:TypedExprId, span:SourceSpan, reflective:Bool):TypedExprId {
		var helper = session.helperNames.named(reflective ? REFLECTIVE_PREFIX : EQUALS_PREFIX, type);
		return b.emitCall2(helper, leftId, rightId, TBool, span);
	}
}
