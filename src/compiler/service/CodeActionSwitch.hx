package compiler.service;

import compiler.service.CodeActionText;

import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.modules.ModuleState;
import compiler.semantic.ModuleCanonicalizer;
import compiler.service.LanguageService.CodeAction;
import compiler.syntax.Ast.AstEnum;
import compiler.syntax.TokenTable;
import compiler.types.Monomorphs;

/**
 * Code-action fixes that fill missing `switch` cases (payload enums, raw enums, `Result`,
 * `Option`, `Bool`, enum abstracts, and `Null<Enum>`) from either compiler diagnostics or source analysis.
 */
@:allow(compiler.service)
class CodeActionSwitch {
	static function addSwitchCoverageFixes(service:LanguageService, state:ModuleState, diagnostic:Diagnostic,
			result:Array<CodeAction>):Bool {
		var message = diagnostic.message,
			isEnum = false,
			missingText:Null<String> = null,
			needsDefault = false,
			rawPattern = false;
		if ((message).startsWith("Enum switch is missing cases: ")) {
			isEnum = true;
			missingText = CodeActionText.substr(message, "Enum switch is missing cases: ".byteLength());
		} else if ((message).startsWith("Enum abstract switch is missing values: ")) {
			missingText = CodeActionText.substr(message, "Enum abstract switch is missing values: ".byteLength());
		} else if ((message).startsWith("Bool switch is missing cases: ")) {
			missingText = CodeActionText.substr(message, "Bool switch is missing cases: ".byteLength());
		} else if ((message).startsWith("Tuple switch is missing cases: ")) {
			rawPattern = true;
			missingText = CodeActionText.substr(message, "Tuple switch is missing cases: ".byteLength());
		} else if ((message).startsWith("Structure switch is missing cases: ")) {
			rawPattern = true;
			missingText = CodeActionText.substr(message, "Structure switch is missing cases: ".byteLength());
		} else if ((message).startsWith("Switch is missing cases: ")) {
			rawPattern = true;
			missingText = CodeActionText.substr(message, "Switch is missing cases: ".byteLength());
		} else if (message == "Switch expression requires a default branch") {
			needsDefault = true;
		} else {
			return false;
		}

		var file = diagnostic.span.file,
			tokens = LanguageService.effectiveTokens(state);
		if (tokens == null || tokens.length == 0)
			return false;
		var switchBounds = findSwitchBounds(tokens, diagnostic.span);
		if (switchBounds == null)
			return false;
		var openBraceOffset = tokens.start(TokenId.ofRow(switchBounds.openBrace)),
			closeBraceOffset = tokens.start(TokenId.ofRow(switchBounds.closeBrace));
		if (closeBraceOffset < 0 || closeBraceOffset > file.bytes.length)
			return false;

		var arms:Array<String>, title:String, fixId:String;
		if (needsDefault) {
			arms = ["default:"];
			title = "Add default branch";
			fixId = "add-default-branch";
		} else {
			var missingCases = rawPattern ? [(missingText == null ? "" : missingText).trim()]
				: splitMissingCases(missingText == null ? "" : missingText);
			if (missingCases.length == 0 || missingCases[0].byteLength() == 0)
				return false;
			var existing = inspectSwitchCases(tokens, switchBounds.openBrace, switchBounds.closeBrace);
			state = service.ensureBodiesIndexed(state, null, diagnostic.span.start);
			var enumDecl = isEnum ? findSwitchEnum(service, state, tokens, switchBounds.switchIndex,
				switchBounds.openBrace, missingCases, existing.cases, existing.qualifier) : null;
			var qualifierPrefix = existing.qualifier == null ? "" : existing.qualifier + ".";
			arms = [];
			for (missingName in missingCases) {
				if (rawPattern || missingName == "null" || missingName == "true" || missingName == "false"
					|| CodeActionText.find(missingName, "(") >= 0 || CodeActionText.find(missingName, ".") >= 0) {
					arms.push(missingName == "_" ? "default:" : 'case $missingName:');
					continue;
				}
				var paramCount = enumCaseParamCount(enumDecl, missingName);
				if (paramCount < 0 && isEnum)
					paramCount = preludeEnumCaseParamCount(missingName, missingCases, existing.cases);
				if (paramCount > 0) {
					var wildcards = [for (_ in 0...paramCount) "_"].join(", ");
					arms.push('case $qualifierPrefix$missingName($wildcards):');
				} else {
					arms.push('case $qualifierPrefix$missingName:');
				}
			}
			title = "Add missing switch cases";
			fixId = "add-missing-switch-cases";
		}

		var formatted = formatSwitchArmsInsertion(file, openBraceOffset, closeBraceOffset,
			switchBounds.firstCase < 0 ? -1 : tokens.start(TokenId.ofRow(switchBounds.firstCase)), arms);
		result.push({
			id: diagnostic.code + ":" + fixId,
			title: title,
			diagnostic: diagnostic,
			preferred: true,
			kind: "quickfix",
			edits: [
				{
					path: file.path,
					span: new SourceSpan(file, formatted.offset, formatted.offset),
					replacement: formatted.text,
					revision: state.revision,
					stale: false
				}
			]
		});
		return true;
	}

