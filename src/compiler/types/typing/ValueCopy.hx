package compiler.types.typing;

import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.ValueCopyLayout;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;

/**
 * Value classes have value semantics: binding an instance to a new location (a variable, argument, return value or
 * field) gives that location its own copy. Without it, HashLink's inline slots and Wasm's heap objects alias
 * differently, and the same program means two things. This includes immutable instances: a packed field read can
 * point inside its parent, so sharing that address with a new location would not give the location owned storage.
 * Scalar replacement and copy elision remove copies when the uses prove that sharing is safe.
 */
@:nullSafety(Strict)
class ValueCopy {
	/**
	 * `value` as bound to a location of `type`: wrapped in a copy unless it is fresh. A location of a value class, or of a
	 * nullable one, holds its own copy; for a type parameter, or a nullable one, whether it does depends on what the parameter
	 * stands for, so the binding is recorded and the elaboration pass makes it for each representation (`GenericElaboration`).
	 */
	public static function bind(session:TypingSession, value:TypedExpression, type:CompilerType):TypedExpression {
		if (isFresh(value))
			return value;
		var nullable = type.match(TNullable(_)),
			stored = switch type {
				case TNullable(element): element;
				default: type;
			};
		if (stored.match(TTypeParameter(_, _)))
			return new TypedExpression(TParameterConversion(value, Bind), type, value.span, value.stableFlowValue);
		var layout = layoutOf(session, stored, null);
		return layout == null ? value : new TypedExpression(TCopy(value, layout), nullable ? type : value.type,
			value.span);
	}

	/** Results of these are new, unshared instances. */
	static function isFresh(value:TypedExpression):Bool
		return switch value.expression {
			case TNew(_, _, _), TCall(_, _), TCNativeCall(_, _), TMethodCall(_, _, _), TClosureCall(_, _),
				TSuperCall(_, _), TObjectLiteral(_, _, _),
				TArrayPop(_), TCopy(_, _): true;
			default: false;
		};

	public static function bindId(session:TypingSession, b:TypedBodyBuilder, valueId:TypedExprId,
			type:CompilerType):TypedExprId {
		if (isFreshId(b, valueId))
			return valueId;
		var nullable = type.match(TNullable(_)),
			stored = switch type {
				case TNullable(element): element;
				default: type;
			};
		if (stored.match(TTypeParameter(_, _)))
			return b.emitParameterConversionId(valueId, Bind, type, b.exprSpanAt(valueId), b.exprStableFlowAt(valueId));
		var layout = layoutOf(session, stored, null);
		return layout == null ? valueId : b.emitCopyId(valueId, layout, nullable ? type : b.exprTypeAt(valueId),
			b.exprSpanAt(valueId));
	}

	static function isFreshId(b:TypedBodyBuilder, id:TypedExprId):Bool
		return switch b.exprKindAt(id) {
			case KNew | KCall | KCNativeCall | KMethodCall | KClosureCall | KSuperCall | KObjectLiteral | KArrayPop
				| KCopy: true;
			default: false;
		};

	/** `visiting` holds the value classes being laid out around this one, null at the top. */
	static function layoutOf(session:TypingSession, type:CompilerType,
			visiting:Null<Array<String>>):Null<ValueCopyLayout> {
		var name:String, arguments:Array<CompilerType>;
		switch type {
			case TInstance(NominalKind.Class, className, typeArguments):
				name = className.name;
				arguments = typeArguments;
			default:
				return null;
		}
		var declaration = session.declarations.classes.get(name);
		if (declaration == null
			|| (declaration.isStruct != true && !hasMetadata(declaration, "value"))
			|| hasMetadata(declaration, "repr")
			|| declaration.typeParameters.length != arguments.length
			|| visiting != null && visiting.indexOf(name) >= 0)
			return null;
		// A generic struct's type parameter field is copied at the type it is stored as, the reference it holds: whatever the
		// argument, the value in it is only ever replaced, never changed in place (a write through it is rejected), so the
		// copies may share it.
		var generic = declaration.typeParameters.length > 0;
		var fields:Array<{name:String, type:CompilerType, nested:Null<ValueCopyLayout>}> = [];
		for (field in declaration.fields) {
			if (field.isStatic || !hasStorage(field))
				continue;
			var fieldType = generic ? session.representation.resolveField(type, field.name,
				field.span).physical : session.declarations.types
				.fieldType(name, field);
			var nestedType = switch fieldType {
				case TNullable(element): element;
				default: fieldType;
			};
			var nested = layoutOf(session, nestedType, visiting == null ? [name] : visiting.concat([name]));
			fields.push({name: field.name, type: fieldType, nested: nested});
		}
		return {name: name, fields: fields};
	}

	static function hasMetadata(declaration:compiler.syntax.Ast.AstClass, name:String):Bool {
		for (entry in declaration.metadata)
			if (entry.name == name)
				return true;
		return false;
	}

	static function hasStorage(field:compiler.syntax.Ast.AstField):Bool {
		if (hasDirectAccess(field.readAccess) || hasDirectAccess(field.writeAccess))
			return true;
		for (entry in field.metadata)
			if (entry.name == "isVar")
				return true;
		return false;
	}

	static function hasDirectAccess(access:Null<compiler.syntax.Ast.AstFieldAccess>):Bool
		return switch access {
			case GetAccess, SetAccess, NeverAccess: false;
			default: true;
		};
}
