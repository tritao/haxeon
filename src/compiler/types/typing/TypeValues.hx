package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedExpression;

/**
 * Classes and enums as values (docs/design/TYPE_VALUES.md): a class name written as an expression is Haxe's `Class<T>`,
 * whether it is then a static member's receiver (`Child.create()`), which the typer reads as the class, or a value
 * (`var type = Child;`), which lowers to the declaration's runtime descriptor; an enum name is `Enum<T>`, the same way.
 */
class TypeValues {
	/** The class `name` written as an expression. */
	public static function classReference(name:String, span:SourceSpan):TypedExpression
		return new TypedExpression(TClassRef(name), classType(TInstance(NominalKind.Class, DeclarationId.of(name), [])),
			span);

	/** The interface `name` written as an expression: a `Class<T>`, as in Haxe. */
	public static function interfaceReference(name:String, span:SourceSpan):TypedExpression
		return new TypedExpression(TClassRef(name),
			classType(TInstance(NominalKind.Interface, DeclarationId.of(name), [])), span);

	/** `String` written as an expression: `Class<String>`. */
	public static function stringReference(span:SourceSpan):TypedExpression
		return new TypedExpression(TClassRef("String"), classType(TString), span);

	/** The enum `name` written as an expression: `Enum<Name>`. */
	public static function enumReference(name:String, span:SourceSpan):TypedExpression
		return new TypedExpression(TClassRef(name),
			TAbstract(DeclarationId.of(StdlibNames.ENUM), [TInstance(NominalKind.Enum, DeclarationId.of(name), [])],
			TInstance(NominalKind.Class, DeclarationId.of(StdlibNames.TYPE_DESCRIPTOR), [])),
			span);

	/** `std.Class` or `std.Enum` when `type` is a class or enum value, nullable or not; null otherwise. */
	public static function descriptorKind(type:CompilerType):Null<String>
		return switch type {
			case TNullable(inner): descriptorKind(inner);
			case TAbstract(name, [_],
				_) if (name.name == StdlibNames.CLASS || name.name == StdlibNames.ENUM): name.name;
			default: null;
		};

	/** `Class<instance>`: an abstract over the runtime's type descriptor, whatever the class. */
	public static function classType(instance:CompilerType):CompilerType
		return TAbstract(DeclarationId.of(StdlibNames.CLASS), [instance],
			TInstance(NominalKind.Class, DeclarationId.of(StdlibNames.TYPE_DESCRIPTOR), []));

	/**
	 * Fails when `value` is an abstract or an enum abstract named as a value: only a class has a runtime descriptor; an
	 * abstract's name stands for its statics, which a class stores for it.
	 */
	public static function rejectValue(session:TypingSession, value:TypedExpression):Void
		switch value.expression {
			case TClassRef(name) if (session.enumAbstractDecls.exists(name)
				|| compiler.semantic.TypeStatics.ownerOf(name) != null):
				var owner = compiler.semantic.TypeStatics.ownerOf(name) ?? name;
				throw new CompileError(new Diagnostic(DiagnosticCode.RUNTIME_SUPPORT,
					'"$owner" is an abstract, which is not a value: only a class or an enum is', value.span));
			default:
		}

	/**
	 * The owner of `receiver`'s members: the class it names when it is a class named as a receiver (its statics'), else the
	 * nominal type of its value.
	 */
	public static function memberOwner(receiver:TypedExpression):Null<String>
		return switch receiver.expression {
			case TClassRef(name): name;
			default: compiler.types.NominalInheritance.name(receiver.type);
		};
}
