package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.TemporaryLocal;
import compiler.syntax.AstExprList;
import compiler.syntax.AstPredicates;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedArgument;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.analysis.Scope;
import compiler.types.typing.HelperRequests.EqualityRequest;
import compiler.types.typing.calls.CallArguments;

/**
 * The part of Haxe's `Type` API that makes objects (the rest is ordinary code in `Type`, over `Class<T>` and `Enum<T>`):
 * `createInstance` and `createEmptyInstance`, intrinsics `Type` declares without a body (`StdlibNames.TYPE_CREATE_INSTANCE`):
 * the typer expands each call. On a class named where they are called (`Type.createInstance(Child, [1])`, with the arguments
 * an array literal) they are the construction, which needs no descriptor. On a class held as a value they are a call of
 * `runtime.ClassOf`'s functions of the same names, whose natives (`CREATE_NATIVE`, `CREATE_EMPTY_NATIVE`) call the class's
 * **creator**: a helper per class, `(arguments) -> Dynamic` or `() -> Dynamic`, typed from the same construction, that the
 * native reaches through the class's descriptor (docs/design/TYPE_VALUES.md, phase 3). Being expanded, a call on a named
 * class reaches no body of `runtime.ClassOf`, so it types no creator.
 */
@:nullSafety(Strict)
class TypeReflection {
	/** The creator that runs a class's constructor on `Dynamic` arguments (`Type.createInstance`). */
	public static inline final CREATE_PREFIX = "$class-create:";

	/** The creator that makes a class's object without running its constructor (`Type.createEmptyInstance`). */
	public static inline final CREATE_EMPTY_PREFIX = "$class-create-empty:";

	/** What a call on a class held as a value is, the `runtime.ClassOf` function of the intrinsic's signature. */
	public static inline final CREATE_INSTANCE = "runtime.ClassOf.createInstance";

	public static inline final CREATE_EMPTY_INSTANCE = "runtime.ClassOf.createEmptyInstance";

	/**
	 * The natives that make an object of a class held as a value. Typed code that calls one asks for that creator of every class
	 * of the program (`requestCreators`): a program that reaches neither types no creator.
	 */
	public static inline final CREATE_NATIVE = "runtime.ClassOf.nativeCreate";

	public static inline final CREATE_EMPTY_NATIVE = "runtime.ClassOf.nativeCreateEmpty";

	/** Whether the call of `name` is one expanded here. */
	public static function handles(name:String):Bool
		return name == StdlibNames.TYPE_CREATE_INSTANCE || name == StdlibNames.TYPE_CREATE_EMPTY_INSTANCE;

	/**
	 * The call of the `Type` function `name`: the construction on the class its first argument names, with `createInstance`'s
	 * arguments an array literal; else the call of `runtime.ClassOf`'s function of that name, on the class as a value.
	 * `typeExpression` types an expression it is written out as, and `typeHeld` the call as one of the function it names.
	 */
	public static function typeId(session:TypingSession, b:compiler.types.TypedBody.TypedBodyBuilder, name:String,
			arguments:AstExprList, span:SourceSpan, typeExpression:AstExpression->compiler.types.TypedBody.TypedExprId,
			typeHeld:String->compiler.types.TypedBody.TypedExprId):compiler.types.TypedBody.TypedExprId {
		var instance = name == StdlibNames.TYPE_CREATE_INSTANCE, expected = instance ? 2 : 1;
		if (arguments.length != expected)
			fail(DiagnosticCode.CALL_FORM,
				'Function "$name" expects $expected argument${expected == 1 ? "" : "s"}, got ${arguments.length}',
				span);
		var held = instance ? CREATE_INSTANCE : CREATE_EMPTY_INSTANCE,
			className = namedClass(session, arguments.syntax(0));
		if (className == null)
			return typeHeld(held);
		if (instance)
			return switch arguments.syntax(1) {
				case ArrayLiteral(values, _): typeExpression(New(className, values, span));
				default: typeHeld(held);
			};
		var declaration = session.classDecls.required(className);
		// A generic class named has no type arguments to make its object at: as a value, it is made at `Dynamic` ones.
		if (declaration.typeParameters.length > 0)
			return typeHeld(held);
		// The object is made without running its constructor, so its variables hold their type's default, null for a
		// reference: a field is never-null only where every object of the class is constructed (`IrNonNullFields`).
		session.nullSafety.checkCreateEmptyInstance(className, span);
		return b.emitNewIds(className, false, 0, 0,
			TInstance(NominalKind.Class, DeclarationId.of(className), []),
			span);
	}

