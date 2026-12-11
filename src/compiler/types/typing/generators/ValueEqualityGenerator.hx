package compiler.types.typing.generators;

import compiler.core.InternalError;
import compiler.core.Provides;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.typing.HelperRequests.EqualityRequest;
import compiler.types.typing.HelperRequests.HelperRequest;
import compiler.types.typing.HelperNames;
import compiler.types.typing.ValueCopy;
import compiler.types.typing.DeclaredConformance;
import compiler.types.typing.TypingSession;
import compiler.types.typing.HelperRequests;
import compiler.types.typing.DiffIntrinsics;
import compiler.types.typing.AnonymousTypeRegistry;

/** Fieldwise declared equality, including nested value helpers. */
class ValueEqualityGenerator {
	public static inline final PREFIX = "$value$equality:";

	public static function equalsName(type:CompilerType):String
		return HelperNames.nameOf(PREFIX, type);

	/**
	 * Requests the helper comparing values of `type`, and returns the type it is keyed by: `type` with the literal structures it
	 * reaches closed, since the helper is a unit of its own, as the body being typed represents it (`TypingSession.helperType`).
	 * Name the helper from that type.
	 */
	public static function request(session:TypingSession, type:CompilerType, origin:String,
			span:SourceSpan):CompilerType {
		type = erasedStructs(session, session.helperType(type));
		var name = session.helperNames.named(PREFIX, type);
		session.requestHelper(ValueEqualityHelper(name, {type: type, origin: origin, span: span}));
		return type;
	}

	/**
	 * A generic struct has one layout for every instantiation, its fields of a type parameter holding Dynamic values
	 * (docs/design/STRUCTS.md), and a Dynamic comparison finds a value's equality by that runtime type alone. So it has
	 * one equality, at its erased instantiation, every type argument Dynamic: a helper per instantiation would be
	 * found for the others' values too, and cast their fields to the wrong type.
	 */
	static function erasedStructs(session:TypingSession, type:CompilerType):CompilerType
		return switch type {
			case TInstance(NominalKind.Class, name,
				arguments) if (arguments.length > 0 && session.relations.isStruct(type)):
				TInstance(NominalKind.Class, name, [for (_ in arguments) TDynamic]);
			case TNullable(element): TNullable(erasedStructs(session, element));
			default: type;
		};

	/** Field comparisons may request nested value helpers. Process new requests until no more are needed. */
	/**
	 * Requests the helper comparing values of `type` and returns its name, for a call of it: once the type variables `type`
	 * mentions are filled (`MonomorphFrames.knownName`), so the helper is the one for the type the values end with.
	 */
	public static function requestName(session:TypingSession, type:CompilerType, origin:String, span:SourceSpan):String
		return session.monomorphs.knownName(type,
			known -> session.helperNames.named(PREFIX, request(session, known, origin, span)));

	public static function generate(session:TypingSession,
			compare:(TypedExpression, TypedExpression, SourceSpan) -> TypedExpression):Array<TypedFunction> {
		var generated:Map<String, TypedFunction> = [];
		// Discover the full helper graph from source requests before typing any generated helper. This gives nested
		// helpers the origin of a real caller, so they are emitted into that caller's module and remain traceable when
		// incremental compilation prunes the generated module graph.
		var roots = [for (name in session.programOutput.requests.byKind().valueEqualities.keys()) name];
		roots.sort(Reflect.compare);
		var seen:Map<String, Bool> = [];
		for (name in roots) {
			var root = session.programOutput.requests.byKind().valueEqualities.get(name);
			if (root != null)
				collect(session, root.type, root, session.programOutput.requests, seen);
		}
		while (true) {
			var pending = [
				for (name in session.programOutput.requests.byKind().valueEqualities.keys())
					if (!generated.exists(name)) name
			];
			if (pending.length == 0)
				break;
			pending.sort(Reflect.compare);
			for (name in pending) {
				var requested = session.programOutput.requests.byKind().valueEqualities.get(name);
				if (requested == null)
					throw new InternalError('Missing value equality request "$name"');
				var kept = session.keptHelper(name, requested.origin,
					session.helperSpan(requested.type, requested.span));
				if (kept != null) {
					generated.set(name, kept);
					continue;
				}
				// Helpers can originate in a lambda after its typing context has already been popped.
				var context = session.enterHelperBody(name, requested.origin, "$value-equality");
				try {
					generated.set(name, compareFunction(session, requested, compare));
					session.leaveBody(context);
				} catch (error:haxe.Exception) {
					session.leaveBody(context);
					throw error;
				}
			}
		}
		var names = [for (name in generated.keys()) name];
		names.sort(Reflect.compare);
		return [for (name in names) generated.get(name)];
	}

