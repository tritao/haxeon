package compiler.service;

import compiler.doc.ApiText;
import compiler.modules.ModuleState;
import compiler.semantic.ModuleCanonicalizer;
import compiler.semantic.SemanticIndex.SemanticSignatureInfo;
import compiler.service.LanguageService.SignatureHelp;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.AstPredicates;
import compiler.syntax.TokenTable;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;

typedef FallbackSignature = {
	final signature:SemanticSignatureInfo;
	final documentation:Null<String>;
	final parameterDocumentation:Null<Array<Null<String>>>;
}

/**
 * Call signature help and AST-backed fallback signature resolution for `LanguageService`.
 */
@:allow(compiler.service)
class LanguageServiceSignature {
	public static function signatureHelp(service:LanguageService, path:String, position:Int):Null<SignatureHelp> {
		var state = service.stateFor(path);
		if (state == null)
			return null;
		state = service.ensureBodiesIndexed(state, null, position);
		var tokens = service.tokensOf(state),
			model = service.modelOf(state);
		if (tokens == null || model == null)
			return null;
		var open = callOpenToken(tokens, position);
		if (open < 1)
			return null;
		var callee = open - 1;
		// A call's type arguments sit between its callee and its parenthesis (`decode<User>(bytes)`).
		if (callee >= 0 && tokens.kind(TokenId.ofRow(callee)) == Greater) {
			var depth = 0;
			while (callee >= 0) {
				var kind = tokens.kind(TokenId.ofRow(callee));
				if (kind == Greater)
					depth++;
				else if (kind == Less && --depth == 0)
					break;
				callee--;
			}
		}
		while (callee >= 0 && tokens.kind(TokenId.ofRow(callee)) != Identifier)
			callee--;
		if (callee < 0)
			return null;
		var id = model.index.symbolIdAt(tokens.start(TokenId.ofRow(callee)) + 1),
			callable = id == null ? null : service.apiCallable(id),
			described:Null<SemanticSignatureInfo> = callable == null ? null : {
				label: ApiText.member(callable),
				parameters: [for (argument in callable.arguments ?? []) ApiText.argument(argument)],
				result: callable.result == null ? "" : ApiText.type(callable.result)
			},
			signature = described != null ? described : id == null
				? null : service.compiler.semanticWorkspace.indexedSignature(id);
		var fallbackDoc:Null<String> = null;
		var fallbackParamDocs:Null<Array<Null<String>>> = null;
		// When calling a static receiver/extension method through `.` or `?.` (`labels.get(k)`),
		// prefer the receiver-bound signature with the leading receiver parameter stripped and type params substituted.
		var isMemberCall = callee > 0
			&& (tokens.kind(TokenId.ofRow(callee - 1)) == Dot || tokens.kind(TokenId.ofRow(callee - 1)) == QuestionDot);
		if (isMemberCall && signature != null && StringTools.startsWith(signature.label, "static ")) {
			var receiverSig = resolveFallbackSignature(service, state, model, tokens, callee);
			if (receiverSig != null) {
				signature = receiverSig.signature;
				fallbackDoc = receiverSig.documentation;
				fallbackParamDocs = receiverSig.parameterDocumentation;
			}
		}
		if (signature == null) {
			var fallback = resolveFallbackSignature(service, state, model, tokens, callee);
			if (fallback == null)
				return null;
			signature = fallback.signature;
			fallbackDoc = fallback.documentation;
			fallbackParamDocs = fallback.parameterDocumentation;
		}
		var active = activeCallParameter(tokens, open, position, signature.parameters);
		if (signature.parameters.length > 0 && active >= signature.parameters.length)
			active = signature.parameters.length - 1;
		var result:SignatureHelp = {
			label: signature.label,
			parameters: signature.parameters,
			activeParameter: active
		};
		var resolved = id == null ? null : service.compiler.semanticWorkspace.indexedSymbol(id),
			documentation = resolved == null ? null : service.documentationFor(resolved.state,
				resolved.symbol.declaration);
		if (documentation != null) {
			Reflect.setField(result, "documentation", documentation.markdown);
			Reflect.setField(result, "parameterDocumentation", [for (parameter in signature.parameters) {
				var separator = parameter.indexOf(":"),
					name = separator < 0 ? parameter : parameter.substring(0, separator);
				documentation.parameters.get(StringTools.startsWith(name, "?") ? name.substr(1) : name);
			}]);
		} else if (fallbackDoc != null && fallbackDoc.length > 0) {
			Reflect.setField(result, "documentation", fallbackDoc);
			if (fallbackParamDocs != null)
				Reflect.setField(result, "parameterDocumentation", fallbackParamDocs);
		}
		LanguageService.tagResults([result], state);
		return result;
	}

