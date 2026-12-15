package compiler.types.typing.keypaths;

import compiler.types.TypedAst.TypedArgument;
import compiler.types.TypedAst.TypedCapture;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.core.Source.SourceSpan;
import compiler.types.Type.CompilerType;
import compiler.types.KeyPathType;
import compiler.semantic.SemanticSignature;
import compiler.types.typing.TypingSession;
import compiler.types.typing.AnonymousTypeRegistry;

/** Concatenation owns its closures; dispatch itself only passes typed values. */
@:nullSafety(Strict)
class KeyPathComposition {
	public static function createId(session:TypingSession, b:TypedBodyBuilder, leftId:TypedExprId,
			rightId:TypedExprId, root:CompilerType, middle:CompilerType, value:CompilerType, writable:Bool,
			span:SourceSpan):TypedExprId {
		var leftType = b.exprTypeAt(leftId),
			rightType = b.exprTypeAt(rightId),
			name = "$keypath.compose:" + session.currentContext.functionName + ":" + span.start + ":"
			+ compiler.core.TextDigest.sha256(SemanticSignature.type(leftType)
			+ SemanticSignature.type(rightType)).substr(0, 16),
			environment = name + ":environment",
			type = TKeyPath(root, value, writable),
			stmtMark = b.markStmts(),
			pLocal = new TypedLocal(session.temporaryName("$keypath:left:")),
			qLocal = new TypedLocal(session.temporaryName("$keypath:right:"));
		b.pushStmt(b.emitVarId(pLocal, leftId, span));
		b.pushStmt(b.emitVarId(qLocal, rightId, span));
		var p = b.emitLocal(pLocal, leftType, span),
			q = b.emitLocal(qLocal, rightType, span),
			captures:Array<TypedCapture> = [
				{
					field: "left",
					local: new TypedLocal("left"),
					type: leftType,
					storageType: leftType,
					source: CaptureLocal(pLocal)
				},
				{
					field: "right",
					local: new TypedLocal("right"),
					type: rightType,
					storageType: rightType,
					source: CaptureLocal(qLocal)
				}
			],
			getterType = TFunction([root], value, []),
			setterType = TFunction([root, value], root, []);
		for (pathType in [leftType, rightType, type]) new AnonymousTypeRegistry(session).register(pathType);
		session.closureConversion.addEnvironment(environment, captures);
		var fb = new TypedBodyBuilder();
		function add(suffix:String, arguments:Array<TypedArgument>, result:CompilerType,
				emitBody:TypedBodyBuilder->Void):Void {
			fb.begin();
			var rootMark = fb.markStmts();
			emitBody(fb);
			var rootCount = fb.stmtStack.length - rootMark,
				rootStart = fb.commitStmts(rootMark),
				finished = fb.finishForSession(rootStart, rootCount, session.keepsCheckedBodies);
			// Every user makes the same function; the first in declaration order supplies its origin.
			session.closureConversion.addFunctionOnce({
				name: name + suffix,
				role: ProviderFunction(root, compiler.core.Provides.ProviderOperations
					.detailed(compiler.core.Provides.ProviderOperation.KeyPath, name + suffix)),
				origin: session.currentContext.functionName,
				originKind: Helper,
				owner: environment,
				isStatic: false,
				isConstructor: false,
				arguments: arguments,
				result: result,
				statements: finished.statements,
				body: finished.body,
				cells: [],
				cellCaptures: [],
				span: span
			});
		}
		// Each function names locals of its own: a local belongs to one function.
		var getterRoot = new TypedLocal("root");
		add(":get", [{local: getterRoot, type: root}], value, fb -> {
			var cp = fb.emitCaptured("left", leftType, span),
				cq = fb.emitCaptured("right", rightType, span);
			fb.pushStmt(fb.emitReturnId(get(fb, cq, get(fb, cp, fb.emitLocal(getterRoot, root, span), middle, span),
				value, span), span));
		});
		if (writable) {
			var setterRoot = new TypedLocal("root"),
				setterValue = new TypedLocal("value"),
				middleLocal = new TypedLocal("middle"),
				updatedLocal = new TypedLocal("updated");
			add(":set", [{local: setterRoot, type: root}, {local: setterValue, type: value}], root, fb -> {
				var cp = fb.emitCaptured("left", leftType, span),
					cq = fb.emitCaptured("right", rightType, span),
					r = fb.emitLocal(setterRoot, root, span),
					v = fb.emitLocal(setterValue, value, span);
				fb.pushStmt(fb.emitVarId(middleLocal, get(fb, cp, r, middle, span), span));
				var m = fb.emitLocal(middleLocal, middle, span),
					updated = set(fb, cq, m, v, middle, span),
					result = fb.emitLocal(updatedLocal, middle, span);
				fb.pushStmt(fb.emitVarId(updatedLocal, updated, span));
				if (session.relations.isValueClass(middle))
					fb.pushStmt(fb.emitIfSingle(field(fb, cq, "$writeback", TBool, span),
						fb.emitReturnId(set(fb, cp, r, result, root, span), span), span));
				fb.pushStmt(fb.emitReturnId(r, span));
			});
		}
		var fieldNames = ["$get", "$set", "$key", "$steps", "$tail", "$display", "$writeback"],
			valMark = b.markExprs();
		b.pushExpr(b.emitLambda(name + ":get", environment, captures, getterType, span));
		b.pushExpr(writable ? b.emitLambda(name + ":set", environment, captures, setterType, span)
			: b.emitNullableWrapId(b.emitNullLiteral(TNull, span), setterType, span));
		b.pushExpr(addStrings(b, field(b, p, "$key", TString, span), field(b, q, "$steps", TString, span), span));
		b.pushExpr(addStrings(b, field(b, p, "$steps", TString, span), field(b, q, "$steps", TString, span), span));
		b.pushExpr(dotted(b, field(b, p, "$tail", TString, span), field(b, q, "$tail", TString, span), span));
		b.pushExpr(dotted(b, field(b, p, "$display", TString, span), field(b, q, "$tail", TString, span), span));
		b.pushExpr(b.emitBinary(KAnd, field(b, p, "$writeback", TBool, span), field(b, q, "$writeback", TBool, span),
			TBool, span));
		var objectId = b.emitObjectLiteralIds(KeyPathType.descriptorName(root, value), fieldNames,
			b.commitExprs(valMark), false, type, span);
		return b.emitBlockSince(stmtMark, objectId, type, span);
	}

