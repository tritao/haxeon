package compiler.service;

import compiler.service.CodeActionText;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.core.UnresolvedNameKind;
import compiler.modules.ModuleState;
import compiler.semantic.ModuleCanonicalizer;
import compiler.service.LanguageService.CodeAction;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstVisibility;
import compiler.syntax.Token.TokenKind;
import compiler.syntax.TokenTable;
import compiler.syntax.TokenTable.TokenId;

/**
 * Auto-import quick fixes (diagnostic candidates, workspace modules, and stdlib index)
 * and `source.organizeImports` code action generation.
 */
@:allow(compiler.service)
class CodeActionImports {
	static function addDiagnosticImportFixes(service:LanguageService, state:ModuleState, diagnostic:Diagnostic,
			result:Array<CodeAction>):Void {
		var file = diagnostic.span.file;
		var tokens:Null<TokenTable> = null;
		try
			tokens = ImportOrder.tokens(file.path, file.text)
		catch (_:CompileError) {}
		if (tokens == null)
			return;
		var candidates = diagnostic.importCandidates.copy();
		#if !wasm
		var unresolved = unresolvedInfoForImport(diagnostic);
		if (unresolved != null && unresolved.name.byteLength() > 0
			&& CodeActionSyntax.isSimpleIdentifier(unresolved.name)) {
			var ast = LanguageService.effectiveAst(state);
			var currentPkg = ast?.packageName ?? "";
			for (modPath in LanguageServiceCompletion.stdlibModulePaths(service.stdlib,
				unresolved.name)) {
				if (candidates.indexOf(modPath) >= 0)
					continue;
				var dot = CodeActionText.findLast(modPath, ".");
				var modPkg = dot <= 0 ? "" : CodeActionText.substring(modPath, 0, dot);
				if (modPkg != currentPkg)
					candidates.push(modPath);
			}
		}
		#end
		for (candidate in candidates) {
			var insertion = ImportOrder.insertion(file.text, tokens, candidate);
			result.push({
				id: diagnostic.code + ":import:" + candidate,
				title: 'Import $candidate',
				diagnostic: diagnostic,
				preferred: candidates.length == 1,
				kind: "quickfix",
				edits: [
					{
						path: file.path,
						span: new SourceSpan(file, insertion.offset, insertion.offset),
						replacement: CodeActionSyntax.matchLineEnding(insertion.text, file.text),
						revision: state.revision,
						stale: false
					}
				]
			});
		}
	}

