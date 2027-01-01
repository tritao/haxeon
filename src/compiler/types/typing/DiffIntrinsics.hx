package compiler.types.typing;

import compiler.types.DeclarationIndex.DeclarationId;
import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.UnresolvedNameKind;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.TemporaryLocal;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.typing.keypaths.KeyPathTyping.KeyPathField;
import compiler.core.StdlibNames;
import compiler.types.typing.keypaths.KeyPathTyping;

/** A stored field and its semantic type in the instantiation that declared it. */
typedef ConformanceField = {
	final declaration:AstClass;
	final field:AstField;
	final type:CompilerType;
}
typedef ConformanceMethod = {
	final declaration:AstClass;
	final method:AstFunction;
	final type:CompilerType;
}

/** Compiler expansion for Diffable field masks, class copies, and snapshot fingerprints. */
class DiffIntrinsics {

	public static function handles(name:String):Bool
		return isConstant(name)
			|| StdlibNames.names(name, StdlibNames.DIFF_COPY)
			|| StdlibNames.names(name, StdlibNames.DIFF_MASK)
			|| StdlibNames.names(name, StdlibNames.DIFF_APPLY)
			|| StdlibNames.names(name, StdlibNames.DIFF_ASSIGN)
			|| StdlibNames.names(name, StdlibNames.DIFF_FINGERPRINT);

	/** `bit` and `all` are constants of the type's declaration: a call reads and changes nothing. */
	public static function isConstant(name:String):Bool
		return name == StdlibNames.DIFF_BIT || name == StdlibNames.DIFF_ALL
			|| name == "Diff.bit" || name == "Diff.all";

