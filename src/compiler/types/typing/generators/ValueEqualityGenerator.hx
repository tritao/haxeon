package compiler.types.typing.generators;

import compiler.core.InternalError;
import compiler.core.Provides;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.HelperRequests.EqualityRequest;
import compiler.types.typing.HelperRequests.HelperRequest;
import compiler.types.typing.HelperNames;
import compiler.types.typing.ValueCopy;
import compiler.types.typing.DeclaredConformance;
import compiler.types.typing.TypingSession;
import compiler.types.typing.HelperRequests;
import compiler.types.typing.DiffIntrinsics;

/** Fieldwise declared equality, including nested value helpers. */
@:nullSafety(Strict)
class ValueEqualityGenerator {
	public static inline final PREFIX = "$value$equality:";

	public static function equalsName(type:CompilerType):String
		return HelperNames.nameOf(PREFIX, type);

	/**
	 * Requests the helper comparing values of `type`, and returns the type it is keyed by: `type` with the literal structures it
	 * reaches closed, since the helper is a unit of its own, as the body being typed represents it (`TypingSession.helperType`).
	 * Name the helper from that type.
	 */
	public static function request(session:TypingSession, type:CompilerType, span:SourceSpan):CompilerType {
		type = erasedStructs(session, session.helperType(type));
		var name = session.helperNames.named(PREFIX, type);
		session.requestHelper(ValueEqualityHelper(name, {type: type, span: span}));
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
	 * mentions are filled (`TypingSession.representedName`), so the helper is the one for the type the values end with.
	 */
	public static function requestName(session:TypingSession, type:CompilerType, span:SourceSpan):String
		return session.representedName(type,
			known -> session.helperNames.named(PREFIX, request(session, known, span)));

	public static function generate(session:TypingSession, typer:BodyTyper):Array<TypedFunction> {
		var generated:Map<String, TypedFunction> = [];
		// Discover the full helper graph from source requests before typing any generated helper, so the nested helpers are
		// requested even where the helper that compares them is kept as the last build made it.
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
				var kept = session.keptHelper(name,
					session.helperSpan(requested.type, requested.span));
				if (kept != null) {
					generated.set(name, kept);
					continue;
				}
				var context = session.enterHelperBody(name, requested.type, "$value-equality");
				try {
					generated.set(name, compareFunction(session, requested, typer));
					session.leaveBody(context);
				} catch (error:haxe.Exception) {
					session.leaveBody(context);
					throw error;
				}
			}
		}
		var names = [for (name in generated.keys()) name];
		names.sort(Reflect.compare);
		return [for (name in names) generated.get(name)
			?? throw new InternalError('Missing generated equality helper "$name"')];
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
				requests.add(ValueEqualityHelper(name, {type: type, span: root.span}));
				collect(session, representation, root, requests, seen);
			case TNullable(element) if (DeclaredConformance.has(session, element, StdlibNames.EQUATABLE)
				|| DeclaredConformance.usesEquality(session, element)):
				requests.add(ValueEqualityHelper(name, {type: type, span: root.span}));
				collect(session, element, root, requests, seen);
			case TArray(element) if (DeclaredConformance.supportsEquality(session, element)):
				requests.add(ValueEqualityHelper(name, {type: type, span: root.span}));
				if (needsHelper(session, element))
					collect(session, element, root, requests, seen);
			case TAnonymous(_, fields) if (DeclaredConformance.supportsEquality(session, type)):
				requests.add(ValueEqualityHelper(name, {type: type, span: root.span}));
				for (field in fields)
					if (needsHelper(session, field.type))
						collect(session, field.type, root, requests, seen);
			case TInstance(NominalKind.Interface, _, _) if (DeclaredConformance.isEquatableInterface(session, type)):
				requests.add(ValueEqualityHelper(name, {type: type, span: root.span}));
			case TInstance(NominalKind.Class, className, _)
				if (session.relations.isStruct(type) && DeclaredConformance.has(session, type, StdlibNames.EQUATABLE)):
				var declaration = session.classDecls.getById(className.symbol);
				if (declaration == null)
					throw new InternalError('Missing value type declaration "$className"');
				requests.add(ValueEqualityHelper(name, {type: type, span: root.span}));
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

