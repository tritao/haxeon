package compiler.service;

import compiler.service.CodeActionText;

import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.core.UnresolvedNameKind;
import compiler.modules.ModuleState;
import compiler.semantic.ModuleCanonicalizer;
import compiler.service.LanguageService.CodeAction;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstEnum;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstInterface;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.AstVisibility;
import compiler.syntax.Token.TokenKind;
import compiler.syntax.TokenTable;
import compiler.types.Monomorphs;

/**
 * Code-action and quick-fix coordinator for `LanguageService`.
 * Dispatches switch coverage (`CodeActionSwitch`), auto-imports and import organization
 * (`CodeActionImports`), extract refactorings (`CodeActionExtract`), variable and function
 * inlining (`CodeActionInline`), everyday rewrites (`CodeActionRewrite`) and declarations generated from a use
 * (`CodeActionGenerate`), and implements lightweight diagnostic quick fixes directly.
 */
@:allow(compiler.service)
class LanguageServiceCodeActions {
	public static function codeActions(service:LanguageService, path:String, start:Int, end:Int,
			?failed:Array<Diagnostic>):Array<CodeAction> {
		var state = service.stateFor(path), result:Array<CodeAction> = [];
		if (state == null)
			return result;
		var diagnostics = service.shown(state);
		if (failed != null) {
			var seen:Map<String, Bool> = [for (diagnostic in diagnostics) diagnosticKey(diagnostic) => true];
			for (diagnostic in failed) {
				var shown = diagnostic.severity.match(Warning) ? service.compiler.leveledWarning(state,
					diagnostic) : diagnostic;
				if (shown == null || !Paths.equals(shown.span.file.physicalPath, state.source.physicalPath)
					|| seen.exists(diagnosticKey(shown)))
					continue;
				seen.set(diagnosticKey(shown), true);
				diagnostics.push(shown);
			}
		}
		var hasSwitchCoverageFix = false;
		for (diagnostic in diagnostics) {
			if (diagnostic.span.end < start || diagnostic.span.start > end)
				continue;
			for (fix in diagnostic.fixes)
				result.push({
					id: diagnostic.code + ":" + fix.id,
					title: fix.title,
					diagnostic: diagnostic,
					preferred: true,
					kind: "quickfix",
					edits: [for (edit in fix.edits)
						{
							path: edit.span.file.path,
							span: edit.span,
							replacement: edit.replacement,
							revision: state.revision,
							stale: false
						}]
				});
			if (diagnostic.code == DiagnosticCode.COVERAGE_THROW_OR_EXTERN) {
				if (CodeActionSwitch.addSwitchCoverageFixes(service, state, diagnostic, result))
					hasSwitchCoverageFix = true;
			} else if (diagnostic.code == DiagnosticCode.DROPPED_MUST_USE)
				addDiscardMustUseFix(state, diagnostic, result);
			else if (diagnostic.code == DiagnosticCode.UNUSED_PRIVATE && diagnostic.fixes.length == 0)
				addUnusedPrivateFix(state, diagnostic, result);
			else if (diagnostic.code == DiagnosticCode.DECLARATION_OR_MODIFIER)
				addMissingInterfaceMethodFixes(service, state, diagnostic, result);
			CodeActionGenerate.addGenerateFixes(service, state, diagnostic, result);
			if (diagnostic.importCandidates.length > 0) {
				CodeActionImports.addDiagnosticImportFixes(service, state, diagnostic, result);
			} else {
				var addedImport = CodeActionImports.addWorkspaceImportFixes(service, state, diagnostic, result);
				if (!addedImport && diagnostic.unresolvedName != null)
					addUnresolvedTypoFixes(service, state, diagnostic, result);
			}
		}
		if (!hasSwitchCoverageFix)
			CodeActionSwitch.addMissingSwitchCasesFromSource(service, state, start, end, result);
		CodeActionImports.addOrganizeImportsAction(service, state, result);
		addExplicitTypeAction(service, state, start, end, result);
		CodeActionExtract.addExtractLocalVariableAction(service, state, start, end, result);
		CodeActionExtract.addExtractFunctionAction(service, state, start, end, result);
		CodeActionInline.addInlineVariableAction(service, state, start, end, result);
		CodeActionInline.addInlineFunctionAction(service, state, start, end, result);
		CodeActionRewrite.addRewriteActions(service, state, start, end, result);
		CodeActionUi.addWidgetActions(service, state, start, end, result);
		return result;
	}

