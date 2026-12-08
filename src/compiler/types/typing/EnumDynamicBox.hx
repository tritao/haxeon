package compiler.types.typing;

import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedExpression;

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
			?seen:Array<Array<compiler.types.Type.AnonymousField>>):Void {
		switch type {
			case TInstance(NominalKind.Enum, _, arguments):
				if (!session.representation.containsTypeParameter(type, [])) {
					EnumEqualityGenerator.requestReflective(session, type, origin, span);
					if (DeclaredConformance.has(session, type, StdlibNames.EQUATABLE))
						EnumEqualityGenerator.request(session,
							type, origin, span);
				}
				for (argument in arguments) requestReflectedTypes(session, argument, origin, span, seen);
			case TInstance(_, _, arguments): for (argument in arguments) requestReflectedTypes(session, argument,
				origin, span, seen);
			case TAbstract(_, arguments, representation):
				for (argument in arguments) requestReflectedTypes(session, argument, origin, span, seen);
				requestReflectedTypes(session, representation, origin, span, seen);
			case TNullable(element), TArray(element),
				TIterator(element): requestReflectedTypes(session, element, origin, span, seen);
			case TMap(key, value): requestReflectedTypes(session, key, origin, span, seen);
				requestReflectedTypes(session, value, origin, span, seen);
			case TFunction(arguments, result, _):
				for (argument in arguments) requestReflectedTypes(session, argument, origin, span, seen);
				requestReflectedTypes(session, result, origin, span, seen);
			case TAnonymous(_, fields):
				var visited = seen == null ? [] : seen;
				if (visited.indexOf(fields) < 0) {
					visited.push(fields);
					for (field in fields) requestReflectedTypes(session, field.type, origin, span, visited);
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

	public static function box(session:TypingSession, value:TypedExpression, type:CompilerType,
			span:SourceSpan):TypedExpression {
		requestEscaped(session, type, span);
		return new TypedExpression(TEnumDynamicBox(value, type), TDynamic, span);
	}

	/**
	 * The helpers a Dynamic escape of `type` uses, which code generation names after the escape's settled type: requested once
	 * that type is known (`var o = None;` boxes an `Opt<Dynamic>` unless a later statement fixes its parameter).
	 */
	static function requestEscaped(session:TypingSession, type:CompilerType, span:SourceSpan):Void {
		var origin = session.currentContext.name;
		session.monomorphs.afterKnown(type, known -> {
			EnumEqualityGenerator.requestReflective(session, known, origin, span);
			if (DeclaredConformance.has(session, known, StdlibNames.EQUATABLE))
				EnumEqualityGenerator.request(session, known, origin, span);
		});
	}
}