	static function resolveFallbackSignature(service:LanguageService, state:ModuleState,
			model:compiler.semantic.SemanticModel, tokens:TokenTable,
			callee:Int):Null<FallbackSignature> {
		var calleeToken = TokenId.ofRow(callee),
			name = tokens.text(calleeToken),
			prevKind = callee > 0 ? tokens.kind(TokenId.ofRow(callee - 1)) : null,
			isMember = prevKind == Dot || prevKind == QuestionDot;
		if (!isMember) {
			return switch name {
				case "println": {
					signature: {label: "println(value:Any):Void", parameters: ["value:Any"], result: "Void"},
					documentation: "Writes `value` followed by a newline to standard output.",
					parameterDocumentation: ["Value to format and print."]
				};
				case "print": {
					signature: {label: "print(value:Any):Void", parameters: ["value:Any"], result: "Void"},
					documentation: "Writes `value` to standard output without a trailing newline.",
					parameterDocumentation: ["Value to format and print."]
				};
				case "trace": {
					signature: {label: "trace(value:Dynamic):Void", parameters: ["value:Dynamic"], result: "Void"},
					documentation: "Writes a debug value with source location.",
					parameterDocumentation: ["Value to inspect."]
				};
				default: resolveConstructorSignature(service, state, name);
			};
		}
		var endPos = tokens.end(calleeToken),
			dotOffset = LanguageService.memberDotOffset(state.source, endPos),
			qualifier = LanguageService.memberQualifier(state.source, endPos),
			ctx = model.index.completionContext(endPos, qualifier, dotOffset);
		if (ctx != null && ctx.receiver != null) {
			var hit = resolveReceiverMethodSignature(service, ctx.receiver, name);
			if (hit != null)
				return hit;
		}
		if (qualifier != null) {
			var qualified = LanguageService.memberQualifier(state.source, endPos, true);
			var owner = qualified ?? qualifier;
			var ast = LanguageService.effectiveAst(state);
			if (ast != null)
				for (entry in ast.imports)
					if ((entry.alias ?? LanguageService.sourceName(entry.path)) == owner) {
						owner = entry.path;
						break;
					}
			var hit = resolveStaticMethodSignature(service, state, owner, name);
			if (hit != null)
				return hit;
		}
		return null;
	}

	public static function resolveReceiverMethodSignature(service:LanguageService, receiver:CompilerType,
			methodName:String, ?visited:Map<String, Bool>):Null<FallbackSignature> {
		var inner = BuiltinMemberLookup.unwrapNullable(receiver);
		var builtinHit = BuiltinMemberLookup.findMethod(service, inner, methodName);
		if (builtinHit != null)
			return formatAstMethodSignature(service, builtinHit.state, builtinHit.method, 1, builtinHit.typeParams);
		return switch inner {
			case TInstance(Class, declaration, _):
				var name = declaration.name,
					seen = visited ?? [];
				if (seen.exists(name))
					return null;
				seen.set(name, true);
				var found:Null<FallbackSignature> = null;
				function inspect(modState:ModuleState):Void {
					if (found != null)
						return;
					var ast = LanguageService.effectiveAst(modState);
					if (ast == null)
						return;
					for (classDecl in ast.classes)
						if (classDecl.name == name
							|| ModuleCanonicalizer.typePath(modState.name, ast.packageName, classDecl.name,
							classDecl.visibility) == name) {
							if (methodName == "with" && classDecl.isStruct == true) {
								var params:Array<String> = [];
								for (field in classDecl.fields)
									if (!field.isStatic)
										params.push('?${field.name}:${LanguageService.fieldTypeText(modState, ast, classDecl.name, field)}');
								var shortName = LanguageService.sourceName(classDecl.name);
								found = {
									signature: {
										label: 'with(${params.join(", ")}):$shortName',
										parameters: params,
										result: shortName
									},
									documentation: 'Returns a copy of `$shortName` with the specified fields updated.',
									parameterDocumentation: null
								};
								return;
							}
							for (method in classDecl.methods)
								if (!method.isStatic && method.name == methodName) {
									found = formatAstMethodSignature(service, modState, method, 0, null);
									return;
								}
							if (classDecl.base != null)
								found = resolveReceiverMethodSignature(service,
									TInstance(Class, DeclarationId.of(ModuleCanonicalizer.astTypeName(classDecl.base)),
									[]),
									methodName, seen);
						}
				}
				var direct = service.compiler.modules.get(name);
				if (direct != null)
					inspect(direct);
				if (found == null) {
					var dot = name.lastIndexOf(".");
					if (dot > 0) {
						var parentMod = service.compiler.modules.get(name.substr(0, dot));
						if (parentMod != null && parentMod != direct)
							inspect(parentMod);
					}
				}
				if (found == null)
					for (modState in service.compiler.modules) {
						inspect(modState);
						if (found != null)
							break;
					}
				found;
			case TInstance(Interface, declaration, _):
				var name = declaration.name,
					found:Null<FallbackSignature> = null;
				for (modState in service.compiler.modules) {
					var ast = LanguageService.effectiveAst(modState);
					if (ast == null)
						continue;
					for (iface in ast.interfaces)
						if (iface.name == name
							|| ModuleCanonicalizer.typePath(modState.name, ast.packageName, iface.name,
							iface.visibility) == name)
							for (method in iface.methods)
								if (method.name == methodName) {
									var params = [for (arg in method.arguments)
										(AstPredicates.isOptionalArgument(arg) ? "?" : "") + arg.name + ":"
										+ LanguageService.typeName(arg.type)];
									var res = LanguageService.typeName(method.result);
									found = {
										signature: {
											label: '${method.name}(${params.join(", ")}):$res',
											parameters: params,
											result: res
										},
										documentation: null,
										parameterDocumentation: null
									};
									break;
								}
					if (found != null)
						break;
				}
				found;
			case TInstance(Enum, declaration, _):
				var name = declaration.name,
					found:Null<FallbackSignature> = null;
				for (modState in service.compiler.modules) {
					var ast = LanguageService.effectiveAst(modState);
					if (ast == null)
						continue;
					for (enumDecl in ast.enums)
						if (enumDecl.name == name
							|| ModuleCanonicalizer.typePath(modState.name, ast.packageName, enumDecl.name,
							enumDecl.visibility) == name)
							for (method in enumDecl.methods ?? [])
								if (!method.isStatic && method.name == methodName) {
									found = formatAstMethodSignature(service, modState, method, 0, null);
									break;
								}
					if (found != null)
						break;
				}
				found;
			default: null;
		};
	}