	static function diagnosticKey(diagnostic:Diagnostic):String
		return diagnostic.code + ":" + diagnostic.span.start + ":" + diagnostic.span.end + ":" + diagnostic.message;

	static function addDiscardMustUseFix(state:ModuleState, diagnostic:Diagnostic, result:Array<CodeAction>):Void {
		var file = diagnostic.span.file;
		if (diagnostic.span.start < 0 || diagnostic.span.start > file.bytes.length)
			return;
		result.push({
			id: diagnostic.code + ":discard-must-use",
			title: "Discard result with '_ = ...'",
			diagnostic: diagnostic,
			preferred: true,
			edits: [
				{
					path: file.path,
					span: new SourceSpan(file, diagnostic.span.start, diagnostic.span.start),
					replacement: "_ = ",
					revision: state.revision,
					stale: false
				}
			]
		});
	}

	static function addUnusedPrivateFix(state:ModuleState, diagnostic:Diagnostic, result:Array<CodeAction>):Void {
		var file = diagnostic.span.file;
		if (diagnostic.span.start < 0 || diagnostic.span.end <= diagnostic.span.start
			|| diagnostic.span.end > file.bytes.length)
			return;
		var name = file.slice(diagnostic.span.start, diagnostic.span.end);
		if (!CodeActionSyntax.isSimpleIdentifier(name) || (name).startsWith("_"))
			return;
		result.push({
			id: diagnostic.code + ":prefix-underscore",
			title: 'Rename to _$name',
			diagnostic: diagnostic,
			preferred: true,
			edits: [
				{
					path: file.path,
					span: diagnostic.span,
					replacement: "_" + name,
					revision: state.revision,
					stale: false
				}
			]
		});
	}

	static function addUnresolvedTypoFixes(service:LanguageService, state:ModuleState, diagnostic:Diagnostic,
			result:Array<CodeAction>):Void {
		var unresolved = diagnostic.unresolvedName;
		if (unresolved == null || unresolved.kind == UnresolvedNameKind.WantedModule
			|| unresolved.name.byteLength() < 2)
			return;
		var file = diagnostic.span.file;
		if (diagnostic.span.start < 0 || diagnostic.span.end <= diagnostic.span.start
			|| diagnostic.span.end > file.bytes.length)
			return;
		var written = file.slice(diagnostic.span.start, diagnostic.span.end);
		if (written != unresolved.name)
			return;
		var pool = collectScopeNames(service, state, unresolved.kind, diagnostic.span.start),
			maxDist = unresolved.name.byteLength() <= 3 ? 1 : 2,
			matches:Array<{name:String, distance:Int}> = [];
		for (candidate in pool.keys()) {
			if (candidate == unresolved.name || candidate.byteLength() == 0
				|| (candidate).startsWith("$") || (candidate).startsWith("__haxeon_"))
				continue;
			var delta = candidate.byteLength() - unresolved.name.byteLength();
			if (delta < -maxDist || delta > maxDist)
				continue;
			var dist = CodeActionSyntax.editDistance(unresolved.name, candidate);
			if (dist > 0 && dist <= maxDist)
				matches.push({name: candidate, distance: dist});
		}
		if (matches.length == 0)
			return;
		matches.sort((a, b) -> a.distance != b.distance
			? a.distance - b.distance : std.Comparison.compare(a.name, b.name));
		var limit = matches.length < 3 ? matches.length : 3;
		for (i in 0...limit) {
			var candidate = matches[i].name;
			result.push({
				id: diagnostic.code + ":typo:" + candidate,
				title: 'Change to \'$candidate\'',
				diagnostic: diagnostic,
				preferred: limit == 1,
				edits: [
					{
						path: file.path,
						span: diagnostic.span,
						replacement: candidate,
						revision: state.revision,
						stale: false
					}
				]
			});
		}
	}

