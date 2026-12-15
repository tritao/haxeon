package compiler.types.typing.generators;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Provides;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.DiffIntrinsics;
import compiler.types.typing.HelperNames;
import compiler.types.typing.HelperRequests.EqualityRequest;
import compiler.types.typing.HelperRequests.HelperRequest;
import compiler.types.typing.HelperRequests;
import compiler.types.typing.TypingSession;
import compiler.types.typing.calls.VoidArguments;
import compiler.types.typing.enums.EnumConformanceMethods;

/** Emits the single compiler-selected hash implementation for each Hashable type. */
@:nullSafety(Strict)
class HashGenerator {
	public static inline final HASH_PREFIX = "$hash$value$equality:";

	public static function hashName(type:CompilerType):String
		return HelperNames.nameOf(HASH_PREFIX, type);

	/** Requests the helper hashing values of `type`, and returns the type it is keyed by (see `ValueEqualityGenerator.request`). */
	public static function request(session:TypingSession, type:CompilerType, span:SourceSpan):CompilerType {
		type = session.helperType(type);
		var name = session.helperNames.named(HASH_PREFIX, type);
		session.requestHelper(HashHelper(name, {type: type, span: span}));
		return type;
	}

	/**
	 * Requests the helper hashing values of `type` and returns its name, for a call of it: once the type variables `type`
	 * mentions are filled (`TypingSession.representedName`), so the helper is the one for the type the values end with.
	 */
	public static function requestName(session:TypingSession, type:CompilerType, span:SourceSpan):String
		return session.representedName(type,
			known -> session.helperNames.named(HASH_PREFIX, request(session, known, span)));

