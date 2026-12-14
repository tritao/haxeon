package compiler.types.typing.keypaths;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.syntax.AstExprList;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.DecisionShape;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.analysis.Scope;
import compiler.types.typing.AnonymousTypeRegistry;
import compiler.types.typing.BodyTyping;
import compiler.types.typing.DiffIntrinsics;
import compiler.types.typing.ExpressionTyper;
import compiler.types.typing.MemberAccess;
import compiler.types.typing.TypingSession;
import compiler.types.typing.ValueCopy;
import compiler.types.typing.ValuePlaceRules;

/** Path operations preserve typed field access instead of crossing Dynamic. */
@:nullSafety(Strict)
class KeyPathOperations {
	public static function call(session:TypingSession, receiver:TypedExpression, name:String,
			arguments:AstExprList, span:SourceSpan,
			scope:Scope, bodyTyper:BodyTyping):Null<TypedExpression> {
		return switch receiver.type {
			case TKeyPath(root, value, writable) if (name == "then"):
				if (arguments.length != 1) fail(DiagnosticCode.CALL_FORM, "KeyPath.then expects 1 argument", span);
				var next = bodyTyper.typeArgument(arguments, 0, scope);
				switch next.type {
					case TKeyPath(nextRoot, result, nextWritable):
						if (!TypeRelations.equals(value, nextRoot)) fail(DiagnosticCode.VALUE_CONVERSION,
							"KeyPath.then requires matching intermediate types", span);
						var first = KeyPathTyping.known(session, receiver), second = KeyPathTyping.known(session, next);
						if (first != null && second != null)
							KeyPathTyping.define(session, root, result, first.fields.concat(second.fields),
								writable && nextWritable, span, false);
						else {
							if (writable && nextWritable && session.relations.isValueClass(value)
								&& (second == null || second.rootWriteback)
								&& KeyPathTyping.mayProjectTrackedStruct(session, root, first))
								fail(DiagnosticCode.VALUE_PLACE,
									"Cannot mutate a struct inside Observable storage through an unknown composed path; compose a read-only KeyPath instead",
									span);
							KeyPathComposition.create(session, receiver, next, root, value, result,
								writable && nextWritable, span);
						}
					default:
						fail(DiagnosticCode.VALUE_CONVERSION, "KeyPath.then requires a key path", span);
						null;
				}
			case TKeyPath(_, _, _) if (name == "toString"):
				if (arguments.length != 0) fail(DiagnosticCode.CALL_FORM, "KeyPath.toString expects no arguments",
					span);
				new AnonymousTypeRegistry(session).register(receiver.type);
				new TypedExpression(TField(receiver, "$display"), TString, span);
			case TKeyPath(root, value, _) if (name == "get"):
				if (arguments.length != 1)
					throw new compiler.core.Diagnostic
						.CompileError(new compiler.core.Diagnostic(DiagnosticCode.CALL_FORM,
						'KeyPath.get expects 1 argument, got ${arguments.length}', span));
				var target = bodyTyper.coerce(bodyTyper.typeArgument(arguments, 0, scope, root), root,
					"key path root"),
					definition = KeyPathTyping.known(session, receiver);
				if (definition != null) {
					// The path's fields were checked where the path was formed, which may be another class.
					var root = target;
					MemberAccess.allowed(session, () -> {
						var place = root;
						for (entry in definition.fields)
							place = bodyTyper.typedMemberWithFlow(place, entry.field.name, span, scope);
						place;
					});
				} else {
					new AnonymousTypeRegistry(session).register(receiver.type);
					new TypedExpression(TClosureCall(new TypedExpression(TField(receiver, "$get"),
						TFunction([root], value, []), span), [target]), value, span);
				}
			case TKeyPath(root, value, writable) if (name == "set"):
				if (arguments.length != 2) fail(DiagnosticCode.CALL_FORM,
					'KeyPath.set expects 2 arguments, got ${arguments.length}',
					span);
				var definition = KeyPathTyping.known(session, receiver);
				if (!writable || definition != null && !definition.writable) {
					var message = definition != null && definition.writeError != null
						? definition.writeError : "Cannot write through a read-only KeyPath";
					fail(StringTools.startsWith(message, "Cannot mutate a struct inside Observable")
						? DiagnosticCode.VALUE_PLACE : DiagnosticCode.VALUE_CONVERSION, message, span);
				}
				var target = bodyTyper.typeArgument(arguments, 0, scope, root);
				if (!session.relations.isAssignable(target.type, root)) fail(DiagnosticCode.VALUE_CONVERSION,
					"Type mismatch for key path root",
					target.span);
				// A place must retain its storage: ordinary argument coercion copies structs.
				if (!TypeRelations.equals(target.type, root)) target = session.representation.boundaryCast(target,
					root);
				if (definition != null) {
					var root = target;
					target = MemberAccess.allowed(session, () -> {
						var place = root;
						for (index in 0...definition.fields.length - 1)
							place = bodyTyper.typedMemberWithFlow(place, definition.fields[index].field.name, span,
								scope);
						place;
					});
					ValuePlaceRules.requireWritable(session, target, span);
					var last = definition.fields[definition.fields.length - 1],
						assigned = bodyTyper.coerce(bodyTyper.typeArgument(arguments, 1, scope, value), value,
							"key path value");
					new TypedExpression(TBlockExpression([TFieldAssign(target, last.field.name,
						session.representation.storedField(target.type, last.field.name, assigned, span), span)],
						new TypedExpression(TVoidLiteral, TVoid, span)), TVoid, span);
				} else {
					ValuePlaceRules.requireWritable(session, target, span);
					var assigned = bodyTyper.coerce(bodyTyper.typeArgument(arguments, 1, scope, value), value,
						"key path value");
					new AnonymousTypeRegistry(session).register(receiver.type);
					// A root of a type parameter is written back where what it stands for is a struct.
					session.namesParameter(root) ? session.represent([root, value], [receiver, target, assigned],
						SetsPath,
						TVoid, span,
						(types, made) -> writeThrough(session, made[0], made[1], made[2], types[0], types[1],
						span)) : writeThrough(session, receiver, target, assigned, root, value, span);
				}
			default: null;
		};
	}