	static function addOrganizeImportsAction(service:LanguageService, state:ModuleState,
			result:Array<CodeAction>):Void {
		var file = state.source;
		if (CodeActionText.find(file.text, "import ") < 0 && CodeActionText.find(file.text, "import\t") < 0)
			return;
		var tokens:Null<TokenTable> = null;
		try
			tokens = ImportOrder.tokens(file.path, file.text)
		catch (_:CompileError) {
			return;
		}
		if (tokens == null)
			return;

		function resolveImportTarget(importPath:String):Null<UnusedImports.ImportTarget> {
			var direct = service.compiler.modules.get(importPath);
			if (direct != null) {
				var modAst = LanguageService.effectiveAst(direct);
				if (modAst != null)
					return {program: modAst, member: null};
			}
			var dot = CodeActionText.findLast(importPath, ".");
			if (dot > 0) {
				var parent = service.compiler.modules.get(CodeActionText.substr(importPath, 0, dot));
				if (parent != null) {
					var modAst = LanguageService.effectiveAst(parent);
					if (modAst != null)
						return {program: modAst, member: CodeActionText.substr(importPath, dot + 1)};
				}
			}
			return null;
		}

		// Collect unused import statement start offsets only when the module has a clean AST and no #if directives,
		// so imports referenced exclusively in inactive conditional branches or half-typed code are preserved.
		var unusedStarts:Map<Int, Bool> = [];
		if (state.ast != null && CodeActionText.find(file.text, "#if") < 0) {
			var effective = LanguageService.effectiveTokens(state);
			if (effective != null)
				for (unused in UnusedImports.find(effective, resolveImportTarget))
					unusedStarts.set(unused.start, true);
		}

		var importRuns = collectImportRuns(file, tokens);
		if (importRuns.length == 0)
			return;

		var newline = CodeActionText.find(file.text, "\r\n") >= 0 ? "\r\n" : "\n";
		var edits:Array<compiler.service.LanguageService.TextEdit> = [];
		for (run in importRuns) {
			var kept:Array<{
				start:Int,
				end:Int,
				statementStart:Int,
				key:String,
				path:String,
				alias:Null<String>,
				wildcard:Bool,
				text:String
			}> = [];
			var seenKeys:Map<String, Bool> = [];
			var changed = false;
			for (line in run) {
				if (unusedStarts.exists(line.statementStart)) {
					changed = true;
					continue;
				}
				if (seenKeys.exists(line.key)) {
					changed = true;
					continue;
				}
				seenKeys.set(line.key, true);
				kept.push(line);
			}
			if (kept.length == 0) {
				var runStart = run[0].start,
					runEnd = run[run.length - 1].end;
				var removeEnd = runEnd < file.bytes.length ? runEnd + 1 : runEnd;
				edits.push({
					path: file.path,
					span: new SourceSpan(file, runStart, removeEnd),
					replacement: "",
					revision: state.revision,
					stale: false
				});
				continue;
			}
			var keys = [for (line in kept) line.key];
			var sortedKeys = keys.copy();
			sortedKeys.sort((a, b) -> a < b ? -1 : a > b ? 1 : 0);
			if (sortedKeys.join("\n") != keys.join("\n")) {
				// Use ImportOrder to verify sorting this block does not introduce a short-name conflict.
				var blockSource = [for (line in kept) line.text].join("\n");
				var blockTokens:Null<TokenTable> = null;
				try
					blockTokens = ImportOrder.tokens(file.path, blockSource)
				catch (_:CompileError) {}
				if (blockTokens != null) {
					var blocks = ImportOrder.find(blockSource, blockTokens, resolveImportTarget);
					if (blocks.length > 0 && blocks[0].sorted != null) {
						kept.sort((a, b) -> a.key < b.key ? -1 : a.key > b.key ? 1 : 0);
						changed = true;
					}
				}
			}
			if (!changed)
				continue;
			edits.push({
				path: file.path,
				span: new SourceSpan(file, run[0].start, run[run.length - 1].end),
				replacement: [for (line in kept) line.text].join(newline),
				revision: state.revision,
				stale: false
			});
		}

		if (edits.length == 0)
			return;
		result.push({
			id: "source.organizeImports",
			title: "Organize imports",
			diagnostic: null,
			preferred: false,
			kind: "source.organizeImports",
			edits: edits
		});
	}

	static function collectImportRuns(file:SourceFile,
			tokens:TokenTable):Array<Array<{
				start:Int,
				end:Int,
				statementStart:Int,
				key:String,
				path:String,
				alias:Null<String>,
				wildcard:Bool,
				text:String
			}>> {
		var result:Array<Array<{
			start:Int,
			end:Int,
			statementStart:Int,
			key:String,
			path:String,
			alias:Null<String>,
			wildcard:Bool,
			text:String
		}>> = [];
		var current:Array<{
			start:Int,
			end:Int,
			statementStart:Int,
			key:String,
			path:String,
			alias:Null<String>,
			wildcard:Bool,
			text:String
		}> = [];
		var index = 0;
		function close():Void {
			if (current.length > 0)
				result.push(current);
			current = [];
		}
		while (index < tokens.length) {
			if (tokens.kind(TokenId.ofRow(index)) != TokenKind.Import) {
				index++;
				continue;
			}
			var first = index, parts:Array<String> = [], alias:Null<String> = null, wildcard = false;
			index++;
			while (index < tokens.length && tokens.kind(TokenId.ofRow(index)) != TokenKind.Semicolon
				&& tokens.kind(TokenId.ofRow(index)) != TokenKind.Eof) {
				var tok = TokenId.ofRow(index), kind = tokens.kind(tok);
				if (kind == TokenKind.Star)
					wildcard = true;
				else if (kind == TokenKind.Identifier && tokens.text(tok) == "as" && parts.length > 0)
					alias = index + 1 < tokens.length ? tokens.text(TokenId.ofRow(index + 1)) : null;
				else if (kind == TokenKind.Identifier && alias == null)
					parts.push(tokens.text(tok));
				index++;
			}
			if (index >= tokens.length || tokens.kind(TokenId.ofRow(index)) != TokenKind.Semicolon) {
				close();
				continue;
			}
			var statementStart = tokens.start(TokenId.ofRow(first)),
				statementEnd = tokens.end(TokenId.ofRow(index));
			var lineStart = SourceEdits.lineStartAt(file, statementStart),
				lineEnd = SourceEdits.lineEndAt(file, statementEnd);
			var alone = SourceEdits.isBlank(file, lineStart, statementStart)
				&& SourceEdits.isBlank(file, statementEnd, lineEnd);
			if (!alone) {
				close();
				continue;
			}
			if (current.length > 0 && lineStart != current[current.length - 1].end + 1)
				close();
			var path = parts.join(".") + (wildcard ? ".*" : "");
			current.push({
				start: lineStart,
				end: lineEnd,
				statementStart: statementStart,
				key: path + (alias != null ? ' as $alias' : ""),
				path: parts.join("."),
				alias: alias,
				wildcard: wildcard,
				text: file.slice(lineStart, lineEnd)
			});
		}
		close();
		return result;
	}