	/** The class `value` names, a declared class; null for anything else. */
	static function namedClass(session:TypingSession, value:AstExpression):Null<String>
		return switch value {
			case Variable(name, _) if (session.hasClass(name)): name;
			default: null;
		};

	/**
	 * The type the creator of the class `declaration` is made for, and the IR finds it by (`creatorName`): the class at `Dynamic`
	 * arguments, as one creator serves every `Class<T>` of the declaration.
	 */
	public static function creatorType(declaration:String, arity:Int):CompilerType
		return TInstance(NominalKind.Class, DeclarationId.of(declaration), [for (_ in 0...arity) TDynamic]);

	/** The name of the creator made for `type` (`creatorType`), running the constructor or, when `empty`, not. */
	public static function creatorName(type:CompilerType, empty:Bool):String
		return HelperNames.nameOf(empty ? CREATE_EMPTY_PREFIX : CREATE_PREFIX, type);

	/**
	 * Requests the creator (or, when `empty`, the empty creator) of every class of the program that makes objects (`makesObjects`):
	 * what the native the call of which is being typed calls on the descriptor it is given. Any class the program has can be the
	 * one held, and only the program's descriptors tell which are (`IrTypeDescriptors`), so it asks for them all and reads the
	 * program's classes as a whole: a warm build types the caller again, and asks again, once one is added or removed, and the
	 * dispatch the IR makes calls only the creators of the classes with a descriptor.
	 */
	public static function requestCreators(session:TypingSession, span:SourceSpan, empty:Bool):Void {
		var made = [
			for (name => declaration in session.classDecls.readAll())
				if (makesObjects(session, name, declaration)) {name: name, arity: declaration.typeParameters.length}
		];
		made.sort((left, right) -> Reflect.compare(left.name, right.name));
		for (entry in made) {
			var type = creatorType(entry.name, entry.arity);
			session.requestHelper(ClassCreatorHelper(session.helperNames.named(empty
				? CREATE_EMPTY_PREFIX : CREATE_PREFIX,
				type), {
					type: type,
					span: span
				}));
		}
	}

	/**
	 * Whether the class `name` has objects a creator can make: a class with a constructor that is no extern, abstract or value
	 * class (a value has no identity to hold), not a representation of the `runtime` package, and whose type parameters accept
	 * `Dynamic`, which a held generic class is made at.
	 */
	static function makesObjects(session:TypingSession, name:String, declaration:AstClass):Bool
		return declaration.isExtern != true && declaration.isAbstract != true && declaration.isStruct != true
			&& !StringTools.startsWith(name, "runtime.") && (declaration.typeConstraints ?? []).length == 0
			&& session.hasSignature(name + ".new");

	public static function generate(session:TypingSession, typer:BodyTyper):Array<TypedFunction> {
		var generated:Map<String, TypedFunction> = [];
		while (true) {
			var requests = session.programOutput.requests.byKind().classCreators,
				pending = [for (name in requests.keys()) if (!generated.exists(name)) name];
			if (pending.length == 0)
				break;
			pending.sort(Reflect.compare);
			for (name in pending) {
				var request = requests.get(name);
				if (request == null)
					throw new InternalError('Missing class creator request "$name"');
				var kept = session.keptHelper(name, session.helperSpan(request.type, request.span));
				if (kept != null) {
					generated.set(name, kept);
					continue;
				}
				var context = session.enterHelperBody(name, request.type, "$class-creation");
				try {
					generated.set(name,
						creatorFunction(session, typer, request, StringTools.startsWith(name, CREATE_EMPTY_PREFIX)));
					session.leaveBody(context);
				} catch (error:haxe.Exception) {
					session.leaveBody(context);
					throw error;
				}
			}
		}
		var names = [for (name in generated.keys()) name];
		names.sort(Reflect.compare);
		var result:Array<TypedFunction> = [];
		for (name in names) {
			var fn = generated.get(name);
			if (fn != null)
				result.push(fn);
		}
		return result;
	}

