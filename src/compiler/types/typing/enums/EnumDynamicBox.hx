package compiler.types.typing.enums;

import compiler.core.Source.SourceSpan;
import compiler.core.Symbol.SymbolMap;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedEnum;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.typing.DeclaredConformance;
import compiler.types.typing.ProgramTypeUses.ReflectedEnumUse;
import compiler.types.typing.TypingSession;

/** A Dynamic escape carries the concrete enum type needed by equality and reflection. */
@:nullSafety(Strict)
class EnumDynamicBox {
	public static function enumType(type:CompilerType):Null<CompilerType>
		return switch type {
			case TNullable(inner): enumType(inner);
			case TInstance(NominalKind.Enum, _, _): type;
			default: null;
		};

	/** Reflection may expose enum values nested in any field container or generic owner. */
	public static function requestReflectedTypes(session:TypingSession, type:CompilerType, span:SourceSpan,
			?seen:Array<Array<compiler.types.Type.AnonymousField>>,
			?seenEnums:SymbolMap<Bool>,
			?collected:Array<ReflectedEnumUse>, ?kept:Map<String, TypedEnum>):Void {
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
					requestOperations(session, type, span, kept);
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
						requestOperations(session, type, span, kept);
					}
					for (argument in arguments) requestReflectedTypes(session, argument, span, seen,
						seenEnums, collected, kept);
				}
			case TInstance(_, _, arguments): for (argument in arguments) requestReflectedTypes(session, argument,
				span, seen, seenEnums, collected, kept);
			case TAbstract(_, arguments, representation):
				for (argument in arguments) requestReflectedTypes(session, argument, span, seen, seenEnums,
					collected, kept);
				requestReflectedTypes(session, representation, span, seen, seenEnums, collected, kept);
			case TNullable(element), TArray(element),
				TIterator(element): requestReflectedTypes(session, element, span, seen, seenEnums, collected, kept);
			case TMap(key, value): requestReflectedTypes(session, key, span, seen, seenEnums, collected, kept);
				requestReflectedTypes(session, value, span, seen, seenEnums, collected, kept);
			case TFunction(arguments, result, _):
				for (argument in arguments) requestReflectedTypes(session, argument, span, seen, seenEnums,
					collected, kept);
				requestReflectedTypes(session, result, span, seen, seenEnums, collected, kept);
			case TAnonymous(_, fields):
				var visited = seen == null ? [] : seen;
				if (visited.indexOf(fields) < 0) {
					visited.push(fields);
					for (field in fields) requestReflectedTypes(session, field.type, span, visited, seenEnums,
						collected, kept);
					visited.pop();
				}
			default:
		}
	}

	/** A lazy body edit keeps the field and native signatures, including the enum operations they expose.
	 * Record those roots from the typed declaration without parsing the enum or generating its helpers again. */
	static function requestOperations(session:TypingSession, type:CompilerType, span:SourceSpan,
			kept:Null<Map<String, TypedEnum>>):Void {
		if (kept != null) {
			var name = EnumRuntimeType.name(type),
				declaration = name == null ? null : kept.get(name),
				reads = session.declarations.reads;
			if (declaration != null && reads != null) {
				var subject = session.helperType(type);
				reads.askHelper(session.helperNames.named(EnumEqualityGenerator.REFLECTIVE_PREFIX, subject));
				if (Lambda.exists(declaration.cases, item -> item.params.length != 0))
					reads.askHelper(session.helperNames.named(EnumEqualityGenerator.PARAMETERS_PREFIX, subject));
				if (declaration.equatable == true)
					reads.askHelper(session.helperNames.named(EnumEqualityGenerator.EQUALS_PREFIX, subject));
				return;
			}
		}
		EnumEqualityGenerator.requestReflective(session, type, span);
		if (DeclaredConformance.hasId(session, type, DeclarationId.EQUATABLE))
			EnumEqualityGenerator.request(session, type, span);
	}

	/** Record the element conformance at an alias-preserving Dynamic array view. */
	public static function view(session:TypingSession, array:TypedExpression, type:CompilerType,
			span:SourceSpan):TypedExpression {
		requestEscaped(session, type, span);
		return new TypedExpression(TEnumDynamicView(array, type), array.type, span);
	}

	/** Columnar version of `view`. */
	public static function viewId(session:TypingSession, b:TypedBodyBuilder, arrayId:TypedExprId, type:CompilerType,
			span:SourceSpan):TypedExprId {
		requestEscaped(session, type, span);
		return b.emitEnumDynamicViewId(arrayId, type, b.exprTypeAt(arrayId), span);
	}

	/** `value`, of the enum `type`, boxed as `Dynamic`; typed `as` where that is another type the box is (`EnumValue`). */
	public static function box(session:TypingSession, value:TypedExpression, type:CompilerType, span:SourceSpan,
			?as:CompilerType):TypedExpression {
		requestEscaped(session, type, span);
		return new TypedExpression(TEnumDynamicBox(value, type), as ?? TDynamic, span);
	}

	/** Columnar version of `box`. */
	public static function boxId(session:TypingSession, b:TypedBodyBuilder, valueId:TypedExprId, type:CompilerType,
			span:SourceSpan, ?as:CompilerType):TypedExprId {
		requestEscaped(session, type, span);
		return b.emitEnumDynamicBoxId(valueId, type, as ?? TDynamic, span);
	}

	/**
	 * The helpers a Dynamic escape of `type` uses, which code generation names after the escape's settled type: requested once
	 * that type is known (`var o = None;` boxes an `Opt<Dynamic>` unless a later statement fixes its parameter).
	 */
	static function requestEscaped(session:TypingSession, type:CompilerType, span:SourceSpan):Void {
		session.monomorphs.afterKnown(type, known -> {
			EnumEqualityGenerator.requestReflective(session, known, span);
			if (DeclaredConformance.hasId(session, known, DeclarationId.EQUATABLE))
				EnumEqualityGenerator.request(session, known, span);
		});
	}
}