	// --- Fallback auto-import quick fixes when compiler diagnostic.importCandidates is empty ---

	static function addWorkspaceImportFixes(service:LanguageService, state:ModuleState, diagnostic:Diagnostic,
			result:Array<CodeAction>):Bool {
		var unresolved = unresolvedInfoForImport(diagnostic);
		if (unresolved == null || unresolved.name.byteLength() == 0
			|| !CodeActionSyntax.isSimpleIdentifier(unresolved.name))
			return false;
		var file = diagnostic.span.file;
		var ast = LanguageService.effectiveAst(state);
		if (ast == null)
			return false;
		var targetName = unresolved.name;
		var wantsType = unresolved.kind == UnresolvedNameKind.WantedType
			|| unresolved.kind == UnresolvedNameKind.WantedClass
			|| unresolved.kind == UnresolvedNameKind.WantedBaseClass
			|| unresolved.kind == UnresolvedNameKind.WantedInterface;
		var wantsValue = unresolved.kind == UnresolvedNameKind.WantedVariable
			|| unresolved.kind == UnresolvedNameKind.WantedFunction;

		var importedPaths:Map<String, Bool> = [];
		var importedShort:Map<String, Bool> = [];
		for (entry in ast.imports) {
			importedPaths.set(entry.path, true);
			importedShort.set(entry.alias != null ? entry.alias : LanguageService.sourceName(entry.path), true);
		}
		if (importedShort.exists(targetName))
			return false;

		var currentPkg = ast.packageName ?? "";
		var candidates:Array<String> = [];
		var seen:Map<String, Bool> = [];

		function record(importPath:String):Void {
			if (importPath == targetName || seen.exists(importPath) || importedPaths.exists(importPath))
				return;
			seen.set(importPath, true);
			candidates.push(importPath);
		}

		function scanProgram(modName:String, modPath:String, modAst:AstProgram):Void {
			if (Paths.equals(modPath, file.path))
				return;
			var modPkg = modAst.packageName ?? "";
			var primaryName = compiler.core.QualifiedName.last(modName);
			function checkDecl(declName:String, vis:AstVisibility, isFunc:Bool):Void {
				if (declName != targetName || vis == AstVisibility.Private)
					return;
				if (isFunc && !wantsValue)
					return;
				if (!isFunc && !wantsType && !wantsValue)
					return;
				if (modPkg == currentPkg && primaryName == declName)
					return;
				record(ModuleCanonicalizer.sourceDeclarationPath(modName, declName));
			}
			for (cls in modAst.classes)
				checkDecl(cls.name, cls.visibility, false);
			for (iface in modAst.interfaces)
				checkDecl(iface.name, iface.visibility, false);
			for (en in modAst.enums)
				checkDecl(en.name, en.visibility, false);
			for (abs in modAst.abstracts)
				checkDecl(abs.name, abs.visibility, false);
			for (alias in modAst.aliases)
				checkDecl(alias.name, alias.visibility, false);
			for (fn in modAst.functions)
				checkDecl(fn.name, fn.visibility, true);
		}

		function mentions(text:String):Bool
			return CodeActionText.find(text, targetName) >= 0;
		function scanModule(modState:ModuleState):Void {
			var modAst = LanguageService.effectiveAst(modState);
			if (modAst == null && mentions(modState.source.text)) {
				var borrowed = false;
				try {
					var tokens = new compiler.syntax.Lexer(modState.source).tokenizeTable(true);
					borrowed = true;
					modAst = new compiler.syntax.Parser(tokens).parseDeclarationsOnly();
					compiler.syntax.Lexer.releaseBorrowed();
				} catch (_:CompileError) {
					if (borrowed)
						compiler.syntax.Lexer.releaseBorrowed();
				}
			}
			if (modAst != null)
				scanProgram(modState.name, modState.source.path, modAst);
		}
		for (modState in service.compiler.modules)
			scanModule(modState);
		// Modules load on demand, so one nothing imports yet is only in the roots. The standard library is looked up below.
		service.compiler.visitSources(mentions, modState -> {
			if (!service.compiler.modules.exists(modState.name) && !modState.source.isStandardLibrarySource)
				scanModule(modState);
		});

		#if !wasm
		if (candidates.length == 0 && service.stdlib != null && service.stdlib.byteLength() > 0) {
			for (modPath in LanguageServiceCompletion.stdlibModulePaths(service.stdlib, targetName)) {
				var dot = CodeActionText.findLast(modPath, ".");
				var modPkg = dot <= 0 ? "" : CodeActionText.substring(modPath, 0, dot);
				if (modPkg != currentPkg)
					record(modPath);
			}
		}
		#end

		if (candidates.length == 0)
			return false;
		std.Comparison.sort(candidates);
		var tokens:Null<TokenTable> = null;
		try
			tokens = ImportOrder.tokens(file.path, file.text)
		catch (_:CompileError) {
			return false;
		}
		if (tokens == null)
			return false;
		for (candidate in candidates) {
			var insertion = ImportOrder.insertion(file.text, tokens, candidate);
			result.push({
				id: diagnostic.code + ":import:" + candidate,
				title: 'Import $candidate',
				diagnostic: diagnostic,
				preferred: candidates.length == 1,
				kind: "quickfix",
				edits: [
					{
						path: file.path,
						span: new SourceSpan(file, insertion.offset, insertion.offset),
						replacement: CodeActionSyntax.matchLineEnding(insertion.text, file.text),
						revision: state.revision,
						stale: false
					}
				]
			});
		}
		return true;
	}

