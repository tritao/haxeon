package compiler.types.typing;

import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.runtime.RuntimeType;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.typing.enums.EnumEqualityGenerator;
import compiler.types.typing.generators.HashGenerator;
import compiler.types.typing.generators.ValueEqualityGenerator;

/** Queries declared value capabilities using the same inheritance graph as interface bounds. */
class DeclaredConformance {
	/**
	 * Only a class has identity (ADR 0013): a struct, enum or abstract whose declared `conformance` is `Reference`, or an
	 * interface extending it, is rejected. `kind` and `name` name the declaration in the message.
	 */
	public static function rejectReference(session:TypingSession, kind:String, name:String, conformance:CompilerType,
			span:SourceSpan):Void {
		var isInterface = switch conformance {
			case TInstance(NominalKind.Interface, _, _): true;
			default: false;
		};
		if (isInterface && session.relations.hasIdentity(conformance))
			BodyTyper.fail(DiagnosticCode.CONFORMANCE,
				'$kind "$name" cannot conform to Reference: only a class has identity', span);
	}

	static function customEqualityName(session:TypingSession, type:CompilerType):Null<String>
		return switch type {
			case TAbstract(name, _, representation):
				session.declarations.declaresEqualityOperatorById(name) ? name.name : customEqualityName(session,
					representation);
			case TNullable(element) | TArray(element):
				customEqualityName(session, element);
			default:
				null;
		};

	/** Arrays and anonymous structures, including abstract and nullable wrappers, use reference identity for == as in stock Haxe. */
	public static function usesIdentityEquality(type:CompilerType):Bool
		return switch type {
			case TAbstract(_, _, representation) | TNullable(representation):
				usesIdentityEquality(representation);
			case TArray(_) | TAnonymous(_, _):
				true;
			default:
				false;
		};

	public static function has(session:TypingSession, type:CompilerType, name:String):Bool
		return hasId(session, type, DeclarationId.of(name));

	public static inline function hasId(session:TypingSession, type:CompilerType, id:DeclarationId):Bool
		return session.relations.satisfiesConstraint(type, CompilerTypes.bareInstance(NominalKind.Interface, id));

