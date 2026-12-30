package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.ffi.NativeLayout;
import compiler.syntax.Parser;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;

/**
 * Which type names have a runtime type (docs/design/TYPE_VALUES.md): a value held as `Dynamic` can be tested against them
 * (`value is T`), and they are values themselves. One rule, so the test and the value agree, and every other name is
 * rejected for the reason it has none, with one diagnostic.
 */
class RuntimeTypes {
	/**
	 * The runtime type `name` names, as a type test reads it: a class, interface or enum with its generic arguments erased (a
	 * test names a declaration, not an instantiation), or a core type. A typedef names what it stands for. Fails for a name
	 * with no runtime type, and for one that names no type.
	 */
	public static function of(session:TypingSession, name:String, span:SourceSpan):CompilerType {
		name = Parser.widthAlias(name) ?? name;
		switch name {
			case "Int": return TInt;
			case "Float": return TFloat;
			case "Bool": return TBool;
			case "String": return TString;
			case "Array": return TArray(TDynamic);
			// The values `std.Int64` and `std.bytes.Bytes` name wherever a type is written (DeclarationIndex), not the classes
			// that hold their functions.
			case StdlibNames.INT64, "Int64": return TInt64;
			case StdlibNames.BYTES: return TBytes;
			default:
		}
		var width = runtimeWidth(NativeLayout.scalarTag(name));
		if (width != null)
			return width;
		var declaration = name;
		if (session.declarations.aliases.exists(name))
			switch session.declarations.resolve(NamedType(name), span) {
				case TInstance(_, path, _): declaration = path.name;
				case type = TInt | TFloat | TBool | TString | TInt64 | TBytes: return type;
				case TArray(_): return TArray(TDynamic);
				case TAbstract(abstractName, _, _): reject(abstractName.name, "an abstract", span);
				case TAnonymous(_, _): reject(name, "a structure type", span);
				case TFunction(_, _, _): reject(name, "a function type", span);
				case type = TNativeScalar(tag) if (runtimeWidth(tag) != null): return type;
				case TNativeScalar(_): reject(name, "a C type", span);
				case _:
			}
		if (NativeLayout.scalarTag(name) != null)
			throw scalarError(name, span);
		if (session.declarations.abstractDeclaration(declaration) != null)
			reject(name, "an abstract", span);
		if (session.hasClass(declaration))
			return TInstance(NominalKind.Class, DeclarationId.of(declaration),
				[for (_ in session.classDecls.requiredHeader(declaration).typeParameters) TDynamic]);
		if (session.hasInterface(declaration)) {
			var found = session.interfaceDecls.required(declaration);
			if (found.name == StdlibNames.ENUM_VALUE)
				throw enumValueError(span);
			return TInstance(NominalKind.Interface, DeclarationId.of(declaration),
				[for (_ in found.typeParameters) TDynamic]);
		}
		if (session.hasEnum(declaration))
			return TInstance(NominalKind.Enum, DeclarationId.of(declaration),
				[for (_ in session.enumDecls.required(declaration).typeParameters) TDynamic]);
		throw new CompileError(Diagnostic.unresolved(DiagnosticCode.DECLARATION_OR_MODIFIER,
			compiler.core.UnresolvedNameKind.WantedType, name, span));
	}