	/**
	 * `target`, a place of type `root`, set to `assigned`, of type `value`, through the path `receiver`, whose fields are not
	 * known here: a struct root is written back once the path's setter returns it changed.
	 */
	static function writeThrough(session:TypingSession, receiver:TypedExpression, target:TypedExpression,
			assigned:TypedExpression, root:CompilerType, value:CompilerType, span:SourceSpan):TypedExpression {
		var valueRoot = session.relations.isValueClass(session.represented(root)),
			statements:Array<TypedStatement> = [],
			path = hold(session, receiver, "path", span, statements),
			place = valueRoot ? capturePlace(session, target, span, statements) : hold(session, target, "root", span,
				statements),
			held = hold(session, assigned, "value", span, statements),
			rootValue = valueRoot ? hold(session, ValueCopy.bind(session, place, root), "root", span,
				statements) : place;
		var setter = new TypedExpression(TField(path, "$set"), TFunction([root, value], root, []), span),
			updated = new TypedExpression(TClosureCall(setter, [rootValue, held]), root, span);
		if (valueRoot) {
			var result = hold(session, updated, "updated", span, statements),
				writesRoot = new TypedExpression(TField(path, "$writeback"), TBool, span);
			statements.push(TIf(writesRoot, storePlace(session, place, result, span), [], span));
		} else
			statements.push(TExpression(updated, span));
		return new TypedExpression(TBlockExpression(statements, new TypedExpression(TVoidLiteral, TVoid, span)), TVoid,
			span);
	}

	public static function hold(session:TypingSession, value:TypedExpression, purpose:String, span:SourceSpan,
			statements:Array<TypedStatement>):TypedExpression {
		var name =
			new TypedLocal(session.temporaryName("$keypath:" + purpose + ":"));
		statements.push(TVar(name, value, span));
		return new TypedExpression(TLocal(name), value.type, span);
	}

