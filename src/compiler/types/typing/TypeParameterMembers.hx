package compiler.types.typing;

import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.analysis.FlowAnalysis;
import compiler.types.typing.generators.FlagsGenerator;

/**
 * Members of a value whose type is a type parameter, as Haxe types them: through the parameter's constraints, in the order they
 * are written. `function measure<T:Measured>(value:T) return value.measure()` calls `Measured.measure`, and with
 * `T:(Readable, Writable)` a member is the first constraint's that has it.
 *
 * A body sees its type parameters as themselves only where it is typed for its errors or its signature (a generic function nothing
 * calls, an abstract's member); its code is each specialization's, where the parameter is the type argument.
 */
class TypeParameterMembers {
	/**
	 * `receiverId` as the bound of its type parameter that has the member `name` (accessed at `span`); `receiverId` itself when its
	 * type is not a type parameter. A type parameter none of whose bounds has the member has no such field, as Haxe reports it
	 * (`measure.T has no field size`), at the member's name.
	 */
	public static function receiverId(session:TypingSession, bodyTyper:BodyTyping, builder:TypedBodyBuilder,
			receiverId:TypedExprId, name:String, span:SourceSpan):TypedExprId {
		var receiverType = builder.exprTypeAt(receiverId);
		var display = switch receiverType {
			case TTypeParameter(owner, parameter):
				var ownerName:String = owner.name;
				ownerName.substr(ownerName.lastIndexOf(".") + 1) + "." + parameter;
			default:
				return receiverId;
		};
		for (bound in session.declarations.typeParameterBounds(receiverType))
			if (hasMember(session, bodyTyper, bound, name))
				return builder.emitCastId(receiverId, bound, builder.exprSpanAt(receiverId));
		throw new MissingMember(DiagnosticCode.NAME_OR_MEMBER, '$display has no field $name', span,
			AbstractProperties.nameSpan(span, name, true));
	}

	/**
	 * `receiverId` as the first of its views that has the member `name`, when the type it reads as has none: a `Base` that tested
	 * as a `Named` has the members of both (`FlowAnalysis.testedTypes`). `receiverId` itself when that finds none.
	 */
	public static function viewId(session:TypingSession, bodyTyper:BodyTyping, builder:TypedBodyBuilder,
			receiverId:TypedExprId, name:String):TypedExprId {
		var views = builder.exprViewsAt(receiverId);
		if (views != null && !hasMember(session, bodyTyper, builder.exprTypeAt(receiverId), name))
			for (view in views)
				if (hasMember(session, bodyTyper, view, name))
					return FlowAnalysis.viewId(builder, receiverId, view);
		return receiverId;
	}

	/** `iterableId` as the first of its views a loop walks, when the type it reads as is neither an iterable nor an iterator. */
	public static function iterableViewId(session:TypingSession, bodyTyper:BodyTyping, builder:TypedBodyBuilder,
			iterableId:TypedExprId, keyValue:Bool):TypedExprId {
		if (builder.exprViewsAt(iterableId) == null)
			return iterableId;
		var type = builder.exprTypeAt(iterableId), names = [keyValue ? "keyValueIterator" : "iterator", "hasNext"];
		if (!Lambda.exists(names, name -> hasMember(session, bodyTyper, type, name)))
			for (name in names) {
				var view = viewId(session, bodyTyper, builder, iterableId, name);
				if (view != iterableId)
					return view;
			}
		return iterableId;
	}

	/**
	 * The signature of a member the compiler synthesizes for the enum abstracts a capability bound of `self`'s type parameter
	 * stands for (`T:Flags`): `value.rawValue`, `flags.insert(other)`.
	 */
	public static function synthesizedMemberOfType(session:TypingSession, self:CompilerType,
			name:String):Null<{
				arguments:Array<CompilerType>,
				result:CompilerType
			}> {
		switch self {
			case TTypeParameter(_, _):
			default:
				return null;
		}
		for (bound in session.declarations.typeParameterBounds(self))
			switch bound {
				case TInstance(NominalKind.Interface, nominal,
					_) if (nominal.name == StdlibNames.FLAGS && FlagsGenerator.isMember(name, false)):
					var signature = FlagsGenerator.signature(StdlibNames.FLAGS, name, TInt);
					return {arguments: [for (_ in 1...signature.arguments.length) self],
						result: switch signature.result {
							case TAbstract(_, _, _): self;
							default: signature.result;
						}
					};
				default:
			}
		return null;
	}

	static function hasMember(session:TypingSession, bodyTyper:BodyTyping, type:CompilerType, name:String):Bool {
		if (bodyTyper.findFieldType(type, name) != null)
			return true;
		return switch type {
			case TInstance(NominalKind.Class | NominalKind.Interface, owner, _):
				MemberAccess.methodInfoById(session, owner, name) != null;
			case TAbstract(owner, _, _):
				session.hasSignature(owner + "." + name);
			case TTypeParameter(_, _):
				Lambda.exists(session.declarations.typeParameterBounds(type), bound -> hasMember(session, bodyTyper,
					bound, name));
			default: false;
		};
	}
}