	/**
	 * The value the typedef `name` is, written where a value goes: the runtime type it stands for, as that type's own name is.
	 * A sized number is not a value yet; every other type fails as a type test's does.
	 */
	public static function aliasValueId(session:TypingSession, b:TypedBodyBuilder, name:String,
			span:SourceSpan):TypedExprId
		return switch of(session, name, span) {
			case TInstance(NominalKind.Class, declaration, _): TypeValues.classReferenceId(b, declaration.name, span);
			case TInstance(NominalKind.Interface, declaration, _): TypeValues.interfaceReferenceId(b, declaration.name,
				span);
			case TInstance(NominalKind.Enum, declaration, _): TypeValues.enumReferenceId(b, declaration.name, span);
			case TString: TypeValues.stringReferenceId(b, span);
			case TInt: coreValueId(b, "Int", span);
			case TFloat: coreValueId(b, "Float", span);
			case TBool: coreValueId(b, "Bool", span);
			case TArray(_): coreValueId(b, "Array", span);
			case TInt64: coreValueId(b, StdlibNames.INT64, span);
			case TBytes: coreValueId(b, StdlibNames.BYTES, span);
			case TNativeScalar(_): throw new CompileError(new Diagnostic(DiagnosticCode.RUNTIME_SUPPORT,
				'"$name" stands for a number type, which is not a value yet', span));
			default: throw new InternalError('"$name" names a runtime type that is no value');
		};

	/** The core type `name` names as a value (`Int`, `Array`, `Int64`, or `Int32` for `Int`); null for any other name. */
	public static function coreType(name:String):Null<CompilerType>
		return switch Parser.widthAlias(name) ?? name {
			case "Int": TInt;
			case "Float": TFloat;
			case "Bool": TBool;
			case "Array": TArray(TDynamic);
			case StdlibNames.INT64, "Int64": TInt64;
			case StdlibNames.BYTES: TBytes;
			default: null;
		};

	/** The core type `name` (`coreType`) written where a value goes: a `TypeValue` of it, named as `of` reads the name. */
	public static function coreValueId(b:TypedBodyBuilder, name:String, span:SourceSpan):TypedExprId {
		var type = coreType(name);
		if (type == null)
			throw new InternalError('"$name" is no core type');
		return TypeValues.referenceId(b, Parser.widthAlias(name) ?? name, TypeValues.typeValueType(type), span);
	}

	static final CHECK_SPAN = SourceSpan.generated("runtime-type-check");

	/** Whether `name` names a runtime type (`of` accepts it), without failing for one that does not. */
	public static function namesType(session:TypingSession, name:String):Bool
		return try {
			of(session, name, CHECK_SPAN);
			true;
		} catch (_:CompileError) false;

	/**
	 * The error for `EnumValue` written as a test's type or as a value: it is the type of every enum's values, no runtime type
	 * of its own, as in Haxe.
	 */
	public static function enumValueError(span:SourceSpan):CompileError
		return new CompileError(new Diagnostic(DiagnosticCode.RUNTIME_SUPPORT,
			'"EnumValue" is the type of every enum\'s values, which has no runtime type of its own: test runtime.EnumOf.enumOf(value) != null',
			span));

	/** Fails for the abstract `name` written where a value goes: its name stands only for its statics. */
	public static function rejectAbstract(name:String, span:SourceSpan):Void
		reject(name, "an abstract", span);

	/**
	 * The error for the sized scalar `name` written as a test's type or as a value. A sized number is a runtime type, which
	 * is not a value yet (ADR 0024, decision 5). A C type's width is the target's, so it is no
	 * runtime type.
	 */
	public static function scalarError(name:String, span:SourceSpan):CompileError
		return runtimeWidth(NativeLayout.scalarTag(name)) != null
			? new CompileError(new Diagnostic(DiagnosticCode.RUNTIME_SUPPORT,
			'"$name" is a number type, which is not a value yet', span)) : error(name, "a C type", span);

	/** The runtime type of the sized scalar whose tag is `tag`, or null for a C type: each sized number boxes at its width. */
	static function runtimeWidth(tag:Null<String>):Null<CompilerType> {
		if (tag == null)
			return null;
		return switch tag {
			case "i8" | "u8" | "i16" | "u16" | "u32" | "u64" | "f32": TNativeScalar(tag);
			default: null;
		};
	}

	static function reject(name:String, kind:String, span:SourceSpan):Void
		throw error(name, kind, span);

	static function error(name:String, kind:String, span:SourceSpan):CompileError
		return new CompileError(new Diagnostic(DiagnosticCode.RUNTIME_SUPPORT,
			'"$name" is $kind, which has no runtime type',
			span));
}
