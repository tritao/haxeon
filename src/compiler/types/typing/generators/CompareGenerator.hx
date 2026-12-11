package compiler.types.typing.generators;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.DiffIntrinsics;
import compiler.types.typing.HelperNames;
import compiler.types.typing.HelperRequests.EqualityRequest;
import compiler.types.typing.TypingSession;
import compiler.types.typing.calls.VoidArguments;
import compiler.types.typing.enums.EnumConformanceMethods;

/**
 * Emits the one order (`Comparable`) of each type a `Comparison.compare` reaches: a helper taking two values of the type and
 * answering negative, 0 or positive. A struct compares its fields in the order they are declared and an enum its cases in
 * the order they are declared, then their payloads; a type that writes `compare(other):Int` is ordered by it. A Float NaN
 * comes after every number and equals itself, so the order is total; `null` comes before every value.
 */
class CompareGenerator {
	public static inline final COMPARE_PREFIX = "$compare$value:";

	public static function compareName(type:CompilerType):String
		return HelperNames.nameOf(COMPARE_PREFIX, type);

	/** Requests the helper ordering values of `type`, and returns the type it is keyed by (see `HashGenerator.request`). */
	public static function request(session:TypingSession, type:CompilerType, origin:String,
			span:SourceSpan):CompilerType {
		type = session.helperType(type);
		var name = session.helperNames.named(COMPARE_PREFIX, type);
		session.requestHelper(CompareHelper(name, {type: type, origin: origin, span: span}));
		return type;
	}

	/**
	 * Requests the helper ordering values of `type` and returns its name, for a call of it: once the type variables `type`
	 * mentions are filled (`MonomorphFrames.knownName`), so the helper is the one for the type the values end with.
	 */
	public static function requestName(session:TypingSession, type:CompilerType, origin:String, span:SourceSpan):String
		return session.monomorphs.knownName(type,
			known -> session.helperNames.named(COMPARE_PREFIX, request(session, known, origin, span)));