	public static function generate(session:TypingSession):Array<TypedFunction> {
		var generated:Map<String, TypedFunction> = [];
		var builder = new TypedBodyBuilder();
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
				var kept = session.keptHelper(name,
					session.helperSpan(requested.type, requested.span));
				if (kept != null && EnumConformanceMethods.method(session, requested.type, "hash") == null) {
					generated.set(name, kept);
					continue;
				}
				var context = session.enterHelperBody(name, requested.type, "$hash");
				try {
					generated.set(name, hashFunction(session, requested, builder));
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
		return [for (name in names) generated.get(name) ?? throw new InternalError('Missing generated hash helper "$name"')];
	}

	static function hashFunction(session:TypingSession, req:EqualityRequest, b:TypedBodyBuilder):TypedFunction {
		var valueLocal = new TypedLocal("value");
		// The helper is shared by every use of its type, so its body carries the type's declaration span (or the generated span of a
		// structural type), never the span of whichever use asked first; a failure is still reported at the use.
		var type = req.type,
			span = session.helperSpan(type, req.span);
		b.begin();
		var valueId = b.emitLocal(valueLocal, type, span),
			rootMark = b.markStmts();
		// The assembler registers the argument's structures, including anonymous records and
		// key path descriptors, whether this helper is generated or reused.
		switch type {
			case TNativeScalar("f32"):
				request(session, TFloat, req.span);
				b.pushStmt(b.emitReturnId(call(b, TFloat, b.emitCastId(valueId, TFloat, span), span), span));
			case TInt, TBool, TNativeScalar(_):
				b.pushStmt(b.emitReturnId(primitiveHash(b, type, valueId, span), span));
			case TInt64:
				b.pushStmt(b.emitReturnId(b.emitCall1(StdlibNames.INT64_TO_INT, valueId, TInt, span), span));
			case TFloat:
				session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.FLOAT_BITS);
				emitFloatHashStatements(b, valueId, span);
			case TString:
				b.pushStmt(b.emitReturnId(stringHash(b, valueId, span), span));
			case TKeyPath(_, _, _):
				b.pushStmt(b.emitReturnId(stringHash(b, b.emitField(valueId, "$key", TString, span), span), span));
			case TAbstract(_, _, representation):
				var castId = b.emitCastId(valueId, representation, span);
				request(session, representation, req.span);
				b.pushStmt(b.emitReturnId(call(b, representation, castId, span), span));
			case TNullable(element):
				var nil = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), type, span),
					absent = b.emitBinary(KEqual, valueId, nil, TBool, span),
					present = b.emitCastId(valueId, element, span);
				request(session, element, req.span);
				b.pushStmt(b.emitIfSingle(absent, b.emitReturnId(b.emitIntLiteral(0, TInt, span), span), span));
				b.pushStmt(b.emitReturnId(call(b, element, present, span), span));
			case TAnonymous(_, fields):
				var nil = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), type, span),
					absent = b.emitBinary(KEqual, valueId, nil, TBool, span),
					hashName = new TypedLocal("$anonymousHash");
				b.pushStmt(b.emitIfSingle(absent, b.emitReturnId(b.emitIntLiteral(0, TInt, span), span), span));
				b.pushStmt(b.emitVarId(hashName, b.emitIntLiteral(17, TInt, span), span));
				for (field in fields) {
					var fieldValue = b.emitField(valueId, field.name, field.type, span);
					request(session, field.type, req.span);
					var running = b.emitLocal(hashName, TInt, span),
						mixed = b.emitBinary(KAdd,
							b.emitBinary(KMul, running, b.emitIntLiteral(31, TInt, span), TInt, span),
							call(b, field.type, fieldValue, span), TInt, span);
					b.pushStmt(b.emitAssignId(hashName, mixed, span));
				}
				b.pushStmt(b.emitReturnId(b.emitLocal(hashName, TInt, span), span));
			case TInstance(NominalKind.Enum, name, _):
				var declaration = session.enumDecls.getById(name.symbol);
				if (declaration == null)
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Cannot synthesize Hashable for "$name": declaration is unavailable',
						req.span);
				var custom = EnumConformanceMethods.method(session, type, "hash");
				if (custom != null) {
					// The enum's own method is a shared helper of its own, asked for as any code calling it asks.
					EnumConformanceMethods.request(session, type, "hash", req.span);
					b.pushStmt(b.emitReturnId(b.emitCall1(EnumConformanceMethods.name(type, "hash"), valueId, TInt,
						span), span));
				} else {
					var index = b.emitEnumIndexId(valueId, span);
					for (constructorIndex in 0...declaration.cases.length) {
						var constructor = declaration.cases[constructorIndex],
							bodyMark = b.markStmts(),
							hashName = new TypedLocal("$enumHash");
						b.pushStmt(b.emitVarId(hashName, b.emitIntLiteral(31 + constructorIndex, TInt, span), span));
						for (fieldIndex in 0...constructor.params.length) {
							var parameter = constructor.params[fieldIndex],
								fieldType = session.representation.enumParameterType(declaration.typeParameters,
									parameter, type);
							// A `Void` payload is the unit value, which adds nothing to the hash.
							if (VoidArguments.isVoid(fieldType))
								continue;
							var storageType = session.representation.enumStorageType(declaration.typeParameters,
								parameter, type),
								fieldValue = session.representation.boundaryCastId(b,
									b.emitEnumFieldId(valueId, constructorIndex, fieldIndex, storageType, span),
									fieldType);
							request(session, fieldType, parameter.span);
							var running = b.emitLocal(hashName, TInt, span),
								mixed = b.emitBinary(KAdd,
									b.emitBinary(KMul, running, b.emitIntLiteral(31, TInt, span), TInt, span),
									call(b, fieldType, fieldValue, span), TInt, span);
							b.pushStmt(b.emitAssignId(hashName, mixed, span));
						}
						b.pushStmt(b.emitReturnId(b.emitLocal(hashName, TInt, span), span));
						var bodyCount = b.stmtStack.length - bodyMark,
							bodyStart = b.commitStmts(bodyMark),
							selected = b.emitBinary(KEqual, index, b.emitIntLiteral(constructorIndex, TInt, span),
								TBool, span);
						b.pushStmt(b.emitIfId(selected, bodyStart, bodyCount, 0, 0, span));
					}
					b.pushStmt(b.emitReturnId(b.emitIntLiteral(0, TInt, span), span));
				}
			case TInstance(NominalKind.Class, name, _) if (session.relations.isStruct(type)):
				var declaration = session.classDecls.getById(name.symbol);
				if (declaration == null)
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Cannot synthesize Hashable for "$name": declaration is unavailable',
						req.span);
				var custom = DiffIntrinsics.conformanceMethod(session, type, "hash");
				if (custom != null) {
					var receiver = b.emitCastId(valueId, custom.type, span);
					b.pushStmt(b.emitReturnId(b.emitMethodCallIds(receiver, custom.declaration.name + ".hash", 0, 0,
						TInt, span), span));
				} else {
					var hashName = new TypedLocal("$hashValue");
					b.pushStmt(b.emitVarId(hashName, b.emitIntLiteral(17, TInt, span), span));
					for (entry in DiffIntrinsics.conformanceFields(session, type)) {
						var field = entry.field,
							fieldType = entry.type,
							physical = session.representation.resolveField(type, field.name, field.span).physical,
							fieldValue = session.representation.boundaryCastId(b,
								b.emitField(valueId, field.name, physical, span), fieldType);
						request(session, fieldType, field.span);
						var running = b.emitLocal(hashName, TInt, span),
							mixed = b.emitBinary(KAdd,
								b.emitBinary(KMul, running, b.emitIntLiteral(31, TInt, span), TInt, span),
								call(b, fieldType, fieldValue, span), TInt, span);
						b.pushStmt(b.emitAssignId(hashName, mixed, span));
					}
					b.pushStmt(b.emitReturnId(b.emitLocal(hashName, TInt, span), span));
				}
			default:
				BodyTyper.fail(DiagnosticCode.CONFORMANCE,
					'Cannot synthesize Hashable for type "${compiler.semantic.SemanticSignature.display(type)}"',
					req.span);
		}
		var rootCount = b.stmtStack.length - rootMark,
			rootStart = b.commitStmts(rootMark),
			finished = b.finishForSession(rootStart, rootCount, session.keepsCheckedBodies);
		return {
			name: hashName(type),
			role: ProviderFunction(type, Hash),
			origin: HelperRequests.subjectOrigin(req.type),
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
			statements: finished.statements,
			body: finished.body,
			cells: [],
			cellCaptures: [],
			span: span
		};
	}

	static function primitiveHash(b:TypedBodyBuilder, type:CompilerType, valueId:TypedExprId,
			span:SourceSpan):TypedExprId
		return switch type {
			case TBool:
				b.emitConditional(valueId, b.emitIntLiteral(1231, TInt, span), b.emitIntLiteral(1237, TInt, span),
					TInt, span);
			case TNativeScalar("c_bool"):
				b.emitConditional(b.emitCastId(valueId, TBool, span), b.emitIntLiteral(1231, TInt, span),
					b.emitIntLiteral(1237, TInt, span), TInt, span);
			case TNativeScalar(_): b.emitCastId(valueId, TInt, span);
			case _: valueId;
		};

	static function call(b:TypedBodyBuilder, type:CompilerType, valueId:TypedExprId, span:SourceSpan):TypedExprId
		return b.emitCall1(hashName(type), valueId, TInt, span);

	static function emitFloatHashStatements(b:TypedBodyBuilder, valueId:TypedExprId, span:SourceSpan):Void {
		var bitsLocal = new TypedLocal("$float-hash-bits");
		var same = b.emitBinary(KEqual, valueId, valueId, TBool, span),
			zero = b.emitFloatLiteral(0.0, TFloat, span),
			isZero = b.emitBinary(KEqual, valueId, zero, TBool, span),
			bits = b.emitLocal(bitsLocal, TInt64, span),
			shifted = b.emitBinary(KUnsignedShiftRight, bits, b.emitIntLiteral(32, TInt, span), TInt64, span),
			folded = b.emitBinary(KBitXor, bits, shifted, TInt64, span),
			hash = b.emitCall1(StdlibNames.INT64_TO_INT, folded, TInt, span);
		b.pushStmt(b.emitIfSingle(b.emitUnary(KNot, same, TBool, span),
			b.emitReturnId(b.emitIntLiteral(0x7ff80000, TInt, span), span), span));
		b.pushStmt(b.emitIfSingle(isZero, b.emitReturnId(b.emitIntLiteral(0, TInt, span), span), span));
		b.pushStmt(b.emitVarId(bitsLocal, b.emitCall1(StdlibNames.FLOAT_BITS_TO_INT64, valueId, TInt64, span), span));
		b.pushStmt(b.emitReturnId(hash, span));
	}

	/**
	 * The hash of a String's text, by the runtime's `__string_hash`: kept in the String once computed where the target's
	 * Strings have room for it (HashLink), so a key is hashed once however many maps it is looked up in.
	 */
	static function stringHash(b:TypedBodyBuilder, valueId:TypedExprId, span:SourceSpan):TypedExprId
		return b.emitCall1("__string_hash", valueId, TInt, span);
}
