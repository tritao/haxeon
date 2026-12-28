package compiler.types.typing;

import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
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
class ValueCopy {
	public static function bindId(session:TypingSession, b:TypedBodyBuilder, valueId:TypedExprId,
			type:CompilerType):TypedExprId {
		if (isFreshId(b, valueId))
			return valueId;
		var nullable = type.match(TNullable(_)),
			stored = switch type {
				case TNullable(element): element;
				default: type;
			};
		// A copy of a type parameter's value, or of a struct that holds one in place, is made for what the parameter stands for.
		if (stored.match(TTypeParameter(_, _)) || session.representation.layoutNamesParameter(stored))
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
		// Whether it is a value is told by its header: a unit that holds an instance of any other class reads none of its members.
		var classes = session.declarations.classes,
			declaration = classes.header(name),
			// A generic struct may hold another instance of itself (`Box<Box<Vec2>>`), which is no cycle.
			key = arguments.length == 0 ? name : compiler.semantic.SemanticSignature.type(type);
		if (declaration == null
			|| (declaration.isStruct != true && !hasMetadata(declaration, "value"))
			|| hasMetadata(declaration, "repr")
			|| declaration.typeParameters.length != arguments.length
			|| (visiting != null && visiting.indexOf(key) >= 0))
			return null;
		// A generic struct's field is copied at the type it is stored as. One stored in place is copied as any other. One that
		// holds a reference, in the shared layout, is only ever replaced, never changed in place (a write through it is
		// rejected), so the copies may share it.
		var generic = declaration.typeParameters.length > 0;
		var fields:Array<{name:String, type:CompilerType, nested:Null<ValueCopyLayout>}> = [];
		for (field in classes.required(name).fields) {
			if (field.isStatic || !hasStorage(field))
				continue;
			var fieldType = generic ? session.representation.resolveField(type, field.name,
				field.span).physical : session.declarations.types
				.fieldType(name, field);
			var nestedType = switch fieldType {
				case TNullable(element): element;
				default: fieldType;
			};
			var nested = layoutOf(session, nestedType, visiting == null ? [key] : visiting.concat([key]));
			fields.push({name: field.name, type: fieldType, nested: nested});
		}
		var owner = generic ? session.representation.representedOwner(type) : null;
		return {name: owner == null ? name : owner.name, fields: fields};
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