	static function collectScopeNames(service:LanguageService, state:ModuleState, kind:UnresolvedNameKind,
			position:Int):Map<String, Bool> {
		var names:Map<String, Bool> = [];
		var wantsValue = kind == UnresolvedNameKind.WantedVariable || kind == UnresolvedNameKind.WantedFunction;
		var wantsType = kind == UnresolvedNameKind.WantedType || kind == UnresolvedNameKind.WantedClass
			|| kind == UnresolvedNameKind.WantedBaseClass || kind == UnresolvedNameKind.WantedInterface;
		var model = service.modelOf(state);
		if (wantsValue && model != null) {
			var ctx = model.index.completionContext(position);
			for (local in ctx.locals)
				names.set(local.name, true);
		}
		var ast:Null<AstProgram> = LanguageService.effectiveAst(state);
		if (ast != null) {
			if (wantsValue) {
				for (fn in ast.functions)
					names.set(fn.name, true);
				for (cls in ast.classes) {
					if (position >= cls.span.start && position <= cls.span.end) {
						for (field in cls.fields)
							names.set(field.name, true);
						for (method in cls.methods)
							if (method.name != "new")
								names.set(method.name, true);
					}
				}
				for (enumDecl in ast.enums)
					for (item in enumDecl.cases)
						names.set(item.name, true);
				for (builtin in ["println", "print", "trace"])
					names.set(builtin, true);
			}
			if (wantsType || kind == UnresolvedNameKind.WantedVariable) {
				for (cls in ast.classes)
					names.set(cls.name, true);
				for (enumDecl in ast.enums)
					names.set(enumDecl.name, true);
				for (iface in ast.interfaces)
					names.set(iface.name, true);
				for (alias in ast.aliases)
					names.set(alias.name, true);
				for (abs in ast.abstracts)
					names.set(abs.name, true);
				for (entry in ast.imports)
					names.set(entry.alias != null ? entry.alias : LanguageService.sourceName(entry.path), true);
			}
			if (wantsType)
				for (builtin in [
					"Int", "Int64", "Float", "Bool", "String", "Void", "Array", "Map", "Null", "Dynamic", "Result",
					"Option", "Exception", "Bytes"
				])
					names.set(builtin, true);
		}
		return names;
	}

	static function addExplicitTypeAction(service:LanguageService, state:ModuleState, start:Int, end:Int,
			result:Array<CodeAction>):Void {
		// Only trigger when the cursor or selection range is directly on a single declaration identifier.
		if (end - start > 128 || state.ast == null)
			return;
		state = service.ensureBodiesIndexed(state, null, start);
		var model = service.modelOf(state),
			tokens = service.tokensOf(state);
		if (model == null || tokens == null)
			return;
		for (local in model.index.declaredLocals()) {
			if (local.declaration.end <= local.declaration.start)
				continue;
			if (start < local.declaration.start || end > local.declaration.end)
				continue;
			var tokIndex = CodeActionSyntax.findTokenAt(tokens, local.declaration.start, local.declaration.end);
			if (tokIndex < 0)
				continue;
			if (tokens.kind(TokenId.ofRow(tokIndex)) != TokenKind.Identifier
				|| tokens.text(TokenId.ofRow(tokIndex)) != local.name)
				continue;
			if (tokIndex + 1 < tokens.length && tokens.kind(TokenId.ofRow(tokIndex + 1)) == TokenKind.Colon)
				continue;
			if (!CodeActionSyntax.isVarOrFinalDeclarator(tokens, tokIndex))
				continue;
			var resolved = Monomorphs.follow(local.type);
			if (!CodeActionSyntax.isUsefulExplicitType(resolved))
				continue;
			var typeText = LanguageService.compilerTypeName(resolved);
			result.push({
				id: "refactor.rewrite:add-explicit-type:" + local.declaration.start,
				title: 'Add explicit type \': $typeText\'',
				diagnostic: null,
				preferred: false,
				kind: "refactor.rewrite",
				edits: [
					{
						path: state.source.path,
						span: new SourceSpan(state.source, local.declaration.end, local.declaration.end),
						replacement: ': $typeText',
						revision: state.revision,
						stale: false
					}
				]
			});
			break;
		}
	}

