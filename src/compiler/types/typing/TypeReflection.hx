package compiler.types.typing;

import compiler.types.DeclarationIndex.DeclarationId;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstExpression;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedExpression;

/**
 * The part of Haxe's `Type` API that needs more than a type descriptor (the rest is ordinary code in `Type`, over `Class<T>`
 * and `Enum<T>`): `createInstance` and `createEmptyInstance` construct a class named where they are called. `getClass`,
 * `getEnum`, `typeof`, `resolveClass` and `resolveEnum` need an object's descriptor or a descriptor by name
 * (`docs/design/TYPE_VALUES.md`, slice 3 and phase 3), so they are a compile error, as a call with a class held in a
 * variable is.
 */
class TypeReflection {
	public static function handles(name:String):Bool
		return switch name {
			case "Type.createInstance", "Type.createEmptyInstance", "Type.getClass", "Type.getEnum",
				"Type.resolveClass",
				"Type.resolveEnum", "Type.typeof": true;
			default: false;
		};

	/** The call of the `Type` function `name`; `typeExpression` types an expression it is written out as. */
	public static function type(session:TypingSession, name:String, arguments:Array<AstExpression>, span:SourceSpan,
			typeExpression:AstExpression->TypedExpression):TypedExpression {
		var expected = switch name {
			case "Type.createInstance": 2;
			default: 1;
		};
		if (arguments.length != expected)
			fail(DiagnosticCode.CALL_FORM,
				'Function "$name" expects $expected argument${expected == 1 ? "" : "s"}, got ${arguments.length}',
				span);
		switch name {
			case "Type.createInstance":
				var className = namedClass(session, arguments[0]);
				if (className == null)
					unsupported(name, "a class named where it is called", span);
				return switch arguments[1] {
					case ArrayLiteral(values, _): typeExpression(New(className, values, span));
					default:
						unsupported(name, "its arguments written as an array literal", span);
						null;
				};
			case "Type.createEmptyInstance":
				var className = namedClass(session, arguments[0]);
				if (className == null)
					unsupported(name, "a class named where it is called", span);
				var declaration = session.classDecls.get(className);
				if (declaration.typeParameters.length > 0)
					fail(DiagnosticCode.VALUE_CONVERSION, '$name of a generic class is not supported yet', span);
				// The object is made without running its constructor, so its variables hold their type's default, null for a
				// reference: a field is never-null only where every object of the class is constructed (`IrNonNullFields`).
				return new TypedExpression(TNew(className, [], false),
					TInstance(NominalKind.Class, DeclarationId.of(className), []),
					span);
			default:
				fail(DiagnosticCode.VALUE_CONVERSION,
					'$name needs classes and enums as runtime values (Class<T>, Enum<T>), which Haxeon does not have yet',
					span);
				return null;
		}
	}

	/** The class `value` names, a declared class; null for anything else. */
	static function namedClass(session:TypingSession, value:AstExpression):Null<String>
		return switch value {
			case Variable(name, _) if (session.classDecls.exists(name)): name;
			default: null;
		};

	static function unsupported(name:String, what:String, span:SourceSpan):Void
		fail(DiagnosticCode.VALUE_CONVERSION,
			'$name needs $what; a class or enum held as a value needs classes and enums as runtime values, which Haxeon does not have yet',
			span);

	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