	static function addMissingSwitchCasesFromSource(service:LanguageService, state:ModuleState, start:Int, end:Int,
			result:Array<CodeAction>):Void {
		var tokens = LanguageService.effectiveTokens(state);
		if (tokens == null || tokens.length == 0)
			return;
		var file = state.source;
		var bounds = findEnclosingSwitch(tokens, start, end);
		if (bounds == null)
			return;
		var openBrace = bounds.openBrace,
			closeBrace = bounds.closeBrace;
		var scan = inspectSwitchCoverage(tokens, openBrace, closeBrace);
		if (scan.hasDefault || scan.hasCatchAll)
			return;
		var allCases:Array<String> = [];
		var enumDecl:Null<AstEnum> = null;
		state = service.ensureBodiesIndexed(state, null, start);
		var model = service.modelOf(state);
		if (model != null) {
			var subjectIndex = bounds.switchIndex + 1;
			while (subjectIndex < openBrace && tokens.kind(TokenId.ofRow(subjectIndex)) == LeftParen)
				subjectIndex++;
			if (subjectIndex < openBrace) {
				var subjectType = model.index.typeAt(tokens.start(TokenId.ofRow(subjectIndex)));
				if (subjectType != null) {
					var followed = Monomorphs.follow(subjectType);
					var isNullable = followed.match(TNullable(_));
					var unwrapped = BuiltinMemberLookup.unwrapNullable(followed);
					switch unwrapped {
						case TBool:
							allCases = ["true", "false"];
						case TInstance(Enum, declId, _):
							enumDecl = lookupEnumByName(service, state, declId.name);
							if (enumDecl != null)
								allCases = [for (c in enumDecl.cases) c.name];
						case TAbstract(declId, _, _):
							allCases = lookupEnumAbstractCases(service, state, declId.name);
						default:
					}
					if (isNullable && allCases.length > 0 && allCases.indexOf("null") < 0)
						allCases.push("null");
				}
			}
		}
		if (allCases.length == 0 && scan.cases.length > 0) {
			enumDecl = findSwitchEnum(service, state, tokens, bounds.switchIndex, openBrace, [], scan.cases,
				scan.qualifier);
			if (enumDecl != null)
				allCases = [for (c in enumDecl.cases) c.name];
		}
		if (allCases.length == 0)
			return;
		var covered:Map<String, Bool> = [for (c in scan.cases) c => true];
		var missing = [for (c in allCases) if (!covered.exists(c)) c];
		if (missing.length == 0)
			return;
		var qualifierPrefix = scan.qualifier == null ? "" : scan.qualifier + ".";
		var arms:Array<String> = [];
		for (missingName in missing) {
			if (missingName == "true" || missingName == "false" || missingName == "null") {
				arms.push('case $missingName:');
				continue;
			}
			var paramCount = enumCaseParamCount(enumDecl, missingName);
			if (paramCount < 0)
				paramCount = preludeEnumCaseParamCount(missingName, missing, scan.cases);
			if (paramCount > 0) {
				var wildcards = [for (_ in 0...paramCount) "_"].join(", ");
				arms.push('case $qualifierPrefix$missingName($wildcards):');
			} else {
				arms.push('case $qualifierPrefix$missingName:');
			}
		}
		var formatted = formatSwitchArmsInsertion(file, tokens.start(TokenId.ofRow(openBrace)),
			tokens.start(TokenId.ofRow(closeBrace)),
			bounds.firstCase < 0 ? -1 : tokens.start(TokenId.ofRow(bounds.firstCase)), arms);
		result.push({
			id: DiagnosticCode.COVERAGE_THROW_OR_EXTERN + ":add-missing-switch-cases",
			title: "Add missing switch cases",
			diagnostic: null,
			preferred: true,
			kind: "quickfix",
			edits: [
				{
					path: file.path,
					span: new SourceSpan(file, formatted.offset, formatted.offset),
					replacement: formatted.text,
					revision: state.revision,
					stale: false
				}
			]
		});
	}