	static function unresolvedInfoForImport(diagnostic:Diagnostic):Null<{name:String, kind:UnresolvedNameKind}> {
		if (diagnostic.unresolvedName != null) {
			var raw = diagnostic.unresolvedName.name;
			if (CodeActionSyntax.isSimpleIdentifier(raw))
				return {name: raw, kind: diagnostic.unresolvedName.kind};
			var dot = CodeActionText.find(raw, ".");
			if (dot > 0) {
				var qualifier = CodeActionText.substring(raw, 0, dot);
				if (CodeActionSyntax.isCapitalizedIdentifier(qualifier))
					return {name: qualifier, kind: UnresolvedNameKind.WantedType};
			}
			return {name: raw, kind: diagnostic.unresolvedName.kind};
		}
		if (diagnostic.code != DiagnosticCode.LOOKUP_OR_DECLARATION
			&& diagnostic.code != DiagnosticCode.NAME_OR_MEMBER
			&& diagnostic.code != DiagnosticCode.DECLARATION_OR_MODIFIER)
			return null;
		var msg = diagnostic.message;
		var prefixes:Array<{prefix:String, kind:UnresolvedNameKind}> = [
			{prefix: "Unknown type \"", kind: UnresolvedNameKind.WantedType},
			{prefix: "Unknown class \"", kind: UnresolvedNameKind.WantedClass},
			{prefix: "Unknown interface \"", kind: UnresolvedNameKind.WantedInterface},
			{prefix: "Unknown base class \"", kind: UnresolvedNameKind.WantedBaseClass},
			{prefix: "Unknown variable \"", kind: UnresolvedNameKind.WantedVariable},
			{prefix: "Unknown identifier \"", kind: UnresolvedNameKind.WantedVariable},
			{prefix: "Unknown function \"", kind: UnresolvedNameKind.WantedFunction}
		];
		for (entry in prefixes) {
			if ((msg).startsWith(entry.prefix) && (msg).endsWith("\"")) {
				var name = CodeActionText.substring(msg, entry.prefix.byteLength(), msg.byteLength() - 1);
				if (name.byteLength() > 0 && CodeActionSyntax.isSimpleIdentifier(name))
					return {name: name, kind: entry.kind};
				var dot = CodeActionText.find(name, ".");
				if (dot > 0 && (entry.kind == UnresolvedNameKind.WantedFunction
					|| entry.kind == UnresolvedNameKind.WantedVariable)) {
					var qualifier = CodeActionText.substring(name, 0, dot);
					if (CodeActionSyntax.isCapitalizedIdentifier(qualifier))
						return {name: qualifier, kind: UnresolvedNameKind.WantedType};
				}
			}
		}
		return null;
	}
}
