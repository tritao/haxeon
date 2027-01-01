package compiler.types.typing.enums;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstAbstract;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.InlineConstantEvaluator;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedBodySwitchCase;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.HelperRequests.HelperRequest;
import compiler.types.typing.HelperRequests;
import compiler.types.typing.TypingSession;
import runtime.ValueText;

/** A raw-value enum's `rawValue`, `fromRaw()` and `toString()`, synthesized from its cases, never from runtime reflection. */
@:access(compiler.types.typing.BodyTyper)
class RawEnumGenerator {
	public static inline final PREFIX = "$raw-enum:";

	/** Whether `declaration` is a raw-value enum, `enum Name:Int { ... }`. */
	public static function conforms(session:TypingSession, declaration:AstAbstract):Bool
		return declaration.isRawEnum == true;

	public static function name(owner:String, method:String):String
		return PREFIX + owner + ":" + method;

	/** A raw-value enum's codes are of an Int or String raw type, compile-time constants, and unique. */
	public static function validate(session:TypingSession, typer:BodyTyper, declaration:AstAbstract):Void {
		if (!conforms(session, declaration))
			return;
		switch typer.lowerType(declaration.underlying, declaration.span) {
			case TInt, TString:
			default:
				BodyTyper.fail(DiagnosticCode.CONFORMANCE,
					'Enum "${declaration.name}": a raw value is an Int or a String',
					declaration.span);
		}
		// rawValue and fromRaw are the code and its inverse; a member of either name would break the round trip.
		for (method in declaration.methods)
			if (method.name == "rawValue" || method.name == "fromRaw")
				BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT,
					'Enum "${declaration.name}" synthesizes ${method.name}; it cannot declare one', method.span);
		for (field in declaration.fields)
			if (field.name == "rawValue" || field.name == "fromRaw")
				BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT,
					'Enum "${declaration.name}" synthesizes ${field.name}; it cannot declare one', field.span);
		var seen:Map<String, String> = [];
		for (value in declaration.values ?? []) {
			if (value.name == "rawValue" || value.name == "fromRaw" || value.name == "toString")
				BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT,
					'Enum case ${declaration.name}.${value.name} has the name of a synthesized member', value.span);
			var constant = InlineConstantEvaluator.evaluate(EnumAbstractValues.raw(typer, declaration, value));
			if (constant == null)
				BodyTyper.fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
					'Enum case ${declaration.name}.${value.name} needs a compile-time constant raw value', value.span);
			else {
				// A code names one case, so fromRaw can return it.
				var key = switch constant.expression {
					case TIntLiteral(raw): "int:" + raw;
					case TStringLiteral(raw): "string:" + raw;
					default: value.name;
				};
				var other = seen.get(key);
				if (other != null)
					BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT,
						'Enum case ${declaration.name}.${value.name} has the raw value of ${declaration.name}.$other',
						value.span);
				seen.set(key, value.name);
			}
		}
	}

	public static function request(session:TypingSession, owner:String, method:String, span:SourceSpan):String {
		if (method != "rawValue" && method != "fromRaw" && method != "toString")
			throw new InternalError('Unknown synthesized raw member "$method"');
		var helper = name(owner, method);
		session.requestHelper(RawEnumHelper(helper, {
			owner: owner,
			method: method,
			span: span
		}));
		return helper;
	}

	/**
	 * `toString` names the value as a Haxe enum constructor prints (`Button`); the first of several names for one raw value
	 * wins. A raw value outside the declared set, such as a newer native code, prints as `Owner(raw)`.
	 */
	static function emitNameStatements(b:TypedBodyBuilder, typer:BodyTyper, declaration:AstAbstract, raw:CompilerType,
			rawValueId:TypedExprId, span:SourceSpan):Void {
		function text(value:String):TypedExprId
			return b.emitStringLiteral(value, TString, span);
		var seen:Map<String, Bool> = [];
		for (value in declaration.values ?? []) {
			var constant = InlineConstantEvaluator.evaluate(EnumAbstractValues.raw(typer, declaration, value));
			if (constant == null)
				throw new InternalError("Nonconstant raw value after conformance validation");
			var key = ValueText.of(constant.expression);
			if (seen.exists(key))
				continue;
			seen.set(key, true);
			var constId = emitConstant(b, constant, span);
			b.pushStmt(b.emitIfSingle(b.emitBinary(KEqual, rawValueId, constId, TBool, span),
				b.emitReturnId(text(value.name), span), span));
		}
		var shownId = switch raw {
			case TString: rawValueId;
			default: b.emitCall1("__std_string", b.emitToDynamicId(rawValueId, span), TString, span);
		};
		var owner = compiler.core.QualifiedName.last(declaration.name);
		b.pushStmt(b.emitReturnId(b.emitBinary(KAdd, text(owner + "("),
			b.emitBinary(KAdd, shownId, text(")"), TString, span), TString, span), span));
	}

	static function emitConstant(b:TypedBodyBuilder, constant:TypedExpression, span:SourceSpan):TypedExprId
		return switch constant.expression {
			case TIntLiteral(v): b.emitIntLiteral(v, constant.type, constant.span);
			case TStringLiteral(v): b.emitStringLiteral(v, constant.type, constant.span);
			default: throw new InternalError("Unexpected raw enum constant", span);
		};

	/** Drain only newly requested members when dependency completion makes another pass. */
	public static function generate(session:TypingSession, typer:BodyTyper,
			generated:Map<String, TypedFunction>):Array<TypedFunction> {
		var requests = session.programOutput.requests.byKind().rawEnums;
		if (compiler.core.Maps.isEmpty(requests))
			return [];
		var pending = [for (name in requests.keys()) if (!generated.exists(name)) name];
		if (pending.length == 0)
			return [];
		std.Comparison.sort(pending);
		var result:Array<TypedFunction> = [],
			b = new TypedBodyBuilder();
		for (helper in pending) {
			var fn = session.typeHelper(helper, () -> member(session, typer, helper, b));
			generated.set(helper, fn);
			result.push(fn);
		}
		return result;
	}

	/** The member `helper` a raw-value enum was asked for. */
	static function member(session:TypingSession, typer:BodyTyper, helper:String, b:TypedBodyBuilder):TypedFunction {
		var valueLocal = new TypedLocal("value");
		var request = session.programOutput.requests.byKind().rawEnums.get(helper);
		if (request == null)
			throw new InternalError('Missing raw-value enum request "$helper"');
		var declaration = session.enumAbstractDecls.get(request.owner);
		if (declaration == null || !conforms(session, declaration))
			throw new InternalError('Missing raw-value enum "${request.owner}"');
		var raw = typer.lowerType(declaration.underlying, declaration.span),
			nominal:CompilerType = TAbstract(DeclarationId.of(declaration.name), [], raw),
			span = declaration.span,
			inputType = request.method == "fromRaw" ? raw : nominal,
			outputType:CompilerType = switch request.method {
				case "rawValue": raw;
				case "toString": TString;
				default: TNullable(nominal);
			};
		b.begin();
		var rootMark = b.markStmts(),
			inputId = b.emitLocal(valueLocal, inputType, span);
		if (request.method == "rawValue")
			b.pushStmt(b.emitReturnId(b.emitAbiCastId(inputId, raw, span), span));
		else if (request.method == "toString")
			emitNameStatements(b, typer, declaration, raw, b.emitAbiCastId(inputId, raw, span), span);
		else {
			var presentId = b.emitNullableWrapId(b.emitAbiCastId(inputId, nominal, span), outputType, span),
				missingStmt = b.emitReturnId(b.emitNullableWrapId(b.emitNullLiteral(TNull, span), outputType, span),
					span),
				cases:Array<TypedBodySwitchCase> = [],
				seen:Map<Int, Bool> = [];
			for (value in declaration.values ?? []) {
				var constant = InlineConstantEvaluator.evaluate(EnumAbstractValues.raw(typer, declaration,
					value));
				if (constant == null)
					throw new InternalError("Nonconstant raw value after conformance validation");
				var constantValue:TypedExpression = constant;
				switch raw {
					case TInt:
						var code = switch constantValue.expression {
							case TIntLiteral(value): value;
							default: throw new InternalError("Noninteger raw constant");
						};
						if (seen.exists(code))
							continue;
						seen.set(code, true);
						var caseStart = b.commitStmtIds([b.emitReturnId(presentId, span)]);
						cases.push(b.makeValueSwitchCase(b.emitIntLiteral(code, constantValue.type, constantValue.span),
							caseStart, 1, span));
					default:
						b.pushStmt(b.emitIfSingle(b.emitBinary(KEqual, inputId, emitConstant(b, constantValue, span),
							TBool, span), b.emitReturnId(presentId, span), span));
				}
			}
			switch raw {
				case TInt:
					var defStart = b.commitStmtIds([missingStmt]);
					b.pushStmt(b.emitSwitchId(inputId, cases, defStart, 1, true, span));
				default:
					b.pushStmt(missingStmt);
			}
		}
		var rootCount = b.stmtStack.length - rootMark,
			rootStart = b.commitStmts(rootMark),
			compactBody = b.finishDirect(rootStart, rootCount);
		var fn:TypedFunction = {
			name: helper,
			role: ProviderFunction(nominal, compiler.core.Provides.ProviderOperations
				.detailed(compiler.core.Provides.ProviderOperation.RawEnum, request.method)),
			origin: HelperRequests.subjectOrigin(nominal),
			originKind: Helper,
			owner: null,
			isStatic: true,
			isConstructor: false,
			// A name lookup has a branch per value: keep it one call, not a copy at every string conversion.
			isInline: request.method != "toString" ? compiler.types.TypedAst.InlineRequest.Inline
				: compiler.types.TypedAst.InlineRequest.Unspecified,
			arguments: [{local: valueLocal, type: inputType}],
			result: outputType,
			body: compactBody,
			cells: [],
			cellCaptures: [],
			span: span
		};
		return fn;
	}
}