	static function findSwitchBounds(tokens:TokenTable, span:SourceSpan):Null<{
		switchIndex:Int,
		openBrace:Int,
		closeBrace:Int,
		firstCase:Int
	}> {
		var switchIndex = -1;
		for (index in 0...tokens.length) {
			var tok = TokenId.ofRow(index);
			if (tokens.start(tok) < span.start)
				continue;
			if (tokens.start(tok) > span.end)
				break;
			if (tokens.kind(tok) == Switch) {
				switchIndex = index;
				break;
			}
		}
		if (switchIndex < 0)
			return null;
		// Walk past the switch subject (respecting parens/brackets) to the opening `{`.
		var openBrace = -1, depth = 0, cursor = switchIndex + 1;
		while (cursor < tokens.length) {
			var kind = tokens.kind(TokenId.ofRow(cursor));
			switch kind {
				case LeftParen, LeftBracket:
					depth++;
				case RightParen, RightBracket:
					if (depth > 0)
						depth--;
				case LeftBrace:
					if (depth == 0) {
						openBrace = cursor;
						break;
					}
					depth++;
				case RightBrace:
					if (depth > 0)
						depth--;
				case Eof:
					break;
				default:
			}
			cursor++;
		}
		if (openBrace < 0)
			return null;
		var braceDepth = 1, closeBrace = -1, firstCase = -1;
		cursor = openBrace + 1;
		while (cursor < tokens.length && braceDepth > 0) {
			var kind = tokens.kind(TokenId.ofRow(cursor));
			switch kind {
				case LeftBrace:
					braceDepth++;
				case RightBrace:
					braceDepth--;
					if (braceDepth == 0) {
						closeBrace = cursor;
						break;
					}
				case Case:
					if (braceDepth == 1 && firstCase < 0)
						firstCase = cursor;
				case Eof:
					break;
				default:
			}
			cursor++;
		}
		return closeBrace < 0 ? null : {
			switchIndex: switchIndex,
			openBrace: openBrace,
			closeBrace: closeBrace,
			firstCase: firstCase
		};
	}

	static function splitMissingCases(list:String):Array<String> {
		var result:Array<String> = [], depth = 0, start = 0;
		for (index in 0...list.byteLength()) {
			var c = CodeActionText.byteAt(list, index);
			if (c == "(".code || c == "[".code || c == "{".code)
				depth++;
			else if ((c == ")".code || c == "]".code || c == "}".code) && depth > 0)
				depth--;
			else if (c == ",".code && depth == 0) {
				var item = (CodeActionText.substring(list, start, index)).trim();
				if (item.byteLength() > 0)
					result.push(item);
				start = index + 1;
			}
		}
		var tail = (CodeActionText.substring(list, start)).trim();
		if (tail.byteLength() > 0)
			result.push(tail);
		return result;
	}

	static function inspectSwitchCases(tokens:TokenTable, openBrace:Int, closeBrace:Int):{
		cases:Array<String>,
		qualifier:Null<String>
	} {
		var cases:Array<String> = [],
			qualifier:Null<String> = null,
			mixedQualifiers = false,
			braceDepth = 1,
			cursor = openBrace + 1;
		while (cursor < closeBrace) {
			var kind = tokens.kind(TokenId.ofRow(cursor));
			if (kind == LeftBrace) {
				braceDepth++;
			} else if (kind == RightBrace) {
				braceDepth--;
			} else if (kind == Case && braceDepth == 1 && cursor + 1 < closeBrace) {
				var first = TokenId.ofRow(cursor + 1);
				if (tokens.kind(first) == Identifier) {
					if (cursor + 3 < closeBrace && tokens.kind(TokenId.ofRow(cursor + 2)) == Dot
						&& tokens.kind(TokenId.ofRow(cursor + 3)) == Identifier) {
						var qual = tokens.text(first),
							caseName = tokens.text(TokenId.ofRow(cursor + 3));
						cases.push(caseName);
						if (qualifier == null)
							qualifier = qual;
						else if (qualifier != qual)
							mixedQualifiers = true;
					} else {
						var caseName = tokens.text(first);
						if (caseName != "null" && caseName != "_") {
							cases.push(caseName);
							if (qualifier != null)
								mixedQualifiers = true;
						}
					}
				}
			}
			cursor++;
		}
		return {cases: cases, qualifier: mixedQualifiers ? null : qualifier};
	}