	static inline function field(b:TypedBodyBuilder, pathId:TypedExprId, name:String, type:CompilerType,
			span:SourceSpan):TypedExprId
		return b.emitField(pathId, name, type, span);

	static function get(b:TypedBodyBuilder, pathId:TypedExprId, rootId:TypedExprId, value:CompilerType,
			span:SourceSpan):TypedExprId
		return b.emitClosureCall1(field(b, pathId, "$get", TFunction([b.exprTypeAt(rootId)], value, []), span), rootId,
			value, span);

	static function set(b:TypedBodyBuilder, pathId:TypedExprId, rootId:TypedExprId, valueId:TypedExprId,
			result:CompilerType, span:SourceSpan):TypedExprId
		return b.emitClosureCall2(field(b, pathId, "$set",
			TFunction([b.exprTypeAt(rootId), b.exprTypeAt(valueId)], result, []), span), rootId, valueId, result, span);

	static inline function addStrings(b:TypedBodyBuilder, a:TypedExprId, c:TypedExprId, span:SourceSpan):TypedExprId
		return b.emitBinary(KAdd, a, c, TString, span);

	static function dotted(b:TypedBodyBuilder, a:TypedExprId, c:TypedExprId, span:SourceSpan):TypedExprId
		return addStrings(b, addStrings(b, a, b.emitStringLiteral(".", TString, span), span), c, span);
}
