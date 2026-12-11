package compiler.types.typing.generators;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Provides;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.typing.AnonymousTypeRegistry;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.DiffIntrinsics;
import compiler.types.typing.HelperNames;
import compiler.types.typing.HelperRequests.EqualityRequest;
import compiler.types.typing.HelperRequests.HelperRequest;
import compiler.types.typing.TypingSession;
import compiler.types.typing.calls.VoidArguments;
import compiler.types.typing.enums.EnumConformanceMethods;

/** Emits the single compiler-selected hash implementation for each Hashable type. */
class HashGenerator {
	public static inline final HASH_PREFIX = "$hash$value$equality:";

	public static function hashName(type:CompilerType):String
		return HelperNames.nameOf(HASH_PREFIX, type);

	/** Requests the helper hashing values of `type`, and returns the type it is keyed by (see `ValueEqualityGenerator.request`). */
	public static function request(session:TypingSession, type:CompilerType, origin:String,
			span:SourceSpan):CompilerType {
		type = session.helperType(type);
		var name = session.helperNames.named(HASH_PREFIX, type);
		session.requestHelper(HashHelper(name, {type: type, origin: origin, span: span}));
		return type;
	}

	/**
	 * Requests the helper hashing values of `type` and returns its name, for a call of it: once the type variables `type`
	 * mentions are filled (`MonomorphFrames.knownName`), so the helper is the one for the type the values end with.
	 */
	public static function requestName(session:TypingSession, type:CompilerType, origin:String, span:SourceSpan):String
		return session.monomorphs.knownName(type,
			known -> session.helperNames.named(HASH_PREFIX, request(session, known, origin, span)));