	/**
	 * An interface that extends `Equatable`: only structs and enums implement one (classes cannot declare equality), and
	 * two of its values are equal when they are of one dynamic type and that type's `==` holds.
	 */
	public static function isEquatableInterface(session:TypingSession, type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Interface, _, _): hasId(session, type, DeclarationId.EQUATABLE);
			default: false;
		};

	public static function usesEquality(session:TypingSession, type:CompilerType):Bool
		return switch type {
			case TKeyPath(_, _, _): true;
			case TInstance(NominalKind.Interface, _, _): isEquatableInterface(session, type);
			case TAbstract(name, _, representation): !session.declarations.declaresEqualityOperatorById(name)
				&& usesEquality(session, representation);
			case TArray(element): supportsEquality(session, element);
			case TNullable(element): usesEquality(session, element);
			case TInstance(NominalKind.Class, _, _): session.relations.isStruct(type)
				&& hasId(session, type, DeclarationId.EQUATABLE);
			default: false;
		};

	/** A field can be synthesized only when its own equality is defined. */
	public static function supportsEquality(session:TypingSession, type:CompilerType):Bool
		return switch type {
			case TInt, TInt64, TFloat, TBool, TString, TNativeScalar(_), TKeyPath(_, _, _): true;
			case TInstance(NominalKind.Interface, _, _): isEquatableInterface(session, type);
			case TAbstract(name, _, representation): !session.declarations.declaresEqualityOperatorById(name)
				&& supportsEquality(session, representation);
			case TNullable(element): supportsEquality(session, element);
			case TArray(element): supportsEquality(session, element);
			case TInstance(NominalKind.Class, _, _): TypeValues.isDescriptor(type)
				|| session.relations.isStruct(type) && hasId(session, type, DeclarationId.EQUATABLE);
			case TInstance(NominalKind.Enum, _, _), TTypeParameter(_, _): hasId(session, type, DeclarationId.EQUATABLE);
			default: false;
		};

	/**
	 * A plain abstract (not an enum abstract) compares as its representation. Returns the operand viewed as that
	 * representation, or null when it is not a plain abstract or its representation is a primitive that already
	 * compares correctly as it is.
	 */
	public static function abstractEqualityOperandId(session:TypingSession,
			b:compiler.types.TypedBody.TypedBodyBuilder,
			operandId:compiler.types.TypedBody.TypedExprId):compiler.types.TypedBody.TypedExprId {
		var nullable = false, type = b.exprTypeAt(operandId);
		switch type {
			case TNullable(element):
				nullable = true;
				type = element;
			default:
		}
		return switch type {
			case TAbstract(name, _, representation) if (!session.declarations.enumAbstracts.existsById(name.symbol)):
				switch representation {
					case TInt | TInt64 | TFloat | TBool | TString | TNativeScalar(_):
						compiler.types.TypedBody.TypedExprId.NONE;
					default: b.emitCastId(operandId, nullable ? TNullable(representation) : representation,
						b.exprSpanAt(operandId));
				}
			default: compiler.types.TypedBody.TypedExprId.NONE;
		};
	}

	public static function supportsHash(session:TypingSession, type:CompilerType):Bool
		return switch type {
			case TInt, TInt64, TFloat, TBool, TString, TNativeScalar(_), TKeyPath(_, _, _): true;
			case TAbstract(name, _, representation): !session.declarations.declaresEqualityOperatorById(name)
				&& supportsHash(session, representation);
			case TNullable(element): supportsHash(session, element);
			case TInstance(NominalKind.Class, _, _): TypeValues.isDescriptor(type)
				|| session.relations.isStruct(type) && hasId(session, type, DeclarationId.HASHABLE);
			case TInstance(NominalKind.Enum, _, _), TTypeParameter(_, _): hasId(session, type, DeclarationId.HASHABLE);
			default: false;
		};

	/** Whether values of `type` are ordered (`Comparable`): what a synthesized order compares field by field. */
	public static function supportsCompare(session:TypingSession, type:CompilerType):Bool
		return switch type {
			case TInt, TInt64, TFloat, TBool, TString, TNativeScalar(_): true;
			case TAbstract(name, _, representation): !session.declarations.declaresEqualityOperatorById(name)
				&& supportsCompare(session, representation);
			case TNullable(element): supportsCompare(session, element);
			case TInstance(NominalKind.Class, _, _): session.relations.isStruct(type)
				&& hasId(session, type, DeclarationId.COMPARABLE);
			case TInstance(NominalKind.Enum, _, _),
				TTypeParameter(_, _): hasId(session, type, DeclarationId.COMPARABLE);
			default: false;
		};

	public static function capabilityError(session:TypingSession, type:CompilerType, capability:String):String {
		capability = StdlibNames.displayName(capability);
		var custom = customEqualityName(session, type);
		if (custom != null)
			return 'Type "${compiler.semantic.SemanticSignature.display(type)}" does not conform to $capability (abstract "$custom" has a custom == operator)';
		var message = 'Type "${compiler.semantic.SemanticSignature.display(type)}" does not conform to $capability';
		return TypeRelations.isStructure(type)
			? message + ' (a structure compares by identity; use a struct that implements $capability)' : message;
	}

	/**
	 * A map of `key` to `value` is used here: its key's hash and equality are requested, and the pair must have a runtime
	 * map. For a map whose types a later use fixes (`new Map()`), that waits until they are known (`Monomorphs`).
	 */
	public static function requireMapRuntime(session:TypingSession, key:CompilerType, value:CompilerType,
			span:SourceSpan):Void
		session.monomorphs.whenKnown(TMap(key, value), () -> {
			var knownKey = session.monomorphs.settled(key),
				knownValue = session.monomorphs.settled(value);
			// A generic body's map of its own type parameters (`Map<K, V>` in `f<K, V>`) is checked where the body is specialized
			// for them: such an argument nests the parameters, so every call specializes (`GenericSpecializationPolicy`).
			if (TypeRepresentation.mentionsTypeParameter(knownKey)
				|| TypeRepresentation.mentionsTypeParameter(knownValue))
				return;
			var runtime = session.mapName(knownKey, knownValue);
			if (runtime != StdlibNames.OBJECT_MAP)
				requestHashableMapKey(session, knownKey, span);
			if (runtime == null)
				BodyTyper.fail(DiagnosticCode.RUNTIME_SUPPORT,
					"This map key/value type has no compiler-owned runtime ABI", span);
		});

	/**
	 * Requests the comparison a write to an Observable's field of type `type` makes of the old and the new value
	 * (`IrValueAndArrayLowering.observableFieldChanged`): the enum's or the value type's generated equality. Code writing the
	 * field asks for it, so the helper stays in every program that holds the write.
	 */
	public static function requestObservableChange(session:TypingSession, type:CompilerType, span:SourceSpan):Void {
		var enumField = switch type {
			case TInstance(NominalKind.Enum, _, _), TNullable(TInstance(NominalKind.Enum, _, _)): true;
			default: false;
		};
		if (enumField && supportsEquality(session, type))
			EnumEqualityGenerator.request(session, type, span);
		else if (usesEquality(session, type))
			ValueEqualityGenerator.request(session, type, span);
	}

	/** Map operations need the same generated equality/hash helpers as ordinary value operations. */
	public static function requestHashableMapKey(session:TypingSession, type:CompilerType, span:SourceSpan):Void {
		switch type {
			case TAbstract(_, _, _) if (!supportsHash(session, type)):
				BodyTyper.fail(DiagnosticCode.CONFORMANCE, capabilityError(session, type, StdlibNames.HASHABLE), span);
			default:
		}
		if (session.isPayloadEnumKey(type)) {
			if (!has(session, type, StdlibNames.HASHABLE))
				BodyTyper.fail(DiagnosticCode.CONFORMANCE, capabilityError(session, type, StdlibNames.HASHABLE), span);
			HashGenerator.request(session, type, span);
			EnumEqualityGenerator.request(session, type, span);
			return;
		}
		if (!RuntimeType.isBuiltinMapKey(type)) {
			if (has(session, type, StdlibNames.HASHABLE)) {
				HashGenerator.request(session, type, span);
				if (usesEquality(session, type))
					ValueEqualityGenerator.request(session, type, span);
			} else
				BodyTyper.fail(DiagnosticCode.CONFORMANCE, capabilityError(session, type, StdlibNames.HASHABLE), span);
		}
	}
}
