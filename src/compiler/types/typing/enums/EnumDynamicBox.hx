package compiler.types.typing.enums;

import compiler.core.Source.SourceSpan;
import compiler.core.Symbol.SymbolMap;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.typing.DeclaredConformance;
import compiler.types.typing.ProgramTypeUses.ReflectedEnumUse;
import compiler.types.typing.TypingSession;

/** A Dynamic escape carries the concrete enum type needed by equality and reflection. */
class EnumDynamicBox {
	public static function enumType(type:CompilerType):Null<CompilerType>
		return switch type {
			case TNullable(inner): enumType(inner);
			case TInstance(NominalKind.Enum, _, _): type;
			default: null;
		};

	/** Reflection may expose enum values nested in any field container or generic owner. */
	public static function requestReflectedTypes(session:TypingSession, type:CompilerType, origin:String,
			span:SourceSpan,
			?seen:Array<Array<compiler.types.Type.AnonymousField>>,
			?seenEnums:SymbolMap<Bool>,
			?collected:Array<ReflectedEnumUse>):Void {
		switch type {
			case TInstance(NominalKind.Enum, id, arguments):
				if (arguments.length == 0) {
					if (collected == null) {
						if (seenEnums != null) {
							if (seenEnums.exists(id.symbol))
								return;
							seenEnums.set(id.symbol, true);
						}
					} else {
						var helperType = session.helperType(type),
							reflectiveName = session.helperNames.named(EnumEqualityGenerator.REFLECTIVE_PREFIX,
								helperType);
						collected.push({
							type: type,
							span: span,
							bareEnumId: id.symbol.toInt(),
							reflectiveName: reflectiveName
						});
						if (seenEnums != null) {
							if (seenEnums.exists(id.symbol))
								return;
							seenEnums.set(id.symbol, true);
						}
					}
					EnumEqualityGenerator.requestReflective(session, type, origin, span);
					if (DeclaredConformance.hasId(session, type, DeclarationId.EQUATABLE))
						EnumEqualityGenerator.request(session, type, origin, span);
				} else {
					if (!session.representation.containsTypeParameter(type, [])) {
						if (collected != null) {
							var helperType = session.helperType(type);
							collected.push({
								type: type,
								span: span,
								bareEnumId: -1,
								reflectiveName: session.helperNames.named(EnumEqualityGenerator.REFLECTIVE_PREFIX,
									helperType)
							});
						}
						EnumEqualityGenerator.requestReflective(session, type, origin, span);
						if (DeclaredConformance.hasId(session, type, DeclarationId.EQUATABLE))
							EnumEqualityGenerator.request(session,
								type, origin, span);
					}
					for (argument in arguments) requestReflectedTypes(session, argument, origin, span, seen,
						seenEnums, collected);
				}
			case TInstance(_, _, arguments): for (argument in arguments) requestReflectedTypes(session, argument,
				origin, span, seen, seenEnums, collected);
			case TAbstract(_, arguments, representation):
				for (argument in arguments) requestReflectedTypes(session, argument, origin, span, seen, seenEnums,
					collected);
				requestReflectedTypes(session, representation, origin, span, seen, seenEnums, collected);
			case TNullable(element), TArray(element),
				TIterator(element): requestReflectedTypes(session, element, origin, span, seen, seenEnums, collected);
			case TMap(key, value): requestReflectedTypes(session, key, origin, span, seen, seenEnums, collected);
				requestReflectedTypes(session, value, origin, span, seen, seenEnums, collected);
			case TFunction(arguments, result, _):
				for (argument in arguments) requestReflectedTypes(session, argument, origin, span, seen, seenEnums,
					collected);
				requestReflectedTypes(session, result, origin, span, seen, seenEnums, collected);
			case TAnonymous(_, fields):
				var visited = seen == null ? [] : seen;
				if (visited.indexOf(fields) < 0) {
					visited.push(fields);
					for (field in fields) requestReflectedTypes(session, field.type, origin, span, visited, seenEnums,
						collected);
					visited.pop();
				}
			default:
		}
	}

	/** Record the element conformance at an alias-preserving Dynamic array view. */
	public static function view(session:TypingSession, array:TypedExpression, type:CompilerType,
			span:SourceSpan):TypedExpression {
		requestEscaped(session, type, span);
		return new TypedExpression(TEnumDynamicView(array, type), array.type, span);
	}

	/** `value`, of the enum `type`, boxed as `Dynamic`; typed `as` where that is another type the box is (`EnumValue`). */
	public static function box(session:TypingSession, value:TypedExpression, type:CompilerType, span:SourceSpan,
			?as:CompilerType):TypedExpression {
		requestEscaped(session, type, span);
		return new TypedExpression(TEnumDynamicBox(value, type), as ?? TDynamic, span);
	}

	/**
	 * The helpers a Dynamic escape of `type` uses, which code generation names after the escape's settled type: requested once
	 * that type is known (`var o = None;` boxes an `Opt<Dynamic>` unless a later statement fixes its parameter).
	 */
	static function requestEscaped(session:TypingSession, type:CompilerType, span:SourceSpan):Void {
		var origin = session.currentContext.name;
		session.monomorphs.afterKnown(type, known -> {
			EnumEqualityGenerator.requestReflective(session, known, origin, span);
			if (DeclaredConformance.hasId(session, known, DeclarationId.EQUATABLE))
				EnumEqualityGenerator.request(session, known, origin, span);
		});
	}
}