	static function addMissingInterfaceMethodFixes(service:LanguageService, state:ModuleState, diagnostic:Diagnostic,
			result:Array<CodeAction>):Void {
		var message = diagnostic.message;
		var isEnum = false;
		var afterKind:Null<String> = null;
		if ((message).startsWith("Class \""))
			afterKind = CodeActionText.substr(message, "Class \"".byteLength());
		else if ((message).startsWith("Struct \""))
			afterKind = CodeActionText.substr(message, "Struct \"".byteLength());
		else if ((message).startsWith("Enum \"")) {
			isEnum = true;
			afterKind = CodeActionText.substr(message, "Enum \"".byteLength());
		}
		if (afterKind == null)
			return;
		var marker = "\" does not implement \"";
		var markerIndex = CodeActionText.find(afterKind, marker);
		if (markerIndex <= 0 || !(afterKind).endsWith("\""))
			return;
		var declName = CodeActionText.substr(afterKind, 0, markerIndex);
		var target = CodeActionText.substring(afterKind, markerIndex + marker.byteLength(), afterKind.byteLength() - 1);
		var dot = CodeActionText.findLast(target, ".");
		if (dot <= 0 || dot + 1 >= target.byteLength())
			return;
		var interfaceName = CodeActionText.substr(target, 0, dot),
			methodName = CodeActionText.substr(target, dot + 1);

		var ast = LanguageService.effectiveAst(state);
		if (ast == null)
			return;
		var classDecl:Null<AstClass> = null,
			enumDecl:Null<AstEnum> = null;
		if (isEnum) {
			for (candidate in ast.enums)
				if (declMatches(state, ast, candidate.name, candidate.visibility, declName)) {
					enumDecl = candidate;
					break;
				}
		} else {
			for (candidate in ast.classes)
				if (declMatches(state, ast, candidate.name, candidate.visibility, declName)) {
					classDecl = candidate;
					break;
				}
		}
		if (classDecl == null && enumDecl == null)
			return;

		var ifaceLookup = lookupInterfaceByName(service, state, interfaceName);
		if (ifaceLookup == null)
			return;

		var declSpan:SourceSpan,
			existingFields:Array<compiler.syntax.Ast.AstField>,
			existingMethods:Array<AstFunction>,
			conformances:Array<AstType>;
		if (classDecl != null) {
			declSpan = classDecl.span;
			existingFields = classDecl.fields;
			existingMethods = classDecl.methods;
			conformances = classDecl.interfaces;
		} else if (enumDecl != null) {
			declSpan = enumDecl.span;
			existingFields = enumDecl.fields == null ? [] : enumDecl.fields;
			existingMethods = enumDecl.methods == null ? [] : enumDecl.methods;
			conformances = enumDecl.conformances == null ? [] : enumDecl.conformances;
		} else
			return;
		var file = declSpan.file;
		var implemented:Map<String, Bool> = [];
		for (method in existingMethods)
			if (!method.isStatic)
				implemented.set(method.name, true);

		var typeSubst = interfaceTypeSubstitutions(conformances, interfaceName, ifaceLookup.decl);

		var missing:Array<{method:AstFunction, subst:Map<String, String>}> = [];
		var seenMethods:Map<String, Bool> = [];
		collectMissingInterfaceMethods(service, ifaceLookup.state, ifaceLookup.decl, typeSubst, isEnum, implemented,
			methodName, seenMethods, missing);
		if (missing.length == 0)
			return;

		var closeBrace = findDeclarationCloseBrace(file, declSpan);
		if (closeBrace < 0)
			return;

		var insertion = memberInsertion(file, declSpan.start, closeBrace, existingFields, existingMethods,
			[for (entry in missing) formatStubMethod(entry.method, entry.subst)]);
		var title = missing.length == 1
			? 'Implement missing interface method \'${missing[0].method.name}\''
			: 'Implement missing interface methods';
		result.push({
			id: diagnostic.code + ":implement-interface:" + interfaceName + ":" + methodName,
			title: title,
			diagnostic: diagnostic,
			preferred: true,
			kind: "quickfix",
			edits: [
				{
					path: file.path,
					span: new SourceSpan(file, insertion.offset, insertion.offset),
					replacement: insertion.text,
					revision: state.revision,
					stale: false
				}
			]
		});
	}

