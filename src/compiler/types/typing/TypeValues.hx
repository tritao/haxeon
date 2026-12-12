package compiler.types.typing;

import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.types.CompilerTypes;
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
		return new TypedExpression(TClassRef(name), CompilerTypes.classValue(DeclarationId.of(name)), span);

	/** The interface `name` written as an expression: a `Class<T>`, as in Haxe; `EnumValue` is none (`RuntimeTypes`). */
	public static function interfaceReference(name:String, span:SourceSpan):TypedExpression {
		if (name == StdlibNames.ENUM_VALUE)
			throw RuntimeTypes.enumValueError(span);
		return new TypedExpression(TClassRef(name),
			classType(CompilerTypes.bareInstance(NominalKind.Interface, DeclarationId.of(name))), span);
	}

	/** `String` written as an expression: `Class<String>`. */
	public static function stringReference(span:SourceSpan):TypedExpression
		return new TypedExpression(TClassRef("String"), classType(TString), span);

	/** The enum `name` written as an expression: `Enum<Name>`. */
	public static function enumReference(name:String, span:SourceSpan):TypedExpression
		return new TypedExpression(TClassRef(name), CompilerTypes.enumValue(DeclarationId.of(name)), span);

	/**
	 * The enum `name` written where a value goes, not as a receiver of its statics: an `Enum<Name>` that `Type.createEnumIndex`
	 * and `Type.allEnums` can make values of, so its creator is asked for here (`EnumEqualityGenerator.requestCreator`).
	 */
	public static function enumValue(session:TypingSession, name:String, span:SourceSpan):TypedExpression {
		requestEnumCreator(session, name, span);
		return enumReference(name, span);
	}

	/** Asks for the creator of the enum `name`, which is written where a value goes (`enumValue`). */
	public static inline function requestEnumCreator(session:TypingSession, name:String, span:SourceSpan):Void
		compiler.types.typing.enums.EnumEqualityGenerator.requestCreator(session, name, session.currentContext.name,
			span);

	/** `name`'s runtime descriptor, named where a value goes, typed `type`. */
	public static function reference(name:String, type:CompilerType, span:SourceSpan):TypedExpression
		return new TypedExpression(TClassRef(name), type, span);

	/** `std.Class`, `std.Enum` or `std.TypeValue` when `type` is a type value, nullable or not; null otherwise. */
	public static function descriptorKind(type:CompilerType):Null<String>
		return switch type {
			case TNullable(inner): descriptorKind(inner);
			case TAbstract(name, [_], _) if (isTypeValueKind(name.name)): name.name;
			default: null;
		};

	/** Whether the declaration `name` is one of the type values: `std.Class`, `std.Enum`, `std.TypeValue`. */
	public static function isTypeValueKind(name:String):Bool
		return name == StdlibNames.CLASS || name == StdlibNames.ENUM || name == StdlibNames.TYPE_VALUE;

	/** `TypeValue<type>`: an abstract over the runtime's type descriptor, whatever the type. */
	public static function typeValueType(type:CompilerType):CompilerType
		return TAbstract(DeclarationId.of(StdlibNames.TYPE_VALUE), [type],
			CompilerTypes.bareInstance(NominalKind.Class, DeclarationId.of(StdlibNames.TYPE_DESCRIPTOR)));

	/** `Class<instance>`: an abstract over the runtime's type descriptor, whatever the class. */
	public static function classType(instance:CompilerType):CompilerType
		return switch instance {
			case TInstance(NominalKind.Class, decl, args) if (args.length == 0): CompilerTypes.classValue(decl);
			default: TAbstract(DeclarationId.of(StdlibNames.CLASS), [instance],
				CompilerTypes.bareInstance(NominalKind.Class, DeclarationId.of(StdlibNames.TYPE_DESCRIPTOR)));
		};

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