	static function findSwitchEnum(service:LanguageService, state:ModuleState, tokens:TokenTable, switchIndex:Int,
			openBrace:Int, missingCases:Array<String>, existingCases:Array<String>,
			qualifier:Null<String>):Null<AstEnum> {
		// 1. Try subject type from the semantic model when available.
		var model = service.modelOf(state);
		if (model != null) {
			var subjectIndex = switchIndex + 1;
			while (subjectIndex < openBrace && tokens.kind(TokenId.ofRow(subjectIndex)) == LeftParen)
				subjectIndex++;
			if (subjectIndex < openBrace) {
				var subjectType = model.index.typeAt(tokens.start(TokenId.ofRow(subjectIndex)));
				if (subjectType != null) {
					var unwrapped = BuiltinMemberLookup.unwrapNullable(Monomorphs.follow(subjectType));
					switch unwrapped {
						case TInstance(Enum, declId, _):
							var found = lookupEnumByName(service, state, declId.name);
							if (found != null)
								return found;
						default:
					}
				}
			}
		}
		// 2. Match against enums in the current module, imported modules, and loaded workspace/stdlib modules.
		var required:Array<String> = [];
		for (name in missingCases)
			if (name != "null" && !name.contains("(") && !name.contains(".") && required.indexOf(name) < 0)
				required.push(name);
		for (name in existingCases)
			if (required.indexOf(name) < 0)
				required.push(name);
		if (required.length == 0)
			return null;

		function matches(enumDecl:AstEnum):Bool {
			if (qualifier != null && enumDecl.name != qualifier
				&& LanguageService.sourceName(enumDecl.name) != qualifier)
				return false;
			for (name in required)
				if (enumCaseParamCount(enumDecl, name) < 0)
					return false;
			return true;
		}

		var ast = LanguageService.effectiveAst(state);
		if (ast != null) {
			for (enumDecl in ast.enums)
				if (matches(enumDecl))
					return enumDecl;
			for (entry in ast.imports) {
				var modState = service.compiler.modules.get(entry.path);
				if (modState == null) {
					var dot = CodeActionText.findLast(entry.path, ".");
					if (dot > 0)
						modState = service.compiler.modules.get(CodeActionText.substr(entry.path, 0, dot));
				}
				if (modState != null) {
					var importedAst = LanguageService.effectiveAst(modState);
					if (importedAst != null)
						for (enumDecl in importedAst.enums)
							if (matches(enumDecl))
								return enumDecl;
				}
			}
		}
		for (modState in service.compiler.modules) {
			var modAst = LanguageService.effectiveAst(modState);
			if (modAst == null)
				continue;
			for (enumDecl in modAst.enums)
				if (matches(enumDecl))
					return enumDecl;
		}
		return null;
	}

	static function lookupEnumByName(service:LanguageService, currentState:ModuleState, name:String):Null<AstEnum> {
		function inModule(modState:ModuleState):Null<AstEnum> {
			var ast = LanguageService.effectiveAst(modState);
			if (ast == null)
				return null;
			for (enumDecl in ast.enums)
				if (enumDecl.name == name
					|| ModuleCanonicalizer.typePath(modState.name, ast.packageName, enumDecl.name,
					enumDecl.visibility) == name)
					return enumDecl;
			return null;
		}
		var local = inModule(currentState);
		if (local != null)
			return local;
		var direct = service.compiler.modules.get(name);
		if (direct != null) {
			var hit = inModule(direct);
			if (hit != null)
				return hit;
		}
		var dot = CodeActionText.findLast(name, ".");
		if (dot > 0) {
			var parent = service.compiler.modules.get(CodeActionText.substr(name, 0, dot));
			if (parent != null) {
				var hit = inModule(parent);
				if (hit != null)
					return hit;
			}
		}
		for (modState in service.compiler.modules) {
			var hit = inModule(modState);
			if (hit != null)
				return hit;
		}
		return null;
	}

	static function enumCaseParamCount(enumDecl:Null<AstEnum>, caseName:String):Int {
		if (enumDecl == null)
			return -1;
		for (item in enumDecl.cases)
			if (item.name == caseName)
				return item.params.length;
		return -1;
	}