	static function collect(session:TypingSession, type:CompilerType, root:EqualityRequest,
			requests:HelperRequests,
			seen:Map<String, Bool>):Void {
		var name = session.helperNames.named(PREFIX, type);
		if (seen.exists(name))
			return;
		seen.set(name, true);
		switch type {
			case TAbstract(_, _, representation) if (DeclaredConformance.usesEquality(session, representation)):
				requests.add(ValueEqualityHelper(name, {type: type, origin: root.origin, span: root.span}));
				collect(session, representation, root, requests, seen);
			case TNullable(element) if (DeclaredConformance.has(session, element, StdlibNames.EQUATABLE)
				|| DeclaredConformance.usesEquality(session, element)):
				requests.add(ValueEqualityHelper(name, {type: type, origin: root.origin, span: root.span}));
				collect(session, element, root, requests, seen);
			case TArray(element) if (DeclaredConformance.supportsEquality(session, element)):
				requests.add(ValueEqualityHelper(name, {type: type, origin: root.origin, span: root.span}));
				if (needsHelper(session, element))
					collect(session, element, root, requests, seen);
			case TAnonymous(_, fields) if (DeclaredConformance.supportsEquality(session, type)):
				requests.add(ValueEqualityHelper(name, {type: type, origin: root.origin, span: root.span}));
				for (field in fields)
					if (needsHelper(session, field.type))
						collect(session, field.type, root, requests, seen);
			case TInstance(NominalKind.Interface, _, _) if (DeclaredConformance.isEquatableInterface(session, type)):
				requests.add(ValueEqualityHelper(name, {type: type, origin: root.origin, span: root.span}));
			case TInstance(NominalKind.Class, className, _)
				if (session.relations.isStruct(type) && DeclaredConformance.has(session, type, StdlibNames.EQUATABLE)):
				var declaration = session.classDecls.getById(className.symbol);
				if (declaration == null)
					throw new InternalError('Missing value type declaration "$className"');
				requests.add(ValueEqualityHelper(name, {type: type, origin: root.origin, span: root.span}));
				if (DiffIntrinsics.conformanceMethod(session, type, "equals") == null) {
					for (entry in DiffIntrinsics.conformanceFields(session, type)) {
						var fieldType = entry.type;
						if (needsHelper(session, fieldType))
							collect(session, fieldType, root, requests, seen);
					}
				}
			default:
		}
	}

	static function needsHelper(session:TypingSession, type:CompilerType):Bool
		return switch type {
			case TKeyPath(_, _, _): true;
			case TAbstract(_, _, representation): DeclaredConformance.usesEquality(session, representation);
			case TNullable(element): DeclaredConformance.has(session, element, StdlibNames.EQUATABLE)
				|| DeclaredConformance.usesEquality(session, element);
			case TArray(element): DeclaredConformance.supportsEquality(session, element);
			case TAnonymous(_, _): DeclaredConformance.supportsEquality(session, type);
			case TInstance(NominalKind.Class, _, _): session.relations.isStruct(type)
				&& DeclaredConformance.has(session, type, StdlibNames.EQUATABLE);
			case TInstance(NominalKind.Interface, _, _): DeclaredConformance.isEquatableInterface(session, type);
			default: false;
		};