	/**
	 * The creator of the class `req.type` (`creatorType`): `(arguments) -> Dynamic`, the object its constructor makes of
	 * `arguments`, as `new` on the class named makes it from `Dynamic` values, throwing for a count the constructor does not take;
	 * or, when `empty`, `() -> Dynamic`, the object made without running it, as `createEmptyInstance` on the class named makes it.
	 */
	static function creatorFunction(session:TypingSession, typer:BodyTyper, req:EqualityRequest,
			empty:Bool):TypedFunction {
		var type = req.type,
			span = session.helperSpan(type, req.span),
			declaration = switch type {
				case TInstance(NominalKind.Class, name, _): name.name;
				default: throw new InternalError("A class creator of a type that is no class");
			},
				scope = new Scope(),
				arguments:Array<TypedArgument> = [],
				b = new compiler.types.TypedBody.TypedBodyBuilder();
		// Its syntax is the typer's own, which reads no source local: its names are the class's.
		session.currentContext.resolution = compiler.types.analysis.BodyResolution.empty();
		b.begin();
		var valueId:compiler.types.TypedBody.TypedExprId;
		if (empty) {
			var parameters = session.classDecls.required(declaration).typeParameters;
			ConversionResolver.recordTypeParameterInstantiations(session, declaration, parameters,
				[for (parameter in parameters) parameter => TDynamic]);
			valueId = b.emitNewIds(declaration, false, 0, 0, type, span);
		} else {
			var given = session.temporary("$class-create:arguments"),
				givenType = TArray(TDynamic),
				binding = scope.define(given.name, givenType, span, true, null, false, null, given);
			arguments.push({local: binding.local, type: givenType});
			valueId = typer.withBuilder(b,
				() -> typer.typeExpressionId(construction(session, declaration, given, span), scope, TDynamic));
		}
		var coercedId = typer.withBuilder(b,
			() -> typer.coerceId(valueId, TDynamic, "created object", DiagnosticCode.ASSIGNMENT_OR_BINDING)),
			rootMark = b.markStmts();
		b.pushStmt(b.emitReturnId(coercedId, span));
		var rootCount = b.stmtStack.length - rootMark,
			finished = b.finishForSession(b.commitStmts(rootMark), rootCount, session.keepsCheckedBodies);
		return {
			name: session.helperNames.named(empty ? CREATE_EMPTY_PREFIX : CREATE_PREFIX, type),
			role: ProviderFunction(type, empty ? ReflectConstructEmpty : ReflectConstruct),
			origin: HelperRequests.subjectOrigin(req.type),
			originKind: Helper,
			typeArguments: null,
			owner: null,
			isStatic: true,
			isConstructor: false,
			arguments: arguments,
			result: TDynamic,
			statements: finished.statements,
			body: finished.body,
			cells: [],
			cellCaptures: [],
			span: span
		};
	}

	/**
	 * `new` of the class `className` on the arguments held by `given`: one construction per count of arguments its constructor
	 * takes, from its required ones to all but a trailing source location and a rest argument, each argument read from `given`;
	 * any other count throws. A generic class is made at `Dynamic` arguments, and a private constructor is called as a public one.
	 */
	static function construction(session:TypingSession, className:String, given:TemporaryLocal,
			span:SourceSpan):AstExpression {
		var constructor = session.signatureOf(className + ".new"),
			parameters = session.classDecls.required(className).typeParameters,
			made:AstType = AppliedType(className, [for (_ in parameters) NamedType("Dynamic")]);
		if (constructor == null)
			throw new InternalError('A creator of class "$className", which has no constructor');
		var declared = constructor.arguments, most = declared.length;
		for (index in 0...declared.length)
			if (isRest(declared[index].type)) {
				most = index;
				break;
			}
		while (most > 0 && CallArguments.isSourceLocationParameter(declared[most - 1]))
			most--;
		var least = most;
		while (least > 0 && AstPredicates.isOptionalArgument(declared[least - 1]))
			least--;
		var length = Member(TemporaryVariable(given, span), "length", span),
			chosen:AstExpression = ThrowExpression(Add(StringLiteral('Invalid number of arguments for new $className: ',
				span), length, span), span);
		var count = most + 1;
		while (--count >= least) {
			var call = New(className, [
				for (index in 0...count)
					Index(TemporaryVariable(given, span), IntegerLiteral(index, span), span)
			], span);
			// As Haxe's `Type.createInstance` does, a private constructor makes its objects too.
			chosen = Conditional(Equal(length, IntegerLiteral(count, span), span),
				AnnotatedExpression(PrivateAccess, parameters.length == 0 ? call : CheckType(call, made, span), span),
				chosen, span);
		}
		return chosen;
	}

	static function isRest(type:AstType):Bool
		return switch type {
			case AppliedType(name, _): name == StdlibNames.REST || name == "Rest";
			default: false;
		};

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