	static function preludeEnumCaseParamCount(missingName:String, missingCases:Array<String>,
			existingCases:Array<String>):Int {
		if ((missingName == "Err" || missingName == "Ok")
			&& (existingCases.indexOf("Ok") >= 0 || existingCases.indexOf("Err") >= 0
			|| (missingCases.indexOf("Ok") >= 0 && missingCases.indexOf("Err") >= 0)))
			return 1;
		if (missingName == "Some"
			&& (existingCases.indexOf("None") >= 0 || missingCases.indexOf("None") >= 0))
			return 1;
		if (missingName == "None"
			&& (existingCases.indexOf("Some") >= 0 || missingCases.indexOf("Some") >= 0))
			return 0;
		return -1;
	}

	static function formatSwitchArmsInsertion(file:SourceFile, openBraceOffset:Int, closeBraceOffset:Int,
			firstCaseOffset:Int, arms:Array<String>):{
				offset:Int,
				text:String
			} {
		var bodySlice = file.slice(openBraceOffset, closeBraceOffset),
			isMultiline = CodeActionText.find(bodySlice, "\n") >= 0;
		if (!isMultiline) {
			var parts = [for (arm in arms) '$arm throw "TODO";'].join(" ");
			var prevByte = closeBraceOffset > 0 ? file.bytes.get(closeBraceOffset - 1) : 0;
			if (prevByte == " ".code || prevByte == "\t".code)
				return {offset: closeBraceOffset, text: parts + " "};
			if (prevByte == "{".code)
				return {offset: closeBraceOffset, text: " " + parts + " "};
			return {offset: closeBraceOffset, text: " " + parts};
		}
		var newline = CodeActionText.find(file.text, "\r\n") >= 0 ? "\r\n" : "\n",
			closeLineStart = SourceEdits.lineStartAt(file, closeBraceOffset),
			closeOnOwnLine = SourceEdits.isBlank(file, closeLineStart, closeBraceOffset),
			closeIndent = closeOnOwnLine ? file.slice(closeLineStart,
				closeBraceOffset) : CodeActionSyntax.leadingWhitespace(file,
				closeLineStart),
			caseIndent:Null<String> = null;
		if (firstCaseOffset >= 0) {
			var caseLineStart = SourceEdits.lineStartAt(file, firstCaseOffset);
			if (SourceEdits.isBlank(file, caseLineStart, firstCaseOffset))
				caseIndent = file.slice(caseLineStart, firstCaseOffset);
		}
		var stepIndent = "\t";
		if (caseIndent != null && caseIndent.byteLength() > closeIndent.byteLength()
			&& (caseIndent).startsWith(closeIndent))
			stepIndent = CodeActionText.substr(caseIndent, closeIndent.byteLength());
		else if (CodeActionText.find(closeIndent, " ") >= 0 && CodeActionText.find(closeIndent, "\t") < 0)
			stepIndent = closeIndent.byteLength() == 2 ? "  " : "    ";
		if (caseIndent == null)
			caseIndent = closeIndent + stepIndent;
		var bodyIndent = caseIndent + stepIndent,
			buf = new std.text.StringBuilder();
		if (!closeOnOwnLine)
			buf.append(newline);
		for (arm in arms) {
			buf.append(caseIndent);
			buf.append(arm);
			buf.append(newline);
			buf.append(bodyIndent);
			buf.append('throw "TODO";');
			buf.append(newline);
		}
		if (!closeOnOwnLine)
			buf.append(closeIndent);
		return {offset: closeOnOwnLine ? closeLineStart : closeBraceOffset, text: buf.toString()};
	}