	/** Capture reference receivers and indices once, without copying an enclosing struct place. */
	static function capturePlace(session:TypingSession, place:TypedExpression, span:SourceSpan,
			statements:Array<TypedStatement>):TypedExpression
		return switch place.expression {
			case TCall("$rawptr.ref.flat", [pointer]):
				new TypedExpression(TCall("$rawptr.ref.flat", [hold(session, pointer, "pointer", span, statements)]),
					place.type, place.span);
			case TField(parent, name):
				var receiver = session.relations.isValueClass(parent.type)
					|| session.relations.isNullableValueClass(parent.type)
					? capturePlace(session, parent, span, statements) : hold(session, parent, "owner", span,
					statements);
				new TypedExpression(TField(receiver, name), place.type, place.span);
			case TIndex(array, index):
				var receiver = hold(session, array, "array", span, statements),
					offset = hold(session, index, "index", span, statements);
				new TypedExpression(TIndex(receiver, offset), place.type, place.span);
			case TCast(inner): new TypedExpression(TCast(capturePlace(session, inner, span, statements)), place.type,
				place.span);
			case TAbiCast(inner): new TypedExpression(TAbiCast(capturePlace(session, inner, span, statements)),
				place.type, place.span);
			default: place;
		};

	static function storePlace(session:TypingSession, place:TypedExpression, value:TypedExpression,
			span:SourceSpan):Array<TypedStatement> {
		var scope = session.currentContext.scope;
		return switch place.expression {
			case TCall("$rawptr.ref.flat", [_]): copyFields(session, place, value, span);
			// A value local in a cell is replaced whole, as the closures that share the cell see it.
			case TLocal(local) if (session.relations.isValueClass(session.represented(place.type))
				&& session.currentContext.storage.cell(local) == null): copyFields(session, place, value, span);
			case TLocal(name): [TAssign(name, value, span)];
			case TCaptured(name) if (scope != null && ExpressionTyper.isCellCapture(scope, name))
				: [TCapturedAssign(name, value,
				span)];
			case TField(parent, name): [TFieldAssign(parent, name, value, span)];
			case TStaticField(_, _) if (session.relations.isValueClass(session.represented(place.type))):
				// Static value storage already owns its box. Copy lanes back into it instead
				// of allocating a new object for the accessor's scalar result on every write.
				copyFields(session, place, value, span);
			case TStaticField(owner, name): [TStaticFieldAssign(owner, name, value, span)];
			case TIndex(array, index): [TIndexAssign(array, index, value, span)];
			case TCast(inner), TAbiCast(inner):
				var assigned = switch inner.type {
					case TNullable(_): new TypedExpression(TNullableWrap(value), inner.type, span);
					default: new TypedExpression(TCast(value), inner.type, span);
				};
				storePlace(session, inner, assigned, span);
			default: throw new InternalError("Unsupported key path root place");
		};
	}

	static function copyFields(session:TypingSession, place:TypedExpression, value:TypedExpression,
			span:SourceSpan):Array<TypedStatement> {
		// A place of a type parameter has the fields of the struct the body's representation makes it.
		var statements:Array<TypedStatement> = [], type = session.represented(place.type);
		for (entry in DiffIntrinsics.conformanceFields(session, type)) {
			var physical = session.representation.resolveField(type, entry.field.name, span).physical;
			var source = new TypedExpression(TField(value, entry.field.name), physical, span);
			if (session.relations.isValueClass(entry.type)) {
				var destination = new TypedExpression(TField(place, entry.field.name), physical, span);
				for (statement in copyFields(session, destination, source, span)) statements.push(statement);
			} else statements.push(TFieldAssign(place, entry.field.name, source, span));
		}
		return statements;
	}

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new compiler.core.Diagnostic.CompileError(new compiler.core.Diagnostic(code, message, span));
}