	public static function expand(session:TypingSession, name:String, typeArgument:Null<CompilerType>,
			arguments:Array<AstExpression>, span:SourceSpan,
			typeOf:(AstExpression) -> CompilerType,
			pathOf:(AstExpression) -> Null<compiler.types.typing.keypaths.KeyPathTyping.KeyPathDefinition>,
			readsInPlace:(AstExpression) -> Bool):AstExpression {
		var operation = compiler.core.QualifiedName.last(name);
		switch operation {
			case "fingerprint":
				expectArguments(name, arguments, 1, span);
				var type = typeOf(arguments[0]),
					declaration = classOf(session, type, name, span),
					statements:Array<AstStatement> = [],
					value = read(session, "fingerprint-value", arguments[0], readsInPlace(arguments[0]), statements,
						span),
					hash = hold(session, "fingerprint-hash");
				statements.push(TemporaryDeclaration(hash, IntType, IntegerLiteral(17, span), span));
				maskedFields(session, declaration, name, span);
				for (entry in conformanceFields(session, type)) {
					var field = entry.field, fieldType = entry.type;
					if (!DeclaredConformance.supportsHash(session, fieldType))
						fail(DiagnosticCode.CONFORMANCE,
							'Cannot synthesize Diff.fingerprint for "${compiler.semantic.SemanticSignature.display(type)}": field "${field.name}" does not conform to Hashable',
							field.span);
					var fieldValue = synthesized(Member(value, field.name, span), span),
						fieldHash = Call(StdlibNames.HASHING_HASH, [fieldValue], span),
						mixed = Add(Mul(TemporaryVariable(hash, span), IntegerLiteral(31, span), span), fieldHash,
							span);
					statements.push(TemporaryAssignment(hash, mixed, span));
				}
				return BlockExpression(statements, TemporaryVariable(hash, span), span);
			case "bit":
				expectArguments(name, arguments, 1, span);
				var path:Null<{
					final root:CompilerType;
					final fields:Array<KeyPathField>;
				}> = switch arguments[0] {
					case KeyPathLiteral(root, fields, fieldSpan):
						var resolved = KeyPathTyping.diffField(session, root, fields, fieldSpan);
						{
							root: resolved.root, fields: resolved.fields
						};
					case _:
						var resolved = pathOf(arguments[0]);
						resolved == null ? null : {root: resolved.root, fields: resolved.fields};
				};
				if (path == null || path.fields.length != 1)
					throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
						'$name requires a known direct-field key path', span));
				var declaration = classOf(session, path.root, name, span), field = path.fields[0].field.name;
				requireDiffable(session, declaration, name, span);
				var fields = maskedFields(session, declaration, name, span);
				for (index in 0...fields.length)
					if (fields[index].name == field) return IntegerLiteral(1 << index, span);
				throw new InternalError("Resolved key path field is absent from Diffable layout");
			case "all":
				expectArguments(name, arguments, 0, span);
				if (typeArgument == null)
					throw new CompileError(new Diagnostic(DiagnosticCode.CALL_FORM,
						'$name takes the type as a type argument: Diff.all<T>()', span));
				var declaration = classOf(session, typeArgument, name, span);
				requireDiffable(session, declaration, name, span);
				var count = maskedFields(session, declaration, name, span).length;
				return IntegerLiteral(count >= 32 ? -1 : (1 << count) - 1, span);
			case "copy":
				expectArguments(name, arguments, 1, span);
				var type = typeOf(arguments[0]), declaration = classOf(session, type, name, span);
				if (session.relations.isStruct(type))
					fail(DiagnosticCode.VALUE_CONVERSION,
						'$name is unnecessary for struct "${declaration.name}"; bind the value to a local to copy it',
						span);
				if (declaration.typeParameters.length > 0)
					fail(DiagnosticCode.VALUE_CONVERSION,
						'$name does not support generic class "${compiler.semantic.SemanticSignature.display(type)}"',
						span);
				var source = hold(session, "copy-source"),
					result = hold(session, "copy-result"),
					statements:Array<AstStatement> = [
						TemporaryDeclaration(source, null, arguments[0], span),
						TemporaryDeclaration(result, null, synthesized(New(declaration.name, [], span), span), span)
					];
				for (entry in conformanceFields(session, type)) {
					var field = entry.field;
					if (!isWritable(field))
						fail(DiagnosticCode.VALUE_CONVERSION,
							'$name cannot copy immutable field "${field.name}" of "${compiler.semantic.SemanticSignature.display(type)}"',
							span);
					statements.push(synthesizedStatement(FieldAssignment(TemporaryVariable(result, span), field.name,
						Member(TemporaryVariable(source, span), field.name, span), span), span));
				}
				return BlockExpression(statements, TemporaryVariable(result, span), span);
			case "mask":
				expectArguments(name, arguments, 2, span);
				sameValueType(name, arguments, 2, typeOf, span);
				// The left value is read where it is only when the right one is too: evaluating the right one could change it.
				var rightInPlace = readsInPlace(arguments[1]),
					declaration = classOf(session, typeOf(arguments[0]), name, span),
					statements:Array<AstStatement> = [],
					left = read(session, "left", arguments[0], rightInPlace && readsInPlace(arguments[0]), statements,
						span),
					right = read(session, "right", arguments[1], rightInPlace, statements, span),
					mask = hold(session, "mask"),
					fields = maskedFields(session, declaration, name, span);
				statements.push(TemporaryDeclaration(mask, IntType, IntegerLiteral(0, span), span));
				for (index in 0...fields.length)
					statements.push(If(differs(left, right, fields[index].name, span),
						[TemporaryAssignment(mask,
						BitOr(TemporaryVariable(mask, span), IntegerLiteral(1 << index, span), span), span)],
						[], span));
				return BlockExpression(statements, TemporaryVariable(mask, span), span);
			case "apply":
				expectArguments(name, arguments, 3, span);
				sameValueType(name, arguments, 3, typeOf, span);
				// Each field of the target is written only from the same field of `after`, after it was compared, so the values
				// read in place may be the target itself. `before` is read in place only when `after` is too.
				var afterInPlace = readsInPlace(arguments[2]),
					declaration = classOf(session, typeOf(arguments[0]), name, span),
					target = hold(session, "target"),
					statements:Array<AstStatement> = [
						TemporaryDeclaration(target, null, Call("$value.place", [arguments[0]], span), span)
					],
					before = read(session, "before", arguments[1], afterInPlace && readsInPlace(arguments[1]),
						statements, span),
					after = read(session, "after", arguments[2], afterInPlace, statements, span),
					mask = hold(session, "mask"),
					fields = maskedFields(session, declaration, name, span);
				statements.push(TemporaryDeclaration(mask, IntType, IntegerLiteral(0, span), span));
				for (index in 0...fields.length) {
					var field = fields[index];
					if (!isWritable(field))
						fail(DiagnosticCode.VALUE_CONVERSION,
							'$name cannot assign immutable field "${field.name}" of "${declaration.name}"',
							span);
					statements.push(If(differs(before, after, field.name, span), [
						synthesizedStatement(FieldAssignment(TemporaryVariable(target, span), field.name,
							Member(after, field.name, span), span), span),
						TemporaryAssignment(mask,
							BitOr(TemporaryVariable(mask, span), IntegerLiteral(1 << index, span), span), span)
					], [], span));
				}
				return BlockExpression(statements, TemporaryVariable(mask, span), span);
			case "assign":
				expectArguments(name, arguments, 3, span);
				sameValueType(name, arguments, 2, typeOf, span);
				// Each field of the target is written only from the same field of the source, so the source read in place may
				// be the target itself. It is read in place only when the mask that follows it is a literal or a stored value.
				var maskRunsNothing = arguments[2].match(IntegerLiteral(_, _)) || readsInPlace(arguments[2]),
					declaration = classOf(session, typeOf(arguments[0]), name, span),
					target = hold(session, "target"),
					statements:Array<AstStatement> = [
						TemporaryDeclaration(target, null, Call("$value.place", [arguments[0]], span), span)
					],
					source = read(session, "source", arguments[1], maskRunsNothing && readsInPlace(arguments[1]),
						statements, span),
					mask = hold(session, "mask"),
					fields = maskedFields(session, declaration, name, span);
				statements.push(TemporaryDeclaration(mask, IntType, arguments[2], span));
				for (index in 0...fields.length) {
					var field = fields[index];
					if (!isWritable(field))
						fail(DiagnosticCode.VALUE_CONVERSION,
							'$name cannot assign immutable field "${field.name}" of "${declaration.name}"',
							span);
					var selected = NotEqual(BitAnd(TemporaryVariable(mask, span), IntegerLiteral(1 << index, span),
						span),
						IntegerLiteral(0, span), span);
					statements.push(If(selected, [
						synthesizedStatement(FieldAssignment(TemporaryVariable(target, span), field.name,
							Member(source, field.name, span), span), span)
					], [], span));
				}
				return BlockExpression(statements, TemporaryVariable(mask, span), span);
			default:
				throw new CompileError(Diagnostic.unresolved(DiagnosticCode.DECLARATION_OR_MODIFIER,
					UnresolvedNameKind.WantedFunction, name, span));
		}
	}

	public static function storedFields(declaration:AstClass):Array<AstField>
		return [for (field in declaration.fields) if (!field.isStatic && hasStoredField(field)) field];

	/** Walk base fields first and substitute type arguments at each inheritance step. */
	public static function conformanceFields(session:TypingSession, type:CompilerType):Array<ConformanceField> {
		var result:Array<ConformanceField> = [];
		function collect(current:CompilerType):Void {
			switch current {
				case TInstance(NominalKind.Class, name, arguments):
					var declaration = session.classDecls.getById(name.symbol);
					if (declaration == null) throw new InternalError('Missing value type declaration "$name"');
					var substitutions:Map<String, CompilerType> = [];
					for (index in 0...declaration.typeParameters.length) {
						var parameter = declaration.typeParameters[index],
							argument = index < arguments.length ? arguments[index] : TTypeParameter(name, parameter);
						substitutions.set(parameter, argument);
						substitutions.set(name + "." + parameter, argument);
					}
					if (declaration.base != null)
						collect(session.declarations.resolve(declaration.base, declaration.span, substitutions));
					for (field in storedFields(declaration))
						result.push({
							declaration: declaration,
							field: field,
							type: session.declarations.types.fieldType(name.name, field, substitutions)
						});
				default: throw new InternalError('Expected a class in value conformance traversal: $current');
			}
		}
		collect(type);
		return result;
	}

	/** Resolve the closest handwritten conformance method with its instantiated owner type. */
	public static function conformanceMethod(session:TypingSession, type:CompilerType,
			methodName:String):Null<ConformanceMethod> {
		return switch type {
			case TInstance(NominalKind.Class, name, arguments):
				var declaration = session.classDecls.getById(name.symbol);
				if (declaration == null) throw new InternalError('Missing value type declaration "$name"');
				var found:Null<AstFunction> = null;
				for (method in declaration.methods) if (method.name == methodName) {
					found = method;
					break;
				}
				if (found != null) {
					declaration: declaration, method: found, type: type
				};
				else {
					var base = declaration.base;
					if (base == null) null;
					else {
						var substitutions:Map<String, CompilerType> = [];
						for (index in 0...declaration.typeParameters.length) {
							var parameter = declaration.typeParameters[index],
								argument = index < arguments.length ? arguments[index] : TTypeParameter(name,
									parameter);
							substitutions.set(parameter, argument);
							substitutions.set(name + "." + parameter, argument);
						}
						conformanceMethod(session,
							session.declarations.resolve(base, declaration.span, substitutions), methodName);
					}
				}
			default: null;
		};
	}

	public static function hasStoredField(field:AstField):Bool {
		if (hasDirectAccess(field.readAccess) || hasDirectAccess(field.writeAccess))
			return true;
		for (metadata in field.metadata)
			if (metadata.name == "isVar")
				return true;
		return false;
	}

	static function hasDirectAccess(access:Null<compiler.syntax.Ast.AstFieldAccess>):Bool
		return switch access {
			case GetAccess, SetAccess, NeverAccess: false;
			default: true;
		};

	public static function isWritable(field:AstField):Bool {
		if (field.isFinal)
			return false;
		return switch field.writeAccess {
			case GetAccess, NeverAccess: false;
			default: true;
		};
	}

	static function maskedFields(session:TypingSession, declaration:AstClass, name:String,
			span:SourceSpan):Array<AstField> {
		var type = TInstance(NominalKind.Class, DeclarationId.of(declaration.name),
			[for (parameter in declaration.typeParameters) TTypeParameter(DeclarationId.of(declaration.name),
			parameter)]),
			fields = [for (entry in conformanceFields(session, type)) entry.field];
		if (fields.length > 32)
			fail(DiagnosticCode.VALUE_CONVERSION,
				'$name supports at most 32 fields; "${declaration.name}" has ${fields.length}', span);
		return fields;
	}

	static function classOf(session:TypingSession, type:CompilerType, name:String, span:SourceSpan):AstClass {
		var className = switch type {
			case TInstance(NominalKind.Class, className,
				_) if (DeclaredConformance.has(session, type, StdlibNames.DIFFABLE)): className;
			default:
				fail(DiagnosticCode.VALUE_CONVERSION,
					'$name requires Diffable conformance for "${compiler.semantic.SemanticSignature.display(type)}"',
					span);
				DeclarationId.of("");
		};
		return classNamed(session, className.name, span);
	}

	static function requireDiffable(session:TypingSession, declaration:AstClass, name:String, span:SourceSpan):Void {
		var type = TInstance(NominalKind.Class, DeclarationId.of(declaration.name), []);
		if (!DeclaredConformance.has(session, type, StdlibNames.DIFFABLE))
			fail(DiagnosticCode.VALUE_CONVERSION, '$name requires Diffable conformance for "${declaration.name}"',
				span);
	}

	static function classNamed(session:TypingSession, name:String, span:SourceSpan):AstClass {
		var declaration = session.classDecls.get(name);
		if (declaration == null)
			throw new CompileError(Diagnostic.unresolved(DiagnosticCode.DECLARATION_OR_MODIFIER,
				UnresolvedNameKind.WantedClass, name, span));
		return declaration;
	}

	/**
	 * The first `count` arguments are values of one type: the operation's fields are that type's, and a value of another
	 * type with fields of the same names would otherwise pass by name.
	 */
	static function sameValueType(name:String, arguments:Array<AstExpression>, count:Int,
			typeOf:(AstExpression) -> CompilerType,
			span:SourceSpan):Void {
		var first = typeOf(arguments[0]);
		for (index in 1...count) {
			var other = typeOf(arguments[index]);
			if (!compiler.types.TypeRelations.equals(compiler.types.Monomorphs.follow(first),
				compiler.types.Monomorphs.follow(other)))
				fail(DiagnosticCode.VALUE_CONVERSION,
					'$name takes values of one type: "${compiler.semantic.SemanticSignature.display(first)}" and "${compiler.semantic.SemanticSignature.display(other)}" differ',
					span);
		}
	}

	static function expectArguments(name:String, arguments:Array<AstExpression>, count:Int, span:SourceSpan):Void
		if (arguments.length != count)
			fail(DiagnosticCode.CALL_FORM,
				'Function "$name" expects $count argument${count == 1 ? "" : "s"}, got ${arguments.length}',
				span);

	static function differs(left:AstExpression, right:AstExpression, field:String, span:SourceSpan):AstExpression
		return synthesized(NotEqual(Member(left, field, span), Member(right, field, span), span), span);

	/**
	 * The expression that reads `value` while its fields are compared: `value` itself where it reads in place, or a
	 * temporary holding it, declared in `statements`. A struct copied to a temporary boxes, and its fields are only read.
	 */
	static function read(session:TypingSession, purpose:String, value:AstExpression, inPlace:Bool,
			statements:Array<AstStatement>, span:SourceSpan):AstExpression {
		if (inPlace) return value;
		var local = hold(session, purpose);
		statements.push(TemporaryDeclaration(local, null, value, span));
		return TemporaryVariable(local, span);
	}

	/**
	 * Whether the typed `id` reads a value where it is stored, so reading it again reads the same value and runs nothing: a
	 * local, or a stored field of one, through any number of fields. A getter or a call does not.
	 */
	public static function readsInPlaceId(builder:compiler.types.TypedBody.TypedBodyBuilder,
			id:compiler.types.TypedBody.TypedExprId):Bool
		return switch builder.exprKindAt(id) {
			case KLocal | KCaptured: true;
			case KField: readsInPlaceId(builder, builder.exprArg0At(id));
			default: false;
		};

	/** A temporary, named by its ordinal in the function being typed, so the same source gives the same name in any session. */
	static function hold(session:TypingSession, purpose:String):TemporaryLocal
		return session.numberedTemporary('$' + 'diff:$purpose:');

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		BodyTyper.fail(code, message, span);

	/**
	 * An access this expansion makes to a member of the value's own class, which may be private: the conformance reads and writes
	 * every stored field, as the class's own code would (`MemberAccess`). The caller's arguments are bound to locals before, so they
	 * keep the caller's access.
	 */
	static function synthesized(expression:AstExpression, span:SourceSpan):AstExpression
		return AnnotatedExpression(PrivateAccess, expression, span);

	static function synthesizedStatement(statement:AstStatement, span:SourceSpan):AstStatement
		return AnnotatedStatement(PrivateAccess, statement, span);

}