	static function findEnclosingSwitch(tokens:TokenTable, start:Int, end:Int):Null<{
		switchIndex:Int,
		openBrace:Int,
		closeBrace:Int,
		firstCase:Int
	}> {
		var best:Null<{switchIndex:Int, openBrace:Int, closeBrace:Int, firstCase:Int}> = null;
		var bestSize = 0x7fffffff;
		for (index in 0...tokens.length) {
			var tok = TokenId.ofRow(index);
			if (tokens.kind(tok) != Switch)
				continue;
			var swStart = tokens.start(tok);
			if (swStart > start)
				break;
			var openBrace = -1, depth = 0, cursor = index + 1;
			while (cursor < tokens.length) {
				switch tokens.kind(TokenId.ofRow(cursor)) {
					case LeftParen, LeftBracket:
						depth++;
					case RightParen, RightBracket:
						if (depth > 0)
							depth--;
					case LeftBrace:
						if (depth == 0) {
							openBrace = cursor;
							break;
						}
						depth++;
					case RightBrace:
						if (depth > 0)
							depth--;
					case Eof:
						break;
					default:
				}
				cursor++;
			}
			if (openBrace < 0)
				continue;
			var braceDepth = 1, closeBrace = -1, firstCase = -1;
			cursor = openBrace + 1;
			while (cursor < tokens.length && braceDepth > 0) {
				switch tokens.kind(TokenId.ofRow(cursor)) {
					case LeftBrace:
						braceDepth++;
					case RightBrace:
						braceDepth--;
						if (braceDepth == 0) {
							closeBrace = cursor;
							break;
						}
					case Case:
						if (braceDepth == 1 && firstCase < 0)
							firstCase = cursor;
					case Eof:
						break;
					default:
				}
				cursor++;
			}
			if (closeBrace < 0)
				continue;
			var swEnd = tokens.end(TokenId.ofRow(closeBrace));
			if (swStart <= start && end <= swEnd) {
				var size = swEnd - swStart;
				if (size < bestSize) {
					bestSize = size;
					best = {
						switchIndex: index,
						openBrace: openBrace,
						closeBrace: closeBrace,
						firstCase: firstCase
					};
				}
			}
		}
		return best;
	}

	static function inspectSwitchCoverage(tokens:TokenTable, openBrace:Int, closeBrace:Int):{
		cases:Array<String>,
		qualifier:Null<String>,
		hasDefault:Bool,
		hasCatchAll:Bool
	} {
		var cases:Array<String> = [],
			qualifier:Null<String> = null,
			mixedQualifiers = false,
			hasDefault = false,
			hasCatchAll = false,
			braceDepth = 1,
			cursor = openBrace + 1;
		while (cursor < closeBrace) {
			var kind = tokens.kind(TokenId.ofRow(cursor));
			if (kind == LeftBrace) {
				braceDepth++;
			} else if (kind == RightBrace) {
				braceDepth--;
			} else if (kind == Default && braceDepth == 1) {
				hasDefault = true;
			} else if (kind == Case && braceDepth == 1 && cursor + 1 < closeBrace) {
				var first = TokenId.ofRow(cursor + 1);
				var firstKind = tokens.kind(first);
				if (firstKind == BoolTrue || firstKind == BoolFalse) {
					cases.push(firstKind == BoolTrue ? "true" : "false");
				} else if (firstKind == Identifier) {
					var text = tokens.text(first);
					if (text == "_") {
						if (cursor + 2 < closeBrace && tokens.kind(TokenId.ofRow(cursor + 2)) == Colon)
							hasCatchAll = true;
					} else if (cursor + 3 < closeBrace && tokens.kind(TokenId.ofRow(cursor + 2)) == Dot
						&& tokens.kind(TokenId.ofRow(cursor + 3)) == Identifier) {
						var caseName = tokens.text(TokenId.ofRow(cursor + 3));
						cases.push(caseName);
						if (qualifier == null)
							qualifier = text;
						else if (qualifier != text)
							mixedQualifiers = true;
					} else if (text == "null") {
						cases.push("null");
					} else {
						cases.push(text);
						if (qualifier != null)
							mixedQualifiers = true;
					}
				}
			}
			cursor++;
		}
		return {
			cases: cases,
			qualifier: mixedQualifiers ? null : qualifier,
			hasDefault: hasDefault,
			hasCatchAll: hasCatchAll
		};
	}

	static function lookupEnumAbstractCases(service:LanguageService, currentState:ModuleState,
			name:String):Array<String> {
		function inModule(modState:ModuleState):Null<Array<String>> {
			var ast = LanguageService.effectiveAst(modState);
			if (ast == null)
				return null;
			for (abs in ast.abstracts) {
				if (abs.values == null && abs.isRawEnum != true)
					continue;
				if (abs.name == name
					|| ModuleCanonicalizer.typePath(modState.name, ast.packageName, abs.name, abs.visibility) == name) {
					var values:Array<String> = [];
					if (abs.values != null)
						for (value in abs.values)
							if (value.name.byteLength() > 0)
								values.push(value.name);
					if (values.length > 0)
						return values;
				}
			}
			return null;
		}
		var local = inModule(currentState);
		if (local != null)
			return local;
		for (modState in service.compiler.modules) {
			if (modState == currentState)
				continue;
			var hit = inModule(modState);
			if (hit != null)
				return hit;
		}
		return [];
	}
}
