package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.ffi.NativeLayout;
import compiler.syntax.Parser;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedExpression;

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
			// The values `haxe.Int64` and `std.bytes.Bytes` name wherever a type is written (DeclarationIndex), not the classes
			// that hold their functions.
			case StdlibNames.INT64: return TInt64;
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
				case TNativeScalar(_):
					throw new CompileError(new Diagnostic(DiagnosticCode.RUNTIME_SUPPORT,
						'"$name" names a sized scalar, which is not a runtime type yet', span));
				case _:
			}
		if (NativeLayout.scalarTag(name) != null)
			throw scalarError(name, span);
		if (session.declarations.abstractDeclaration(declaration) != null)
			reject(name, "an abstract", span);
		if (session.classDecls.exists(declaration))
			return TInstance(NominalKind.Class, DeclarationId.of(declaration),
				[for (_ in session.classDecls.required(declaration).typeParameters) TDynamic]);
		if (session.interfaceDecls.exists(declaration))
			return TInstance(NominalKind.Interface, DeclarationId.of(declaration),
				[for (_ in session.interfaceDecls.required(declaration).typeParameters) TDynamic]);
		if (session.enumDecls.exists(declaration))
			return TInstance(NominalKind.Enum, DeclarationId.of(declaration),
				[for (_ in session.enumDecls.required(declaration).typeParameters) TDynamic]);
		throw new CompileError(Diagnostic.unresolved(DiagnosticCode.DECLARATION_OR_MODIFIER,
			compiler.core.UnresolvedNameKind.WantedType, name, span));
	}

	/**
	 * The value the typedef `name` is, written where a value goes: the class, interface or enum it stands for, as its own
	 * name is. A core type is not a value yet (TYPE_VALUES.md); every other type fails as a type test's does.
	 */
	public static function aliasValue(session:TypingSession, name:String, span:SourceSpan):TypedExpression
		return switch of(session, name, span) {
			case TInstance(NominalKind.Class, declaration, _): TypeValues.classReference(declaration.name, span);
			case TInstance(NominalKind.Interface, declaration, _): TypeValues.interfaceReference(declaration.name,
				span);
			case TInstance(NominalKind.Enum, declaration, _): TypeValues.enumReference(declaration.name, span);
			case TString: TypeValues.stringReference(span);
			default: throw new CompileError(new Diagnostic(DiagnosticCode.RUNTIME_SUPPORT,
				'"$name" stands for a core type, which is not a value yet', span));
		};

	/** Whether `name` names a core type (`Int`, `Array`), itself or through a typedef: a runtime type that is no value yet. */
	public static function isCoreType(session:TypingSession, name:String):Bool {
		if (session.declarations.aliases.exists(name))
			return switch session.declarations.resolve(NamedType(name), null) {
				case TInt | TFloat | TBool | TInt64 | TBytes | TArray(_): true;
				default: false;
			};
		return switch Parser.widthAlias(name) ?? name {
			case "Int" | "Float" | "Bool" | "Array" | StdlibNames.INT64 | StdlibNames.BYTES: true;
			default: false;
		};
	}

	/** Fails for the abstract `name` written where a value goes: its name stands only for its statics. */
	public static function rejectAbstract(name:String, span:SourceSpan):Void
		reject(name, "an abstract", span);

	/**
	 * The error for the sized scalar `name` written as a test's type or as a value. An integer up to 32 bits is a runtime
	 * type, which is not a value yet, as a core type is not; `Float32` and `UInt64` will be runtime types once their boxes
	 * exist (ADR 0024, decision 5), and until then a value held as `Dynamic` has its compute type. A C type's width is the
	 * target's, so it is no runtime type.
	 */
	public static function scalarError(name:String, span:SourceSpan):CompileError {
		if (runtimeWidth(NativeLayout.scalarTag(name)) != null)
			return new CompileError(new Diagnostic(DiagnosticCode.RUNTIME_SUPPORT,
				'"$name" is a number type, which is not a value yet', span));
		var compute = computeType(name);
		return compute == null ? error(name, "a C type",
			span) : new CompileError(new Diagnostic(DiagnosticCode.RUNTIME_SUPPORT,
			'"$name" is not a runtime type yet: a Dynamic holds one as $compute, so test "is $compute"', span));
	}

	/**
	 * The runtime type of the sized scalar whose tag is `tag`, or null when it has none yet: each integer up to 32 bits is
	 * boxed at its width (ADR 0024 decision 5), so a test names it.
	 */
	static function runtimeWidth(tag:Null<String>):Null<CompilerType>
		return switch tag {
			case "i8" | "u8" | "i16" | "u16" | "u32": TNativeScalar(tag);
			default: null;
		};

	/** The type a value of the sized scalar `name` has when held as `Dynamic`, until its box exists; null for a C type. */
	static function computeType(name:String):Null<String>
		return switch name {
			case "Float32": "Float";
			case "UInt64": "Int64";
			default: null;
		};

	static function reject(name:String, kind:String, span:SourceSpan):Void
		throw error(name, kind, span);

	static function error(name:String, kind:String, span:SourceSpan):CompileError
		return new CompileError(new Diagnostic(DiagnosticCode.RUNTIME_SUPPORT,
			'"$name" is $kind, which has no runtime type',
			span));
}