	static function compareValue(session:TypingSession, left:TypedExpression, right:TypedExpression, span:SourceSpan,
			compare:(TypedExpression, TypedExpression, SourceSpan) -> TypedExpression):TypedExpression {
		if (DeclaredConformance.usesEquality(session, left.type)) {
			request(session, left.type, session.currentContext.name, span);
			return new TypedExpression(TCall(session.helperNames.named(PREFIX, left.type), [left, right]), TBool, span);
		}
		return compare(left, right, span);
	}

	static function compareFunction(session:TypingSession, request:EqualityRequest,
			compare:(TypedExpression, TypedExpression, SourceSpan) -> TypedExpression):TypedFunction {
		var leftLocal = new TypedLocal("left");
		var rightLocal = new TypedLocal("right");
		var type = request.type,
			span = session.helperSpan(type, request.span),
			left = new TypedExpression(TLocal(leftLocal), type, span),
			right = new TypedExpression(TLocal(rightLocal), type, span),
			statements:Array<TypedStatement> = [];
		switch type {
			case TAbstract(_, _, representation):
				var leftValue = new TypedExpression(TCast(left), representation, span),
					rightValue = new TypedExpression(TCast(right), representation, span);
				statements.push(TReturn(compareValue(session, leftValue, rightValue, span, compare), span));
			case TKeyPath(_, _, _):
				new AnonymousTypeRegistry(session).register(type);
				statements.push(TReturn(compare(new TypedExpression(TField(left, "$key"), TString, span),
					new TypedExpression(TField(right, "$key"), TString, span), span), span));
			case TNullable(element) if (DeclaredConformance.has(session, element, StdlibNames.EQUATABLE)
				|| DeclaredConformance.usesEquality(session, element)):
				var nil = new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)), type,
					span),
					leftAbsent = new TypedExpression(TEqual(left, nil), TBool, span),
					rightAbsent = new TypedExpression(TEqual(right, nil), TBool, span),
					leftValue = new TypedExpression(TCast(left), element, span),
					rightValue = new TypedExpression(TCast(right), element, span);
				statements.push(TIf(leftAbsent, [TReturn(rightAbsent, span)], [], span));
				statements.push(TIf(rightAbsent, [TReturn(new TypedExpression(TBoolLiteral(false), TBool, span), span)],
					[], span));
				statements.push(TReturn(compareValue(session, leftValue, rightValue, span, compare), span));
			case TArray(element) if (DeclaredConformance.supportsEquality(session, element)):
				var nil = new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)), type,
					span),
					leftAbsent = new TypedExpression(TEqual(left, nil), TBool, span),
					rightAbsent = new TypedExpression(TEqual(right, nil), TBool, span),
					leftLength = new TypedExpression(TArrayLength(left), TInt, span),
					rightLength = new TypedExpression(TArrayLength(right), TInt, span),
					indexLocal = new TypedLocal("$array-equality-index"),
					index = new TypedExpression(TLocal(indexLocal), TInt, span),
					leftElement = new TypedExpression(TIndex(left, index), element, span),
					rightElement = new TypedExpression(TIndex(right, index), element, span),
					comparison = compareValue(session, leftElement, rightElement, span, compare);
				statements.push(TIf(leftAbsent, [TReturn(rightAbsent, span)], [], span));
				statements.push(TIf(rightAbsent, [TReturn(new TypedExpression(TBoolLiteral(false), TBool, span), span)],
					[], span));
				statements.push(TIf(new TypedExpression(TNot(new TypedExpression(TEqual(leftLength, rightLength), TBool,
					span)), TBool, span),
					[TReturn(new TypedExpression(TBoolLiteral(false), TBool, span), span)], [], span));
				statements.push(TVar(indexLocal,
					new TypedExpression(TIntLiteral(0), TInt, span), span));
				statements.push(TWhile(new TypedExpression(TLess(index, leftLength), TBool, span), [
					TIf(new TypedExpression(TNot(comparison), TBool, span),
						[TReturn(new TypedExpression(TBoolLiteral(false), TBool, span), span)], [], span),
					TAssign(indexLocal, new TypedExpression(TAdd(index,
						new TypedExpression(TIntLiteral(1), TInt, span)), TInt, span), span)
				], span));
				statements.push(TReturn(new TypedExpression(TBoolLiteral(true), TBool, span), span));
			case TAnonymous(_, fields) if (DeclaredConformance.supportsEquality(session, type)):
				new AnonymousTypeRegistry(session).register(type);
				var nil = new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)), type,
					span),
					leftAbsent = new TypedExpression(TEqual(left, nil), TBool, span),
					rightAbsent = new TypedExpression(TEqual(right, nil), TBool, span);
				statements.push(TIf(leftAbsent, [TReturn(rightAbsent, span)], [], span));
				statements.push(TIf(rightAbsent, [TReturn(new TypedExpression(TBoolLiteral(false), TBool, span), span)],
					[], span));
				for (field in fields) {
					var leftField = new TypedExpression(TField(left, field.name), field.type, span),
						rightField = new TypedExpression(TField(right, field.name), field.type, span),
						comparison = compareValue(session, leftField, rightField, span, compare);
					statements.push(TIf(new TypedExpression(TNot(comparison), TBool, span),
						[TReturn(new TypedExpression(TBoolLiteral(false), TBool, span), span)], [], span));
				}
				statements.push(TReturn(new TypedExpression(TBoolLiteral(true), TBool, span), span));
			case TInstance(NominalKind.Interface, _, _) if (DeclaredConformance.isEquatableInterface(session, type)):
				// Values of one dynamic type compare with that type's equality, through the boxed values' dispatch;
				// values of two types, or a null and a value, are unequal.
				statements.push(TReturn(new TypedExpression(TCall("__dynamic_equal", [
					new TypedExpression(TCast(left), TDynamic, span),
					new TypedExpression(TCast(right), TDynamic, span)
				]), TBool, span), span));
			case TInstance(NominalKind.Class, name, _) if (session.relations.isStruct(type)
				&& DeclaredConformance.has(session, type, StdlibNames.EQUATABLE)):
				var declaration = session.classDecls.getById(name.symbol);
				if (declaration == null)
					throw new InternalError('Missing value type declaration "$name"');
				var custom = DiffIntrinsics.conformanceMethod(session, type, "equals");
				if (custom != null) {
					// Dynamic dispatch can borrow an existing box. A handwritten struct
					// method may mutate either value argument, so own both copies here.
					// Read-only calls elide them; scalar replacement keeps mutable copies inline.
					var receiver = ValueCopy.bind(session, new TypedExpression(TCast(left), custom.type, span),
						custom.type),
						argument = ValueCopy.bind(session, new TypedExpression(TCast(right), custom.type, span),
							custom.type);
					statements.push(TReturn(new TypedExpression(TMethodCall(receiver,
						custom.declaration.name + ".equals", [argument]), TBool, span), span));
				} else {
					for (entry in DiffIntrinsics.conformanceFields(session, type)) {
						var field = entry.field,
							fieldType = entry.type,
							physical = session.representation.resolveField(type, field.name, field.span).physical,
							leftField = session.representation
								.boundaryCast(new TypedExpression(TField(left, field.name), physical, span), fieldType),
							rightField = session.representation.boundaryCast(new TypedExpression(TField(right,
								field.name), physical, span), fieldType),
							comparison = compareValue(session, leftField, rightField, span, compare);
						statements.push(TIf(new TypedExpression(TNot(comparison), TBool, span),
							[TReturn(new TypedExpression(TBoolLiteral(false), TBool, span), span)], [], span));
					}
					statements.push(TReturn(new TypedExpression(TBoolLiteral(true), TBool, span), span));
				}
			default:
				throw new InternalError('Invalid value equality request for "$type"');
		}
		return {
			name: session.helperNames.named(PREFIX, type),
			role: ProviderFunction(type, Equals),
			origin: request.origin,
			originKind: Helper,
			typeArguments: null,
			owner: null,
			isStatic: true,
			isConstructor: false,
			arguments: [
				{
					local: leftLocal,
					type: type
				},
				{local: rightLocal, type: type}
			],
			result: TBool,
			statements: statements,
			cells: [],
			cellCaptures: [],
			span: span
		};
	}
}