	static function declMatches(state:ModuleState, ast:AstProgram, name:String, visibility:AstVisibility,
			target:String):Bool {
		if (name == target || LanguageService.sourceName(target) == name)
			return true;
		var qualified = ModuleCanonicalizer.typePath(state.name, ast.packageName, name, visibility);
		return qualified == target;
	}

	static function interfaceMatches(modState:ModuleState, ast:AstProgram, iface:AstInterface, name:String):Bool {
		if (iface.name == name
			|| ModuleCanonicalizer.typePath(modState.name, ast.packageName, iface.name, iface.visibility) == name)
			return true;
		var pkgDot = CodeActionText.findLast(modState.name, ".");
		if (pkgDot > 0) {
			var pkg = CodeActionText.substr(modState.name, 0, pkgDot);
			if (pkg + "." + iface.name == name)
				return true;
		}
		var nameDot = CodeActionText.findLast(name, ".");
		if (nameDot > 0 && LanguageService.sourceName(name) == iface.name) {
			var prefix = CodeActionText.substr(name, 0, nameDot);
			if (modState.name == prefix || (modState.name).startsWith(prefix + "."))
				return true;
		}
		return false;
	}

	static function lookupInterfaceByName(service:LanguageService, currentState:ModuleState,
			name:String):Null<{
				state:ModuleState,
				decl:AstInterface
			}> {
		function inModule(modState:ModuleState):Null<{state:ModuleState, decl:AstInterface}> {
			var ast = LanguageService.effectiveAst(modState);
			if (ast == null)
				return null;
			for (iface in ast.interfaces)
				if (interfaceMatches(modState, ast, iface, name))
					return {state: modState, decl: iface};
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
		var currentAst = LanguageService.effectiveAst(currentState);
		if (currentAst != null) {
			for (entry in currentAst.imports) {
				var shortName = entry.alias != null ? entry.alias : LanguageService.sourceName(entry.path);
				if (shortName != name && entry.path != name)
					continue;
				var modState = service.compiler.modules.get(entry.path);
				if (modState == null) {
					var entryDot = CodeActionText.findLast(entry.path, ".");
					if (entryDot > 0)
						modState = service.compiler.modules.get(CodeActionText.substr(entry.path, 0, entryDot));
				}
				if (modState != null) {
					var modAst = LanguageService.effectiveAst(modState);
					if (modAst != null) {
						var member = LanguageService.sourceName(entry.path);
						for (iface in modAst.interfaces)
							if (iface.name == member || iface.name == name)
								return {state: modState, decl: iface};
					}
				}
			}
		}
		var shortTarget = LanguageService.sourceName(name);
		for (modState in service.compiler.modules) {
			var modAst = LanguageService.effectiveAst(modState);
			if (modAst == null)
				continue;
			for (iface in modAst.interfaces)
				if (interfaceMatches(modState, modAst, iface, name)
					|| (CodeActionText.find(name, ".") < 0 && iface.name == shortTarget))
					return {state: modState, decl: iface};
		}
		return null;
	}

	static function interfaceTypeSubstitutions(conformances:Array<AstType>, interfaceName:String,
			iface:AstInterface):Map<String, String> {
		var subst:Map<String, String> = [];
		var shortName = LanguageService.sourceName(interfaceName);
		for (entry in conformances) {
			switch entry {
				case AppliedType(name, args) if (name == interfaceName || name == shortName
					|| LanguageService.sourceName(name) == shortName):
					var count = iface.typeParameters.length < args.length ? iface.typeParameters.length : args.length;
					for (i in 0...count)
						subst.set(iface.typeParameters[i], CodeActionSyntax.formatStubType(args[i], null));
					return subst;
				default:
			}
		}
		return subst;
	}

	static function collectMissingInterfaceMethods(service:LanguageService, ifaceState:ModuleState,
			iface:AstInterface, subst:Map<String, String>, isEnum:Bool, implemented:Map<String, Bool>,
			requiredMethod:String, seen:Map<String, Bool>,
			out:Array<{method:AstFunction, subst:Map<String, String>}>):Void {
		for (base in iface.bases) {
			var baseName:Null<String> = null;
			var baseArgs:Array<AstType> = [];
			switch base {
				case NamedType(name):
					baseName = name;
				case AppliedType(name, args):
					baseName = name;
					baseArgs = args;
				default:
			}
			if (baseName == null)
				continue;
			var resolvedBase = lookupInterfaceByName(service, ifaceState, baseName);
			if (resolvedBase == null)
				continue;
			var baseSubst:Map<String, String> = [];
			var count = resolvedBase.decl.typeParameters.length < baseArgs.length
				? resolvedBase.decl.typeParameters.length : baseArgs.length;
			for (i in 0...count)
				baseSubst.set(resolvedBase.decl.typeParameters[i], CodeActionSyntax.formatStubType(baseArgs[i], subst));
			collectMissingInterfaceMethods(service, resolvedBase.state, resolvedBase.decl, baseSubst, isEnum,
				implemented, requiredMethod, seen, out);
		}
		for (method in iface.methods) {
			if (method.isStatic || seen.exists(method.name) || method.isDynamic == true)
				continue;
			if (!isEnum && method.isDefault == true && method.name != requiredMethod)
				continue;
			if (method.name != requiredMethod && implemented.exists(method.name))
				continue;
			if (method.name != requiredMethod && (method.name).startsWith("__"))
				continue;
			seen.set(method.name, true);
			out.push({method: method, subst: subst});
		}
	}

	static function findDeclarationCloseBrace(file:SourceFile, declSpan:SourceSpan):Int {
		var end = declSpan.end > file.bytes.length ? file.bytes.length : declSpan.end;
		var cursor = end - 1;
		while (cursor >= declSpan.start) {
			var b = file.bytes.get(cursor);
			if (b == "}".code)
				return cursor;
			if (b != " ".code && b != "\t".code && b != "\r".code && b != "\n".code && b != ";".code)
				break;
			cursor--;
		}
		return -1;
	}

	/** Where `stubs` go before a declaration's closing brace, indented as its members; a stub's lines nest by tabs. */
	static function memberInsertion(file:SourceFile, declStart:Int, closeBrace:Int,
			existingFields:Array<compiler.syntax.Ast.AstField>,
			existingMethods:Array<AstFunction>,
			members:Array<String>):{
				offset:Int,
				text:String
			} {
		var isMultiline = file.slice(declStart, closeBrace).contains("\n");
		if (!isMultiline) {
			var stubs = [for (member in members) member.replace("\n\t", " ").replace("\n", " ")];
			var joined = stubs.join(" ");
			var prevByte = closeBrace > 0 ? file.bytes.get(closeBrace - 1) : 0;
			if (prevByte == "{".code)
				return {offset: closeBrace, text: " " + joined + " "};
			if (prevByte == " ".code || prevByte == "\t".code)
				return {offset: closeBrace, text: joined + " "};
			return {offset: closeBrace, text: " " + joined + " "};
		}
		var newline = CodeActionText.find(file.text, "\r\n") >= 0 ? "\r\n" : "\n",
			closeLineStart = SourceEdits.lineStartAt(file, closeBrace),
			closeOnOwnLine = SourceEdits.isBlank(file, closeLineStart, closeBrace),
			closeIndent = closeOnOwnLine ? file.slice(closeLineStart, closeBrace)
				: CodeActionSyntax.leadingWhitespace(file, closeLineStart),
			memberIndent:Null<String> = null;
		if (existingMethods != null)
			for (existing in existingMethods) {
				var lineStart = SourceEdits.lineStartAt(file, existing.span.start);
				if (SourceEdits.isBlank(file, lineStart, existing.span.start)) {
					var candidate = file.slice(lineStart, existing.span.start);
					if (candidate.byteLength() > closeIndent.byteLength()) {
						memberIndent = candidate;
						break;
					}
				}
			}
		if (memberIndent == null && existingFields != null)
			for (existing in existingFields) {
				var fieldStart = existing.declarationSpan != null
					? existing.declarationSpan.start : existing.span.start;
				var lineStart = SourceEdits.lineStartAt(file, fieldStart);
				if (SourceEdits.isBlank(file, lineStart, fieldStart)) {
					var candidate = file.slice(lineStart, fieldStart);
					if (candidate.byteLength() > closeIndent.byteLength()) {
						memberIndent = candidate;
						break;
					}
				}
			}
		var stepIndent = "\t";
		if (memberIndent != null && (memberIndent).startsWith(closeIndent))
			stepIndent = CodeActionText.substr(memberIndent, closeIndent.byteLength());
		else if (CodeActionText.find(closeIndent, " ") >= 0 && CodeActionText.find(closeIndent, "\t") < 0)
			stepIndent = closeIndent.byteLength() == 2 ? "  " : "    ";
		if (memberIndent == null)
			memberIndent = closeIndent + stepIndent;

		var stubs = [
			for (member in members)
				member.replace("\n\t", newline + memberIndent + stepIndent).replace("\n}", newline + memberIndent + "}")
		];
		var buf = new std.text.StringBuilder();
		if (!closeOnOwnLine)
			buf.append(newline);
		for (i in 0...stubs.length) {
			if (i > 0)
				buf.append(newline);
			buf.append(memberIndent);
			buf.append(stubs[i]);
			buf.append(newline);
		}
		if (!closeOnOwnLine)
			buf.append(closeIndent);
		return {offset: closeOnOwnLine ? closeLineStart : closeBrace, text: buf.toString()};
	}

	static function formatStubMethod(method:AstFunction, subst:Map<String, String>):String {
		var typeParams = "";
		if (method.typeParameters != null && method.typeParameters.length > 0)
			typeParams = '<${method.typeParameters.join(", ")}>';
		var args = [for (arg in method.arguments) {
			var prefix = arg.optional && arg.defaultValue == null ? "?" : "";
			var typeText = CodeActionSyntax.formatStubType(arg.type, subst);
			'$prefix${arg.name}:$typeText';
		}].join(", ");
		var retText = method.result.match(InferredType) ? "Void" : CodeActionSyntax.formatStubType(method.result,
			subst);
		return 'public function ${method.name}$typeParams($args):$retText { throw "TODO"; }';
	}
}