	public static function generate(session:TypingSession, typer:BodyTyper):Array<TypedFunction> {
		var generated:Map<String, TypedFunction> = [];
		while (true) {
			var pending =
				[for (name in session.programOutput.requests.byKind().hashes.keys()) if (!generated.exists(name)) name];
			if (pending.length == 0)
				break;
			pending.sort(Reflect.compare);
			for (name in pending) {
				var requested = session.programOutput.requests.byKind().hashes.get(name);
				if (requested == null)
					throw new InternalError('Missing hash-generation request "$name"');
				var kept = session.keptHelper(name, requested.origin,
					session.helperSpan(requested.type, requested.span));
				if (kept != null && EnumConformanceMethods.method(session, requested.type, "hash") == null) {
					generated.set(name, kept);
					continue;
				}
				var context = session.enterHelperBody(name, requested.origin, "$hash");
				try {
					generated.set(name, hashFunction(session, requested));
					var custom = EnumConformanceMethods.method(session, requested.type, "hash");
					if (custom != null) {
						var customName = EnumConformanceMethods.name(requested.type, "hash");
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

	static function hashFunction(session:TypingSession, req:EqualityRequest):TypedFunction {
		var valueLocal = new TypedLocal("value");
		// The helper is shared by every use of its type, so its body carries the type's declaration span (or the generated span of a
		// structural type), never the span of whichever use asked first; a failure is still reported at the use.
		var type = req.type,
			span = session.helperSpan(type, req.span),
			value = new TypedExpression(TLocal(valueLocal), type, span),
			statements:Array<TypedStatement> = [];
		switch type {
			case TNativeScalar("f32"):
				request(session, TFloat, req.origin, req.span);
				statements.push(TReturn(call(TFloat, new TypedExpression(TCast(value), TFloat, span), span), span));
			case TInt, TBool, TNativeScalar(_):
				statements.push(TReturn(primitiveHash(type, value, span), span));
			case TInt64:
				statements.push(TReturn(new TypedExpression(TCall(StdlibNames.INT64_TO_INT, [value]), TInt, span),
					span));
			case TFloat:
				session.runtimeDependencyTracker.record(req.origin, StdlibNames.FLOAT_BITS);
				statements = floatHashStatements(value, span);
			case TString:
				statements = stringHashStatements(value, span);
			case TKeyPath(_, _, _):
				new AnonymousTypeRegistry(session).register(type);
				statements = stringHashStatements(new TypedExpression(TField(value, "$key"), TString, span), span);
			case TAbstract(_, _, representation):
				var castExpression = new TypedExpression(TCast(value), representation, span);
				request(session, representation, req.origin, req.span);
				statements.push(TReturn(call(representation, castExpression, span), span));
			case TNullable(element):
				var nil = new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)), type,
					span),
					absent = new TypedExpression(TEqual(value, nil), TBool, span),
					present = new TypedExpression(TCast(value), element, span);
				request(session, element, req.origin, req.span);
				statements.push(TIf(absent, [TReturn(new TypedExpression(TIntLiteral(0), TInt, span), span)], [],
					span));
				statements.push(TReturn(call(element, present, span), span));
			case TAnonymous(_, fields):
				new AnonymousTypeRegistry(session).register(type);
				var nil = new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)), type,
					span),
					absent = new TypedExpression(TEqual(value, nil), TBool, span),
					hashName = new TypedLocal("$anonymousHash");
				statements.push(TIf(absent, [TReturn(new TypedExpression(TIntLiteral(0), TInt, span), span)], [],
					span));
				statements.push(TVar(hashName, new TypedExpression(TIntLiteral(17), TInt, span), span));
				for (field in fields) {
					var fieldValue = new TypedExpression(TField(value, field.name), field.type, span);
					request(session, field.type, req.origin, req.span);
					var running = new TypedExpression(TLocal(hashName), TInt, span),
						mixed = new TypedExpression(TAdd(new TypedExpression(TMul(running,
							new TypedExpression(TIntLiteral(31), TInt, span)), TInt, span),
							call(field.type, fieldValue, span)),
							TInt, span);
					statements.push(TAssign(hashName, mixed, span));
				}
				statements.push(TReturn(new TypedExpression(TLocal(hashName), TInt, span), span));
			case TInstance(NominalKind.Enum, name, _):
				var declaration = session.enumDecls.getById(name.symbol);
				if (declaration == null)
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Cannot synthesize Hashable for "$name": declaration is unavailable',
						req.span);
				var custom = EnumConformanceMethods.method(session, type, "hash");
				if (custom != null) {
					statements.push(TReturn(new TypedExpression(TCall(EnumConformanceMethods.name(type, "hash"),
						[value]), TInt, span), span));
				} else {
					var index = new TypedExpression(TEnumIndex(value), TInt, span);
					for (constructorIndex in 0...declaration.cases.length) {
						var constructor = declaration.cases[constructorIndex],
							body:Array<TypedStatement> = [],
							hashName = new TypedLocal("$enumHash");
						body.push(TVar(hashName, new TypedExpression(TIntLiteral(31 + constructorIndex), TInt, span),
							span));
						for (fieldIndex in 0...constructor.params.length) {
							var parameter = constructor.params[fieldIndex],
								fieldType = session.representation.enumParameterType(declaration.typeParameters,
									parameter, type);
							// A `Void` payload is the unit value, which adds nothing to the hash.
							if (VoidArguments.isVoid(fieldType))
								continue;
							var storageType = session.representation.enumStorageType(declaration.typeParameters,
								parameter, type),
								fieldValue = session.representation
									.boundaryCast(new TypedExpression(TEnumField(value, constructorIndex, fieldIndex),
									storageType, span), fieldType);
							request(session, fieldType, req.origin, parameter.span);
							var running = new TypedExpression(TLocal(hashName), TInt, span),
								mixed = new TypedExpression(TAdd(new TypedExpression(TMul(running,
									new TypedExpression(TIntLiteral(31), TInt, span)), TInt,
									span),
									call(fieldType, fieldValue, span)),
									TInt, span);
							body.push(TAssign(hashName, mixed, span));
						}
						body.push(TReturn(new TypedExpression(TLocal(hashName), TInt, span), span));
						var selected = new TypedExpression(TEqual(index,
							new TypedExpression(TIntLiteral(constructorIndex), TInt, span)), TBool, span);
						statements.push(TIf(selected, body, [], span));
					}
					statements.push(TReturn(new TypedExpression(TIntLiteral(0), TInt, span), span));
				}
			case TInstance(NominalKind.Class, name, _) if (session.relations.isStruct(type)):
				var declaration = session.classDecls.getById(name.symbol);
				if (declaration == null)
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Cannot synthesize Hashable for "$name": declaration is unavailable',
						req.span);
				var custom = DiffIntrinsics.conformanceMethod(session, type, "hash");
				if (custom != null) {
					var receiver = new TypedExpression(TCast(value), custom.type, span);
					statements.push(TReturn(new TypedExpression(TMethodCall(receiver, custom.declaration.name + ".hash",
						[]), TInt, span), span));
				} else {
					var hashName = new TypedLocal("$hashValue");
					statements.push(TVar(hashName, new TypedExpression(TIntLiteral(17), TInt, span), span));
					for (entry in DiffIntrinsics.conformanceFields(session, type)) {
						var field = entry.field,
							fieldType = entry.type,
							physical = session.representation.resolveField(type, field.name, field.span).physical,
							fieldValue = session.representation.boundaryCast(new TypedExpression(TField(value,
								field.name), physical, span), fieldType);
						request(session, fieldType, req.origin, field.span);
						var running = new TypedExpression(TLocal(hashName), TInt, span),
							mixed = new TypedExpression(TAdd(new TypedExpression(TMul(running,
								new TypedExpression(TIntLiteral(31), TInt, span)), TInt, span),
								call(fieldType, fieldValue, span)),
								TInt, span);
						statements.push(TAssign(hashName, mixed, span));
					}
					statements.push(TReturn(new TypedExpression(TLocal(hashName), TInt, span), span));
				}
			default:
				BodyTyper.fail(DiagnosticCode.CONFORMANCE,
					'Cannot synthesize Hashable for type "${compiler.semantic.SemanticSignature.display(type)}"',
					req.span);
		}
		return {
			name: hashName(type),
			role: ProviderFunction(type, Hash),
			origin: req.origin,
			originKind: Helper,
			typeArguments: null,
			owner: null,
			isStatic: true,
			isConstructor: false,
			arguments: [
				{
					local: valueLocal,
					type: type
				}
			],
			result: TInt,
			statements: statements,
			cells: [],
			cellCaptures: [],
			span: span
		};
	}

	static function primitiveHash(type:CompilerType, value:TypedExpression, span:SourceSpan):TypedExpression
		return switch type {
			case TBool:
				new TypedExpression(TConditional(value, new TypedExpression(TIntLiteral(1231), TInt, span),
					new TypedExpression(TIntLiteral(1237), TInt, span)), TInt, span);
			case TNativeScalar("c_bool"):
				new TypedExpression(TConditional(new TypedExpression(TCast(value), TBool, span),
					new TypedExpression(TIntLiteral(1231), TInt, span),
					new TypedExpression(TIntLiteral(1237), TInt, span)),
					TInt, span);
			case TNativeScalar(_): new TypedExpression(TCast(value), TInt, span);
			case _: value;
		};

	static function call(type:CompilerType, value:TypedExpression, span:SourceSpan):TypedExpression
		return new TypedExpression(TCall(hashName(type), [value]), TInt, span);

	static function floatHashStatements(value:TypedExpression, span:SourceSpan):Array<TypedStatement> {
		var bitsLocal = new TypedLocal("$float-hash-bits");
		var same = new TypedExpression(TEqual(value, value), TBool, span),
			zero = new TypedExpression(TFloatLiteral(0.0), TFloat, span),
			isZero = new TypedExpression(TEqual(value, zero), TBool, span),
			bits = new TypedExpression(TLocal(bitsLocal), TInt64, span),
			shifted = new TypedExpression(TUnsignedShiftRight(bits, new TypedExpression(TIntLiteral(32), TInt, span)),
				TInt64,
				span),
			folded = new TypedExpression(TBitXor(bits, shifted), TInt64, span),
			hash = new TypedExpression(TCall(StdlibNames.INT64_TO_INT, [folded]), TInt, span);
		return [
			TIf(new TypedExpression(TNot(same), TBool, span),
				[TReturn(new TypedExpression(TIntLiteral(0x7ff80000), TInt, span), span)], [], span),
			TIf(isZero, [TReturn(new TypedExpression(TIntLiteral(0), TInt, span), span)], [], span),
			TVar(bitsLocal,
				new TypedExpression(TCall(StdlibNames.FLOAT_BITS_TO_INT64, [value]), TInt64, span),
				span),
			TReturn(hash, span)
		];
	}

	static function stringHashStatements(value:TypedExpression, span:SourceSpan):Array<TypedStatement> {
		var hashLocal = new TypedLocal("$string-hash");
		var indexLocal = new TypedLocal("$string-index");
		var length = new TypedExpression(TStringLength(value), TInt, span),
			hash = new TypedExpression(TLocal(hashLocal), TInt, span),
			index = new TypedExpression(TLocal(indexLocal), TInt, span),
			char = new TypedExpression(TStringCharCodeAt(value, index), TInt, span),
			nextHash = new TypedExpression(TAdd(new TypedExpression(TMul(hash,
				new TypedExpression(TIntLiteral(31), TInt, span)), TInt, span), char), TInt,
				span),
			nextIndex = new TypedExpression(TAdd(index, new TypedExpression(TIntLiteral(1), TInt, span)), TInt, span);
		return [
			TVar(hashLocal, length, span),
			TVar(indexLocal, new TypedExpression(TIntLiteral(0), TInt, span), span),
			TWhile(new TypedExpression(TLess(index, length), TBool, span), [
				TAssign(hashLocal, nextHash, span),
				TAssign(indexLocal, nextIndex, span)
			], span),
			TReturn(hash, span)
		];
	}
}