	static function resolveStaticMethodSignature(service:LanguageService, currentState:ModuleState, owner:String,
			methodName:String):Null<FallbackSignature> {
		var found:Null<FallbackSignature> = null;
		function inspect(modState:ModuleState):Void {
			if (found != null)
				return;
			var ast = LanguageService.effectiveAst(modState);
			if (ast == null)
				return;
			for (classDecl in ast.classes)
				if ((modState == currentState && classDecl.name == owner)
					|| classDecl.name == owner
					|| ModuleCanonicalizer.typePath(modState.name, ast.packageName, classDecl.name,
					classDecl.visibility) == owner)
					for (method in classDecl.methods)
						if (method.isStatic && method.name == methodName) {
							found = formatAstMethodSignature(service, modState, method, 0, null);
							return;
						}
		}
		var direct = service.compiler.modules.get(owner);
		if (direct != null)
			inspect(direct);
		if (found == null)
			for (modState in service.compiler.modules) {
				inspect(modState);
				if (found != null)
					break;
			}
		return found;
	}

	static function resolveConstructorSignature(service:LanguageService, currentState:ModuleState,
			owner:String):Null<FallbackSignature> {
		var resolvedName = owner;
		var currentAst = LanguageService.effectiveAst(currentState);
		if (currentAst != null)
			for (entry in currentAst.imports)
				if ((entry.alias ?? LanguageService.sourceName(entry.path)) == owner) {
					resolvedName = entry.path;
					break;
				}
		var found:Null<FallbackSignature> = null;
		function inspect(modState:ModuleState):Void {
			if (found != null)
				return;
			var ast = LanguageService.effectiveAst(modState);
			if (ast == null)
				return;
			for (classDecl in ast.classes)
				if ((modState == currentState && classDecl.name == owner)
					|| classDecl.name == resolvedName
					|| ModuleCanonicalizer.typePath(modState.name, ast.packageName, classDecl.name,
					classDecl.visibility) == resolvedName) {
					for (method in classDecl.methods)
						if (!method.isStatic && method.name == "new") {
							found = formatAstMethodSignature(service, modState, method, 0, null);
							return;
						}
					if (classDecl.isStruct == true) {
						var params:Array<String> = [];
						for (field in classDecl.fields)
							if (!field.isStatic) {
								var prefix = field.initializer != null ? "?" : "";
								params.push('$prefix${field.name}:${LanguageService.fieldTypeText(modState, ast, classDecl.name, field)}');
							}
						var shortName = LanguageService.sourceName(classDecl.name);
						found = {
							signature: {
								label: '$shortName(${params.join(", ")})',
								parameters: params,
								result: shortName
							},
							documentation: null,
							parameterDocumentation: null
						};
						return;
					}
				}
		}
		inspect(currentState);
		if (found == null) {
			var direct = service.compiler.modules.get(resolvedName);
			if (direct != null && direct != currentState)
				inspect(direct);
		}
		if (found == null)
			for (modState in service.compiler.modules) {
				if (modState == currentState)
					continue;
				inspect(modState);
				if (found != null)
					break;
			}
		return found;
	}