	public static function generate(session:TypingSession, typer:BodyTyper):Array<TypedFunction> {
		var generated:Map<String, TypedFunction> = [];
		while (true) {
			var pending =
				[for (name in session.programOutput.requests.byKind().compares.keys()) if (!generated.exists(name))
				name];
			if (pending.length == 0)
				break;
			pending.sort(Reflect.compare);
			for (name in pending) {
				var requested = session.programOutput.requests.byKind().compares.get(name);
				if (requested == null)
					throw new InternalError('Missing compare-generation request "$name"');
				var kept = session.keptHelper(name, requested.origin,
					session.helperSpan(requested.type, requested.span));
				if (kept != null && EnumConformanceMethods.method(session, requested.type, "compare") == null) {
					generated.set(name, kept);
					continue;
				}
				var context = session.enterHelperBody(name, requested.origin, "$compare");
				try {
					generated.set(name, compareFunction(session, requested));
					var custom = EnumConformanceMethods.method(session, requested.type, "compare");
					if (custom != null) {
						var customName = EnumConformanceMethods.name(requested.type, "compare");
						if (!generated.exists(customName))
							generated.set(customName,
								EnumConformanceMethods.typeMethod(session, typer, requested.type, custom, name));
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

	static function compareFunction(session:TypingSession, req:EqualityRequest):TypedFunction {
		var leftLocal = new TypedLocal("left");
		var rightLocal = new TypedLocal("right");
		var type = req.type,
			span = session.helperSpan(type, req.span),
			left = new TypedExpression(TLocal(leftLocal), type, span),
			right = new TypedExpression(TLocal(rightLocal), type, span),
			statements:Array<TypedStatement> = [];
		inline function int(value:Int):TypedExpression
			return new TypedExpression(TIntLiteral(value), TInt, span);
		switch type {
			case TInt, TNativeScalar(_) if (!isFloating(type)):
				var a = new TypedExpression(TCast(left), TInt, span), b = new TypedExpression(TCast(right), TInt, span);
				statements = orderStatements(a, b, span);
			case TBool:
				statements = orderStatements(boolAsInt(left, span), boolAsInt(right, span), span);
			case TInt64:
				statements.push(TReturn(new TypedExpression(TCall(StdlibNames.INT64_COMPARE, [left, right]), TInt,
					span),
					span));
			case TFloat | TNativeScalar(_):
				var a = new TypedExpression(TCast(left), TFloat, span),
					b = new TypedExpression(TCast(right), TFloat, span),
					aNaN = new TypedExpression(TNot(new TypedExpression(TEqual(a, a), TBool, span)), TBool, span),
					bNaN = new TypedExpression(TNot(new TypedExpression(TEqual(b, b), TBool, span)), TBool, span);
				// NaN after every number and equal to itself: the order stays total.
				statements.push(TIf(aNaN, [
					TReturn(new TypedExpression(TConditional(bNaN, int(0), int(1)), TInt, span), span)
				], [], span));
				statements.push(TIf(bNaN, [TReturn(int(-1), span)], [], span));
				for (statement in orderStatements(a, b, span))
					statements.push(statement);
			case TString:
				statements = stringStatements(left, right, span);
			case TAbstract(_, _, representation):
				request(session, representation, req.origin, req.span);
				statements.push(TReturn(call(representation, new TypedExpression(TCast(left), representation, span),
					new TypedExpression(TCast(right), representation, span), span), span));
			case TNullable(element):
				var nil = new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)), type,
					span),
					leftAbsent = new TypedExpression(TEqual(left, nil), TBool, span),
					rightAbsent = new TypedExpression(TEqual(right, nil), TBool, span);
				request(session, element, req.origin, req.span);
				statements.push(TIf(leftAbsent, [
					TReturn(new TypedExpression(TConditional(rightAbsent, int(0), int(-1)), TInt, span), span)
				], [], span));
				statements.push(TIf(rightAbsent, [TReturn(int(1), span)], [], span));
				statements.push(TReturn(call(element, new TypedExpression(TCast(left), element, span),
					new TypedExpression(TCast(right), element, span), span), span));
			case TInstance(NominalKind.Enum, name, _):
				var declaration = session.enumDecls.getById(name.symbol);
				if (declaration == null)
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Cannot synthesize Comparable for "$name": declaration is unavailable', req.span);
				if (EnumConformanceMethods.method(session, type, "compare") != null) {
					statements.push(TReturn(new TypedExpression(TCall(EnumConformanceMethods.name(type, "compare"),
						[left, right]), TInt, span), span));
				} else {
					var leftIndex = new TypedExpression(TEnumIndex(left), TInt, span),
						rightIndex = new TypedExpression(TEnumIndex(right), TInt, span);
					statements.push(TIf(new TypedExpression(TNot(new TypedExpression(TEqual(leftIndex, rightIndex),
						TBool,
						span)), TBool, span), orderStatements(leftIndex, rightIndex, span), [], span));
					for (constructorIndex in 0...declaration.cases.length) {
						var constructor = declaration.cases[constructorIndex], body:Array<TypedStatement> = [];
						for (fieldIndex in 0...constructor.params.length) {
							var parameter = constructor.params[fieldIndex],
								fieldType = session.representation.enumParameterType(declaration.typeParameters,
									parameter,
									type);
							// A `Void` payload is the unit value: every two are equal.
							if (VoidArguments.isVoid(fieldType))
								continue;
							var storageType = session.representation.enumStorageType(declaration.typeParameters,
								parameter, type);
							function payload(value:TypedExpression):TypedExpression
								return session.representation.boundaryCast(new TypedExpression(TEnumField(value,
									constructorIndex, fieldIndex), storageType, span), fieldType);
							request(session, fieldType, req.origin, parameter.span);
							fieldStep(body, call(fieldType, payload(left), payload(right), span), span);
						}
						if (body.length == 0)
							continue;
						body.push(TReturn(int(0), span));
						statements.push(TIf(new TypedExpression(TEqual(leftIndex, int(constructorIndex)), TBool, span),
							body,
							[], span));
					}
					statements.push(TReturn(int(0), span));
				}
			case TInstance(NominalKind.Class, name, _) if (session.relations.isStruct(type)):
				var declaration = session.classDecls.getById(name.symbol);
				if (declaration == null)
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Cannot synthesize Comparable for "$name": declaration is unavailable', req.span);
				var custom = DiffIntrinsics.conformanceMethod(session, type, "compare");
				if (custom != null) {
					var receiver = new TypedExpression(TCast(left), custom.type, span);
					statements.push(TReturn(new TypedExpression(TMethodCall(receiver,
						custom.declaration.name + ".compare",
						[right]), TInt, span), span));
				} else {
					for (entry in DiffIntrinsics.conformanceFields(session, type)) {
						var field = entry.field,
							fieldType = entry.type,
							physical = session.representation.resolveField(type, field.name, field.span).physical;
						function fieldOf(value:TypedExpression):TypedExpression
							return session.representation.boundaryCast(new TypedExpression(TField(value, field.name),
								physical, span), fieldType);
						request(session, fieldType, req.origin, field.span);
						fieldStep(statements, call(fieldType, fieldOf(left), fieldOf(right), span), span);
					}
					statements.push(TReturn(int(0), span));
				}
			default:
				BodyTyper.fail(DiagnosticCode.CONFORMANCE,
					'Cannot synthesize Comparable for type "${compiler.semantic.SemanticSignature.display(type)}"',
					req.span);
		}
		return {
			name: compareName(type),
			role: ProviderFunction(type, Compare),
			origin: req.origin,
			originKind: Helper,
			typeArguments: null,
			owner: null,
			isStatic: true,
			isConstructor: false,
			arguments: [{local: leftLocal, type: type}, {local: rightLocal, type: type}],
			result: TInt,
			statements: statements,
			cells: [],
			cellCaptures: [],
			span: span
		};
	}

	static function isFloating(type:CompilerType):Bool
		return switch type {
			case TNativeScalar(name): name == "f32";
			default: false;
		};

	/** `-1`, `1` or `0` as `a` comes before, after or with `b`, for values `<` orders. */
	static function orderStatements(a:TypedExpression, b:TypedExpression, span:SourceSpan):Array<TypedStatement> {
		inline function int(value:Int):TypedExpression
			return new TypedExpression(TIntLiteral(value), TInt, span);
		return [
			TIf(new TypedExpression(TLess(a, b), TBool, span), [TReturn(int(-1), span)], [], span),
			TReturn(new TypedExpression(TConditional(new TypedExpression(TLess(b, a), TBool, span), int(1), int(0)),
				TInt,
				span), span)
		];
	}

	static function boolAsInt(value:TypedExpression, span:SourceSpan):TypedExpression
		return new TypedExpression(TConditional(value, new TypedExpression(TIntLiteral(1), TInt, span),
			new TypedExpression(TIntLiteral(0), TInt, span)), TInt, span);

	/** Compares one field: a difference is the answer, else the next field decides. */
	static function fieldStep(statements:Array<TypedStatement>, compared:TypedExpression, span:SourceSpan):Void {
		var held = new TypedLocal("$compare-field" + statements.length),
			local = new TypedExpression(TLocal(held), TInt, span);
		statements.push(TVar(held, compared, span));
		statements.push(TIf(new TypedExpression(TNot(new TypedExpression(TEqual(local,
			new TypedExpression(TIntLiteral(0), TInt, span)), TBool, span)), TBool, span), [TReturn(local, span)], [],
			span));
	}

	/** Strings by their code units, in order; a prefix comes first. */
	static function stringStatements(left:TypedExpression, right:TypedExpression,
			span:SourceSpan):Array<TypedStatement> {
		var indexLocal = new TypedLocal("$compare-index");
		var limitLocal = new TypedLocal("$compare-limit");
		inline function int(value:Int):TypedExpression
			return new TypedExpression(TIntLiteral(value), TInt, span);
		var leftLength = new TypedExpression(TStringLength(left), TInt, span),
			rightLength = new TypedExpression(TStringLength(right), TInt, span),
			index = new TypedExpression(TLocal(indexLocal), TInt, span),
			leftCode = new TypedExpression(TStringCharCodeAt(left, index), TInt, span),
			rightCode = new TypedExpression(TStringCharCodeAt(right, index), TInt, span),
			shorter = new TypedExpression(TConditional(new TypedExpression(TLess(leftLength, rightLength), TBool, span),
				leftLength, rightLength), TInt, span),
			limit = new TypedExpression(TLocal(limitLocal), TInt, span);
		var loop = [
			TIf(new TypedExpression(TNot(new TypedExpression(TEqual(leftCode, rightCode), TBool, span)), TBool, span),
				orderStatements(leftCode, rightCode, span), [], span),
			TAssign(indexLocal, new TypedExpression(TAdd(index, int(1)), TInt, span), span)
		];
		var statements:Array<TypedStatement> = [
			TVar(limitLocal, shorter, span),
			TVar(indexLocal, int(0), span),
			TWhile(new TypedExpression(TLess(index, limit), TBool, span), loop, span)
		];
		for (statement in orderStatements(leftLength, rightLength, span))
			statements.push(statement);
		return statements;
	}

	static function call(type:CompilerType, left:TypedExpression, right:TypedExpression,
			span:SourceSpan):TypedExpression
		return new TypedExpression(TCall(compareName(type), [left, right]), TInt, span);
}