	static function compareValue(session:TypingSession, typer:BodyTyper, b:TypedBodyBuilder, leftId:TypedExprId,
			rightId:TypedExprId, leftType:CompilerType, span:SourceSpan):TypedExprId {
		if (DeclaredConformance.usesEquality(session, leftType)) {
			request(session, leftType, span);
			return b.emitCall2(session.helperNames.named(PREFIX, leftType), leftId, rightId, TBool, span);
		}
		return typer.expressionTyper.compareKnownValuesId(leftId, rightId, span);
	}

	static function compareFunction(session:TypingSession, request:EqualityRequest, typer:BodyTyper):TypedFunction {
		var leftLocal = new TypedLocal("left");
		var rightLocal = new TypedLocal("right");
		var type = request.type,
			span = session.helperSpan(type, request.span),
			b = typer.pushBuilder(),
			compactBody:Null<TypedBody> = null;
		try {
			var leftId = b.emitLocal(leftLocal, type, span),
				rightId = b.emitLocal(rightLocal, type, span),
				rootMark = b.markStmts();
			switch type {
				case TAbstract(_, _, representation):
					var leftValue = b.emitCastId(leftId, representation, span),
						rightValue = b.emitCastId(rightId, representation, span);
					b.pushStmt(b.emitReturnId(compareValue(session, typer, b, leftValue, rightValue, representation,
						span), span));
				case TKeyPath(_, _, _):
					b.pushStmt(b.emitReturnId(typer.expressionTyper.compareKnownValuesId(b.emitField(leftId, "$key",
						TString, span), b.emitField(rightId, "$key", TString, span), span), span));
				case TNullable(element) if (DeclaredConformance.has(session, element, StdlibNames.EQUATABLE)
					|| DeclaredConformance.usesEquality(session, element)):
					var nil = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), type, span),
						leftAbsent = b.emitBinary(KEqual, leftId, nil, TBool, span),
						rightAbsent = b.emitBinary(KEqual, rightId, nil, TBool, span),
						leftValue = b.emitCastId(leftId, element, span),
						rightValue = b.emitCastId(rightId, element, span);
					b.pushStmt(b.emitIfSingle(leftAbsent, b.emitReturnId(rightAbsent, span), span));
					b.pushStmt(b.emitIfSingle(rightAbsent, b.emitReturnId(b.emitBoolLiteral(false, TBool, span), span),
						span));
					b.pushStmt(b.emitReturnId(compareValue(session, typer, b, leftValue, rightValue, element, span),
						span));
				case TArray(element) if (DeclaredConformance.supportsEquality(session, element)):
					var nil = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), type, span),
						leftAbsent = b.emitBinary(KEqual, leftId, nil, TBool, span),
						rightAbsent = b.emitBinary(KEqual, rightId, nil, TBool, span),
						leftLength = b.emitArrayLength(leftId, span),
						rightLength = b.emitArrayLength(rightId, span),
						indexLocal = new TypedLocal("$array-equality-index"),
						index = b.emitLocal(indexLocal, TInt, span),
						leftElement = b.emitIndexIds(leftId, index, element, span),
						rightElement = b.emitIndexIds(rightId, index, element, span);
					b.pushStmt(b.emitIfSingle(leftAbsent, b.emitReturnId(rightAbsent, span), span));
					b.pushStmt(b.emitIfSingle(rightAbsent, b.emitReturnId(b.emitBoolLiteral(false, TBool, span), span),
						span));
					b.pushStmt(b.emitIfSingle(b.emitUnary(KNot,
						b.emitBinary(KEqual, leftLength, rightLength, TBool, span), TBool, span),
						b.emitReturnId(b.emitBoolLiteral(false, TBool, span), span), span));
					b.pushStmt(b.emitVarId(indexLocal, b.emitIntLiteral(0, TInt, span), span));
					var loopMark = b.markStmts();
					var comparison = compareValue(session, typer, b, leftElement, rightElement, element, span);
					b.pushStmt(b.emitIfSingle(b.emitUnary(KNot, comparison, TBool, span),
						b.emitReturnId(b.emitBoolLiteral(false, TBool, span), span), span));
					b.pushStmt(b.emitAssignId(indexLocal,
						b.emitBinary(KAdd, index, b.emitIntLiteral(1, TInt, span), TInt, span), span));
					var loopCount = b.stmtStack.length - loopMark,
						loopStart = b.commitStmts(loopMark);
					b.pushStmt(b.emitWhileId(b.emitBinary(KLess, index, leftLength, TBool, span), loopStart, loopCount,
						span));
					b.pushStmt(b.emitReturnId(b.emitBoolLiteral(true, TBool, span), span));
				case TAnonymous(_, fields) if (DeclaredConformance.supportsEquality(session, type)):
					var nil = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), type, span),
						leftAbsent = b.emitBinary(KEqual, leftId, nil, TBool, span),
						rightAbsent = b.emitBinary(KEqual, rightId, nil, TBool, span);
					b.pushStmt(b.emitIfSingle(leftAbsent, b.emitReturnId(rightAbsent, span), span));
					b.pushStmt(b.emitIfSingle(rightAbsent, b.emitReturnId(b.emitBoolLiteral(false, TBool, span), span),
						span));
					for (field in fields) {
						var leftField = b.emitField(leftId, field.name, field.type, span),
							rightField = b.emitField(rightId, field.name, field.type, span),
							comparison = compareValue(session, typer, b, leftField, rightField, field.type, span);
						b.pushStmt(b.emitIfSingle(b.emitUnary(KNot, comparison, TBool, span),
							b.emitReturnId(b.emitBoolLiteral(false, TBool, span), span), span));
					}
					b.pushStmt(b.emitReturnId(b.emitBoolLiteral(true, TBool, span), span));
				case TInstance(NominalKind.Interface, _, _) if (DeclaredConformance.isEquatableInterface(session,
					type)):
					// Values of one dynamic type compare with that type's equality, through the boxed values' dispatch;
					// values of two types, or a null and a value, are unequal.
					b.pushStmt(b.emitReturnId(b.emitCall2("__dynamic_equal", b.emitCastId(leftId, TDynamic, span),
						b.emitCastId(rightId, TDynamic, span), TBool, span), span));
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
						var receiver = ValueCopy.bindId(session, b, b.emitCastId(leftId, custom.type, span),
							custom.type),
							argument = ValueCopy.bindId(session, b, b.emitCastId(rightId, custom.type, span),
								custom.type);
						b.pushStmt(b.emitReturnId(b.emitMethodCall1(receiver, custom.declaration.name + ".equals",
							argument, TBool, span), span));
					} else {
						for (entry in DiffIntrinsics.conformanceFields(session, type)) {
							var field = entry.field,
								fieldType = entry.type,
								physical = session.representation.resolveField(type, field.name, field.span).physical,
								leftField = session.representation.boundaryCastId(b,
									b.emitField(leftId, field.name, physical, span), fieldType),
								rightField = session.representation.boundaryCastId(b,
									b.emitField(rightId, field.name, physical, span), fieldType),
								comparison = compareValue(session, typer, b, leftField, rightField, fieldType, span);
							b.pushStmt(b.emitIfSingle(b.emitUnary(KNot, comparison, TBool, span),
								b.emitReturnId(b.emitBoolLiteral(false, TBool, span), span), span));
						}
						b.pushStmt(b.emitReturnId(b.emitBoolLiteral(true, TBool, span), span));
					}
				default:
					throw new InternalError('Invalid value equality request for "$type"');
			}
			var rootCount = b.stmtStack.length - rootMark,
				rootStart = b.commitStmts(rootMark);
			compactBody = typer.finishBuilder(rootStart, rootCount);
		} catch (error:haxe.Exception) {
			typer.abortBuilder();
			throw error;
		}
		var statements:Array<TypedStatement> = [];
		if (session.keepsCheckedBodies && compactBody != null) {
			statements = compactBody.decode();
			compactBody.release();
			compactBody = null;
		}
		return {
			name: session.helperNames.named(PREFIX, type),
			role: ProviderFunction(type, Equals),
			origin: HelperRequests.subjectOrigin(type),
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
			body: compactBody,
			cells: [],
			cellCaptures: [],
			span: span
		};
	}
}