	static function formatAstMethodSignature(service:LanguageService, modState:ModuleState, method:AstFunction,
			firstArg:Int, names:Null<Map<String, String>>):FallbackSignature {
		var params:Array<String> = [];
		for (index in firstArg...method.arguments.length) {
			var arg = method.arguments[index];
			var prefix = AstPredicates.isOptionalArgument(arg) ? "?" : "";
			params.push('$prefix${arg.name}:${LanguageService.typeName(arg.type, names)}');
		}
		var res = LanguageService.typeName(method.result, names);
		var doc = service.documentationFor(modState, method.span);
		var paramDocs = doc == null ? null : [for (index in firstArg...method.arguments.length)
			doc.parameters.get(method.arguments[index].name)];
		return {
			signature: {
				label: '${method.name}(${params.join(", ")}):$res',
				parameters: params,
				result: res
			},
			documentation: doc == null || doc.markdown.length == 0 ? null : doc.markdown,
			parameterDocumentation: paramDocs
		};
	}

	static function enclosingCallOpen(tokens:TokenTable, position:Int):Int
		return callOpenToken(tokens, position);

	static function parseParameter(parameter:String):{name:String, type:String, optional:Bool} {
		var separator = parameter.indexOf(":"),
			rawName = separator < 0 ? parameter : parameter.substring(0, separator),
			type = separator < 0 ? "" : parameter.substring(separator + 1),
			optional = StringTools.startsWith(rawName, "?");
		return {
			name: optional ? rawName.substr(1) : rawName,
			type: type,
			optional: optional
		};
	}

	static function isCallOpenToken(tokens:TokenTable, openIndex:Int):Bool {
		if (openIndex < 1)
			return false;
		var callee = openIndex - 1,
			calleeKind = tokens.kind(TokenId.ofRow(callee));
		if (calleeKind == Greater) {
			var depth = 0;
			while (callee >= 0) {
				var kind = tokens.kind(TokenId.ofRow(callee));
				if (kind == Greater)
					depth++;
				else if (kind == Less) {
					depth--;
					if (depth == 0)
						break;
				} else if (kind != Identifier && kind != TypeInt && kind != TypeBool && kind != TypeFloat
					&& kind != TypeString && kind != Void && kind != Comma && kind != Dot && kind != Question)
					return false;
				callee--;
			}
			if (depth != 0 || callee < 1)
				return false;
			callee--;
			calleeKind = tokens.kind(TokenId.ofRow(callee));
		}
		if (calleeKind != Identifier && calleeKind != New)
			return false;
		if (callee > 0 && tokens.kind(TokenId.ofRow(callee - 1)) == Function)
			return false;
		return true;
	}

	/**
	 * When `position` is at the start of a call argument (e.g. `Cell(3, |)`, `start.with(|)`, `Cell(3, c|)`),
	 * returns the enclosing `(` token index, parameter names already passed by name in earlier arguments,
	 * and the count of earlier positional arguments. Returns null inside `{...}`/`[...]`, after `.`/`?.`,
	 * or on the value side of `name:`.
	 */
	static function callArgumentContext(tokens:TokenTable, position:Int):Null<{
		open:Int,
		usedNames:Map<String, Bool>,
		positionalCount:Int
	}> {
		var index = tokens.length - 1;
		while (index >= 0 && tokens.start(TokenId.ofRow(index)) >= position)
			index--;
		// Walk back to the innermost unclosed delimiter; abort if inside `{...}` or `[...]`.
		var parenDepth = 0, braceDepth = 0, bracketDepth = 0, open = -1;
		var cursor = index;
		while (cursor >= 0) {
			switch tokens.kind(TokenId.ofRow(cursor)) {
				case RightParen:
					parenDepth++;
				case LeftParen:
					if (parenDepth == 0) {
						if (braceDepth > 0 || bracketDepth > 0)
							return null;
						open = cursor;
						break;
					}
					parenDepth--;
				case RightBrace:
					braceDepth++;
				case LeftBrace:
					if (braceDepth == 0 && parenDepth == 0 && bracketDepth == 0)
						return null;
					if (braceDepth > 0)
						braceDepth--;
				case RightBracket:
					bracketDepth++;
				case LeftBracket:
					if (bracketDepth == 0 && parenDepth == 0 && braceDepth == 0)
						return null;
					if (bracketDepth > 0)
						bracketDepth--;
				default:
			}
			cursor--;
		}
		if (open < 1 || !isCallOpenToken(tokens, open))
			return null;
		// Exclude a single identifier prefix token ending right at `position` (e.g. `Cell(3, c|)`).
		var limit = index;
		if (limit > open) {
			var lastTok = TokenId.ofRow(limit);
			if (tokens.kind(lastTok) == Identifier && tokens.end(lastTok) >= position)
				limit--;
		}
		var depth = 0,
			usedNames:Map<String, Bool> = [],
			positionalCount = 0,
			argStart = open + 1,
			cur = open + 1;
		while (cur <= limit) {
			var kind = tokens.kind(TokenId.ofRow(cur));
			switch kind {
				case LeftParen, LeftBracket, LeftBrace:
					depth++;
				case RightParen, RightBracket, RightBrace:
					if (depth > 0)
						depth--;
				case Comma:
					if (depth == 0) {
						if (argStart < cur && tokens.kind(TokenId.ofRow(argStart)) == Identifier
							&& argStart + 1 < cur && tokens.kind(TokenId.ofRow(argStart + 1)) == Colon)
							usedNames.set(tokens.text(TokenId.ofRow(argStart)), true);
						else if (argStart < cur)
							positionalCount++;
						argStart = cur + 1;
					}
				default:
			}
			cur++;
		}
		// Any remaining token in the current argument before cursor (e.g. `col:` value side or `1 + `)
		// means the cursor is NOT at the start of a named argument label.
		if (argStart <= limit)
			return null;
		return {open: open, usedNames: usedNames, positionalCount: positionalCount};
	}

	/** Whether `tokenIndex` sits on a named-argument label (`name:`) directly inside a call argument list. */
	static function isAtNamedArgLabel(tokens:TokenTable, tokenIndex:Int):Bool {
		if (tokenIndex < 1 || tokenIndex + 1 >= tokens.length)
			return false;
		if (tokens.kind(TokenId.ofRow(tokenIndex)) != Identifier
			|| tokens.kind(TokenId.ofRow(tokenIndex + 1)) != Colon)
			return false;
		var prevKind = tokens.kind(TokenId.ofRow(tokenIndex - 1));
		if (prevKind != LeftParen && prevKind != Comma)
			return false;
		var open = callOpenToken(tokens, tokens.start(TokenId.ofRow(tokenIndex)));
		return open >= 1 && isCallOpenToken(tokens, open);
	}

	static function callOpenToken(tokens:TokenTable, position:Int):Int {
		var depth = 0;
		var index = tokens.length - 1;
		while (index >= 0 && tokens.start(TokenId.ofRow(index)) >= position)
			index--;
		while (index >= 0) {
			switch tokens.kind(TokenId.ofRow(index)) {
				case RightParen:
					depth++;
				case LeftParen:
					if (depth == 0)
						return index;
					depth--;
				default:
			}
			index--;
		}
		return -1;
	}

	static function activeCallParameter(tokens:TokenTable, open:Int, position:Int,
			?parameters:Array<String>):Int {
		var depth = 0, active = 0, argStart = open + 1;
		for (index in open + 1...tokens.length) {
			var token = TokenId.ofRow(index);
			if (tokens.start(token) >= position)
				break;
			switch tokens.kind(token) {
				case LeftParen, LeftBracket, LeftBrace:
					depth++;
				case RightParen, RightBracket, RightBrace:
					if (depth > 0)
						depth--;
				case Comma:
					if (depth == 0) {
						active++;
						argStart = index + 1;
					}
				default:
			}
		}
		// Named argument matching (`col: 2` highlights `?col:Int` regardless of positional slot).
		if (parameters != null && argStart + 1 < tokens.length) {
			var nameTok = TokenId.ofRow(argStart);
			var colonTok = TokenId.ofRow(argStart + 1);
			if (tokens.start(nameTok) < position && tokens.kind(nameTok) == Identifier
				&& tokens.kind(colonTok) == Colon) {
				var argName = tokens.text(nameTok);
				for (i in 0...parameters.length) {
					var p = parameters[i];
					var colon = p.indexOf(":");
					var pName = colon < 0 ? p : p.substring(0, colon);
					if (StringTools.startsWith(pName, "?"))
						pName = pName.substr(1);
					if (pName == argName)
						return i;
				}
			}
		}
		return active;
	}
}
