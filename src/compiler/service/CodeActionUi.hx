package compiler.service;

import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceSpan;
import compiler.modules.ModuleState;
import compiler.semantic.ModuleCanonicalizer;
import compiler.semantic.SemanticModel;
import compiler.service.LanguageService.CodeAction;
import compiler.service.LanguageService.TextEdit;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Token.TokenKind;
import compiler.syntax.TokenTable;
import compiler.types.Monomorphs;
import compiler.types.Type.CompilerType;

/** A widget expression at the cursor: a constructor or function call, or a local. */
private typedef WidgetSite = {
	/** Its first and last token. */
	final first:Int;

	final last:Int;

	/** The callee's simple name, or the local's. */
	final name:String;

	/** The call's `(`, -1 for a local. */
	final open:Int;

	/** The type path of the expression, which implements `haxeon.ui.core.View`. */
	final type:String;
}

/** One argument of a call, as token rows. */
private typedef Argument = {
	final label:Null<String>;
	final first:Int;
	final last:Int;
}

/**
 * Widget assists for Haxeon UI: wrap a widget in a row, column, box or padding, remove a wrapper with one child, and extract a
 * widget into a function. An expression is a widget when its type implements `haxeon.ui.core.View`.
 */
@:allow(compiler.service)
class CodeActionUi {
	static inline final VIEW = "haxeon.ui.core.View";
	static inline final UI_PACKAGE = "haxeon.ui.";
	static inline final LAYOUT = "haxeon.ui.widgets.layout.";
	static inline final KEYED = "haxeon.ui.widgets.Keyed";

	static function addWidgetActions(service:LanguageService, state:ModuleState, start:Int, end:Int,
			result:Array<CodeAction>):Void {
		var file = state.source;
		if (state.ast == null || start < 0 || end < start || end > file.bytes.length)
			return;
		var tokens = LanguageService.effectiveTokens(state);
		if (tokens == null || tokens.length == 0)
			return;
		var from = start, to = end;
		while (from < to && CodeActionSyntax.isAsciiSpace(file.bytes.get(from)))
			from++;
		while (to > from && (CodeActionSyntax.isAsciiSpace(file.bytes.get(to - 1))
			|| file.bytes.get(to - 1) == ";".code || file.bytes.get(to - 1) == ",".code))
			to--;
		var shape = from < to ? selected(tokens, from, to) : null;
		// A cursor, or a selection within a name.
		var token = shape == null ? CodeActionRewrite.tokenCovering(tokens, from, to) : -1;
		if (token >= 0 && to <= CodeActionRewrite.endAt(tokens, token))
			shape = atCursor(tokens, from);
		if (shape == null)
			return;
		state = service.ensureBodiesIndexed(state, null, from);
		var ast = LanguageService.effectiveAst(state),
			model = service.modelOf(state);
		if (ast == null || model == null)
			return;
		var known:Map<String, Bool> = [],
			type = widgetType(service, model, tokens, shape.first, shape.last, known);
		if (type == null)
			return;
		var site:WidgetSite = {
			first: shape.first,
			last: shape.last,
			name: shape.name,
			open: shape.open,
			type: type
		};
		// A `Keyed` is a slot of a row or column, which no other widget can take the place of.
		if (type != KEYED) {
			addWrap(state, ast, tokens, site, "Row", result);
			addWrap(state, ast, tokens, site, "Column", result);
			addWrap(state, ast, tokens, site, "Box", result);
			addWrap(state, ast, tokens, site, "Padding", result);
			addRemoveWrapper(service, state, model, tokens, site, known, result);
		}
		addExtractWidget(service, state, ast, model, tokens, site, result);
	}

	// --- Finding the expression ---

	/** The expression the selection `from...to` covers exactly. */
	static function selected(tokens:TokenTable, from:Int, to:Int):Null<{first:Int, last:Int, name:String, open:Int}> {
		var first = -1;
		for (index in 0...tokens.length)
			if (CodeActionRewrite.startAt(tokens, index) >= from) {
				first = index;
				break;
			}
		if (first < 0 || CodeActionRewrite.startAt(tokens, first) != from)
			return null;
		var name = first;
		if (CodeActionRewrite.kindAt(tokens, name) == TokenKind.New)
			name++;
		if (name >= tokens.length || CodeActionRewrite.kindAt(tokens, name) != TokenKind.Identifier)
			return null;
		while (name + 2 < tokens.length && CodeActionRewrite.kindAt(tokens, name + 1) == TokenKind.Dot
			&& CodeActionRewrite.kindAt(tokens, name + 2) == TokenKind.Identifier)
			name += 2;
		var shape = expressionNamed(tokens, name);
		return shape != null && shape.first == first && CodeActionRewrite.endAt(tokens, shape.last) == to
			? shape : null;
	}

	/** The call whose callee name holds `position`, or the local there. */
	static function atCursor(tokens:TokenTable, position:Int):Null<{first:Int, last:Int, name:String, open:Int}> {
		var cursor = CodeActionRewrite.tokenCovering(tokens, position, position);
		if (cursor < 0)
			return null;
		if (CodeActionRewrite.kindAt(tokens, cursor) == TokenKind.New)
			cursor++;
		return cursor < tokens.length ? expressionNamed(tokens, cursor) : null;
	}

	static function expressionNamed(tokens:TokenTable, name:Int):Null<{first:Int, last:Int, name:String, open:Int}> {
		if (CodeActionRewrite.kindAt(tokens, name) != TokenKind.Identifier)
			return null;
		var first = name;
		while (first >= 2 && CodeActionRewrite.kindAt(tokens, first - 1) == TokenKind.Dot
			&& CodeActionRewrite.kindAt(tokens, first - 2) == TokenKind.Identifier)
			first -= 2;
		if (first >= 1 && CodeActionRewrite.kindAt(tokens, first - 1) == TokenKind.New)
			first--;
		var text = CodeActionRewrite.textAt(tokens, name),
			before = first == 0 ? "" : CodeActionRewrite.textAt(tokens, first - 1);
		if (before == "function" || before == "var" || before == "final")
			return null;
		var open = name + 1;
		if (open < tokens.length && CodeActionRewrite.kindAt(tokens, open) == TokenKind.LeftParen) {
			var close = CodeActionSyntax.findMatchingRightParen(tokens, open, tokens.length - 1);
			return close < 0 ? null : {first: first, last: close, name: text, open: open};
		}
		// A local read by itself, not a qualifier, a label or what a statement assigns.
		if (first != name || (open < tokens.length && isBinding(CodeActionRewrite.textAt(tokens, open))))
			return null;
		return {first: first, last: name, name: text, open: -1};
	}

	static function isBinding(next:String):Bool
		return next == "." || next == ":" || next == "=";

	// --- Types ---

	/**
	 * The type path of the expression `first...last` when it is a widget: its own type where it has one, over `View`, which it
	 * may only be converted to.
	 */
	static function widgetType(service:LanguageService, model:SemanticModel, tokens:TokenTable, first:Int, last:Int,
			known:Map<String, Bool>):Null<String> {
		var types:Array<CompilerType> = [];
		if (CodeActionRewrite.kindAt(tokens, last) == TokenKind.RightParen)
			types = model.index.typesAcross(CodeActionRewrite.startAt(tokens, first),
				CodeActionRewrite.endAt(tokens, last));
		else if (first == last) {
			var name = CodeActionRewrite.textAt(tokens, first);
			for (local in model.index.completionContext(CodeActionRewrite.startAt(tokens, first)).locals)
				if (local.name == name)
					types = [local.type];
		}
		var result:Null<String> = null;
		for (type in types)
			switch Monomorphs.follow(type) {
				case TInstance(_, declaration, _) if (isView(service, declaration.name, known)):
					if (result == null || result == VIEW)
						result = declaration.name;
				default:
			}
		return result;
	}

	/** Whether the type at `path` is `View` or conforms to it, through its interfaces and base class. */
	static function isView(service:LanguageService, path:String, known:Map<String, Bool>):Bool {
		if (path == VIEW)
			return true;
		var seen = known.get(path);
		if (seen != null)
			return seen;
		known.set(path, false);
		var direct = service.compiler.modules.get(path);
		var found = direct != null ? conformsIn(service, direct, path, known) : null;
		if (found == null)
			for (module in service.compiler.modules) {
				found = conformsIn(service, module, path, known);
				if (found != null)
					break;
			}
		var result = found == true;
		known.set(path, result);
		return result;
	}

	/** Null when `module` does not declare `path`. */
	static function conformsIn(service:LanguageService, module:ModuleState, path:String,
			known:Map<String, Bool>):Null<Bool> {
		var ast = LanguageService.effectiveAst(module);
		if (ast == null)
			return null;
		var supers:Null<Array<AstType>> = null;
		for (decl in ast.classes)
			if (ModuleCanonicalizer.typePath(module.name, ast.packageName, decl.name, decl.visibility) == path) {
				var all = decl.interfaces.copy();
				var base = decl.base;
				if (base != null)
					all.push(base);
				supers = all;
			}
		for (decl in ast.interfaces)
			if (ModuleCanonicalizer.typePath(module.name, ast.packageName, decl.name, decl.visibility) == path)
				supers = decl.bases;
		for (decl in ast.enums)
			if (ModuleCanonicalizer.typePath(module.name, ast.packageName, decl.name, decl.visibility) == path)
				supers = decl.conformances ?? [];
		if (supers == null)
			return null;
		for (entry in supers) {
			var written:Null<String> = switch entry {
				case NamedType(name): name;
				case AppliedType(name, _): name;
				default: null;
			}
			if (written != null && isView(service, resolveName(service, ast, written), known))
				return true;
		}
		return false;
	}

	/** The type path `written` names in the module of `ast`. */
	static function resolveName(service:LanguageService, ast:AstProgram, written:String):String {
		if (written.contains("."))
			return written;
		for (entry in ast.imports) {
			if ((entry.alias ?? LanguageService.sourceName(entry.path)) == written)
				return entry.path;
			if (entry.path.endsWith(".*")) {
				var candidate = entry.path.removeSuffix("*") + written;
				if (service.compiler.modules.get(candidate) != null)
					return candidate;
			}
		}
		var packageName = ast.packageName ?? "";
		return packageName == "" ? written : packageName + "." + written;
	}

	// --- Wrap ---

	static function addWrap(state:ModuleState, ast:AstProgram, tokens:TokenTable, site:WidgetSite, wrapper:String,
			result:Array<CodeAction>):Void {
		var file = state.source,
			from = CodeActionRewrite.startAt(tokens, site.first),
			to = CodeActionRewrite.endAt(tokens, site.last),
			expression = file.slice(from, to);
		var needed = [LAYOUT + wrapper], replacement = "";
		switch wrapper {
			case "Row", "Column":
				needed.push(KEYED);
				replacement = '$wrapper([Keyed("child", $expression)])';
			case "Box":
				needed.push("haxeon.ui.LayoutAxis");
				needed.push("haxeon.ui.Color");
				replacement =
					'Box(LayoutAxis.fit(), LayoutAxis.fit(), Color.rgba(0.0, 0.0, 0.0, 0.0), 0.0, $expression)';
			default:
				needed.push("haxeon.ui.Insets");
				replacement = 'Padding($expression, Insets(8.0, 8.0, 8.0, 8.0))';
		}
		var edits = importEdits(state, ast, needed);
		if (edits == null)
			return;
		edits.push(edit(state, from, to, replacement));
		push(result, "refactor.rewrite", "wrap-" + wrapper + ":" + from, "Wrap with " + wrapper, edits);
	}

	static function edit(state:ModuleState, from:Int, to:Int, text:String):TextEdit
		return {
			path: state.source.path,
			span: new SourceSpan(state.source, from, to),
			replacement: CodeActionSyntax.matchLineEnding(text, state.source.text),
			revision: state.revision,
			stale: false
		};

	static function push(result:Array<CodeAction>, kind:String, id:String, title:String, edits:Array<TextEdit>):Void
		result.push({
			id: kind + ":" + id,
			title: title,
			diagnostic: null,
			preferred: false,
			kind: kind,
			edits: edits
		});

	/** Edits importing what of `paths` the file does not see; null when one of their names means something else there. */
	static function importEdits(state:ModuleState, ast:AstProgram, paths:Array<String>):Null<Array<TextEdit>> {
		var missing:Array<String> = [];
		for (path in paths) {
			var name = LanguageService.sourceName(path),
				packageName = path.removeSuffix("." + name),
				imported = false;
			for (entry in ast.imports) {
				if (entry.path == packageName + ".*")
					imported = true;
				if ((entry.alias ?? LanguageService.sourceName(entry.path)) != name)
					continue;
				// `haxeon.ui.Color` is the canvas's, under another name.
				if (entry.path != path && !(path == "haxeon.ui.Color" && entry.path == "haxeon.canvas.Color"))
					return null;
				imported = true;
			}
			if ((ast.packageName ?? "") == packageName || state.name == path)
				imported = true;
			else if (declares(ast, name))
				return null;
			if (!imported)
				missing.push(path);
		}
		var edits:Array<TextEdit> = [];
		if (missing.length == 0)
			return edits;
		var file = state.source,
			tokens:Null<Array<compiler.syntax.Token>> = null;
		try
			tokens = ImportOrder.tokens(file.path, file.text)
		catch (_:CompileError) {}
		if (tokens == null)
			return null;
		std.Comparison.sort(missing);
		// Imports that go to the same place make one edit there.
		var offsets:Array<Int> = [], texts:Array<String> = [];
		for (path in missing) {
			var insertion = ImportOrder.insertion(file.text, tokens, path),
				at = offsets.indexOf(insertion.offset);
			if (at < 0) {
				offsets.push(insertion.offset);
				texts.push(insertion.text);
			} else {
				var statement = insertion.text.trim();
				texts[at] = texts[at].endsWith("\n") ? texts[at].trim() + "\n" + statement
					+ texts[at].removePrefix(texts[at].trim()) : texts[at] + "\n" + statement;
			}
		}
		for (index in 0...offsets.length)
			edits.push(edit(state, offsets[index], offsets[index], texts[index]));
		return edits;
	}

	static function declares(ast:AstProgram, name:String):Bool
		return ast.classes.exists(decl -> decl.name == name) || ast.enums.exists(decl -> decl.name == name)
			|| ast.interfaces.exists(decl -> decl.name == name) || ast.aliases.exists(decl -> decl.name == name);

	/** Edits importing the type at `type`, which the file may see already: it declares it, imports it or shares its package. */
	static function typeImportEdits(service:LanguageService, state:ModuleState, ast:AstProgram,
			type:String):Null<Array<TextEdit>> {
		var name = LanguageService.sourceName(type),
			packageName = ast.packageName ?? "";
		if (declares(ast, name) || type == (packageName == "" ? name : packageName + "." + name)
			|| ast.imports.exists(entry -> (entry.alias ?? LanguageService.sourceName(entry.path)) == name))
			return [];
		// A module's other types are imported through it.
		for (module in service.compiler.modules) {
			var program = LanguageService.effectiveAst(module);
			if (program != null && declares(program, name)
				&& ModuleCanonicalizer.typePath(module.name, program.packageName, name, Public) == type)
				return importEdits(state, ast, [ModuleCanonicalizer.sourceDeclarationPath(module.name, name)]);
		}
		return null;
	}

	// --- Remove wrapper ---

	static function arguments(tokens:TokenTable, open:Int, close:Int):Array<Argument> {
		var result:Array<Argument> = [], depth = 0, first = open + 1;
		for (index in open + 1...close + 1) {
			var kind = CodeActionRewrite.kindAt(tokens, index);
			if (depth == 0 && (index == close || kind == TokenKind.Comma)) {
				if (index > first) {
					var named = index - first > 2 && CodeActionRewrite.kindAt(tokens, first) == TokenKind.Identifier
						&& CodeActionRewrite.kindAt(tokens, first + 1) == TokenKind.Colon;
					result.push({
						label: named ? CodeActionRewrite.textAt(tokens, first) : null,
						first: named ? first + 2 : first,
						last: index - 1
					});
				}
				first = index + 1;
				continue;
			}
			var text = CodeActionRewrite.textAt(tokens, index);
			if (text == "(" || text == "[" || text == "{")
				depth++;
			else if (text == ")" || text == "]" || text == "}")
				depth--;
		}
		return result;
	}

	static function argument(all:Array<Argument>, label:String, position:Int):Null<Argument> {
		var named = all.find(entry -> entry.label == label);
		if (named != null)
			return named;
		return position < all.length && all[position].label == null ? all[position] : null;
	}

	/** The one child of the wrapper at `site`, null when it is no wrapper of one child. */
	static function onlyChild(tokens:TokenTable, site:WidgetSite):Null<Argument> {
		if (site.open < 0 || !site.type.startsWith(UI_PACKAGE) || LanguageService.sourceName(site.type) != site.name)
			return null;
		var all = arguments(tokens, site.open, site.last);
		switch site.name {
			case "Padding", "Align", "Center", "SizedBox":
				return argument(all, "child", 0);
			case "Box":
				return argument(all, "child", 4);
			case "Row", "Column":
				var children = argument(all, "children", 0);
				if (children == null || CodeActionRewrite.textAt(tokens, children.first) != "["
					|| CodeActionRewrite.textAt(tokens, children.last) != "]")
					return null;
				var elements = arguments(tokens, children.first, children.last);
				if (elements.length != 1)
					return null;
				var element = elements[0], name = element.first;
				if (CodeActionRewrite.kindAt(tokens, name) == TokenKind.New)
					name++;
				if (CodeActionRewrite.textAt(tokens, name) != "Keyed" || name + 1 >= element.last
					|| CodeActionRewrite.textAt(tokens, name + 1) != "("
					|| CodeActionSyntax.findMatchingRightParen(tokens, name + 1, element.last) != element.last)
					return element;
				return argument(arguments(tokens, name + 1, element.last), "view", 1);
			default:
				return null;
		}
	}

	static function addRemoveWrapper(service:LanguageService, state:ModuleState, model:SemanticModel, tokens:TokenTable,
			site:WidgetSite, known:Map<String, Bool>, result:Array<CodeAction>):Void {
		var child = onlyChild(tokens, site);
		if (child == null || widgetType(service, model, tokens, child.first, child.last, known) == null)
			return;
		var file = state.source,
			from = CodeActionRewrite.startAt(tokens, site.first),
			childFrom = CodeActionRewrite.startAt(tokens, child.first),
			text = file.slice(childFrom, CodeActionRewrite.endAt(tokens, child.last));
		// The lines after the first move out as far as the child's own line stood in.
		var childLine = SourceEdits.lineStartAt(file, childFrom);
		if (SourceEdits.isBlank(file, childLine, childFrom)) {
			var inner = CodeActionSyntax.leadingWhitespace(file, childLine),
				outer = CodeActionSyntax.leadingWhitespace(file, SourceEdits.lineStartAt(file, from));
			if (inner.startsWith(outer) && inner != outer) {
				var lines = text.split("\n");
				for (index in 1...lines.length)
					if (lines[index].startsWith(inner))
						lines[index] = outer + lines[index].removePrefix(inner);
				text = lines.join("\n");
			}
		}
		if (!CodeActionRewrite.isPrimary(tokens, child.first, child.last)
			&& CodeActionRewrite.textAt(tokens, child.first) != "new" && site.last + 1 < tokens.length
			&& CodeActionRewrite.textAt(tokens, site.last + 1) == ".")
			text = '($text)';
		push(result, "refactor.rewrite", "remove-wrapper:" + from, "Remove wrapper",
			[edit(state, from, CodeActionRewrite.endAt(tokens, site.last), text)]);
	}

	// --- Extract ---

	static function addExtractWidget(service:LanguageService, state:ModuleState, ast:AstProgram, model:SemanticModel,
			tokens:TokenTable, site:WidgetSite, result:Array<CodeAction>):Void {
		if (site.open < 0)
			return;
		var file = state.source,
			from = CodeActionRewrite.startAt(tokens, site.first),
			to = CodeActionRewrite.endAt(tokens, site.last),
			enclosing = CodeActionExtract.findEnclosingFunctionForRange(ast, tokens, from, to, site.first, site.last);
		if (enclosing == null)
			return;
		var fnStart = enclosing.fn.span.start,
			fnEnd = enclosing.fn.span.end,
			outerById:Map<String, compiler.semantic.SemanticIndex.SemanticCompletionLocal> = [],
			outerByName:Map<String, {symKey:String,
				local:compiler.semantic.SemanticIndex.SemanticCompletionLocal}> = [],
			allNames:Map<String, Bool> = [];
		for (local in model.index.declaredLocals()) {
			if (local.declaration.start < fnStart || local.declaration.end > fnEnd)
				continue;
			allNames.set(local.name, true);
			var id = model.index.symbolIdAt(local.declaration.start);
			if (id == null || local.declaration.end > from)
				continue;
			var key:String = id;
			outerById.set(key, local);
			var existing = outerByName.get(local.name);
			if (existing == null || local.declaration.start > existing.local.declaration.start)
				outerByName.set(local.name, {symKey: key, local: local});
		}
		var free:Array<{name:String, typeText:String, symKey:String}> = [],
			seenKeys:Map<String, Bool> = [],
			seenNames:Map<String, Bool> = [];
		for (index in site.first...site.last + 1) {
			var kind = CodeActionRewrite.kindAt(tokens, index);
			if (kind == TokenKind.This && enclosing.isStatic)
				return;
			if (kind == TokenKind.StringLiteral) {
				if (!CodeActionSyntax.captureStringInterpolationFreeVars(file, CodeActionRewrite.startAt(tokens, index),
					CodeActionRewrite.endAt(tokens, index), outerByName, free, seenKeys, seenNames))
					return;
				continue;
			}
			if (kind != TokenKind.Identifier)
				continue;
			var previous = CodeActionRewrite.textAt(tokens, index - 1);
			if (previous == "." || previous == "?.")
				continue;
			var id = model.index.symbolIdAt(CodeActionRewrite.startAt(tokens, index));
			if (id == null)
				continue;
			var key:String = id, local = outerById.get(key);
			if (local == null)
				continue;
			// The function would write its parameter, not the local.
			if (CodeActionSyntax.isWriteOccurrence(tokens, index))
				return;
			if (seenKeys.exists(key))
				continue;
			var type = Monomorphs.follow(local.type);
			if (seenNames.exists(local.name) || !CodeActionSyntax.isUsableParamType(type))
				return;
			seenKeys.set(key, true);
			seenNames.set(local.name, true);
			free.push({name: local.name, typeText: LanguageService.compilerTypeName(type), symKey: key});
		}

		var typeName = LanguageService.sourceName(site.type),
			imports = typeImportEdits(service, state, ast, site.type);
		if (imports == null)
			return;
		var used = CodeActionExtract.collectExtractFunctionUsedNames(ast, enclosing.cls, allNames),
			fnName = "build" + typeName,
			suffix = 2;
		while (used.exists(fnName)) {
			fnName = "build" + typeName + suffix;
			suffix++;
		}

		var newline = file.text.contains("\r\n") ? "\r\n" : "\n",
			fnLine = SourceEdits.lineStartAt(file, fnStart),
			fnIndent = CodeActionSyntax.leadingWhitespace(file, fnLine),
			step = CodeActionSyntax.detectStepIndent(file, enclosing.bodyOpen, enclosing.bodyClose, tokens, fnIndent),
			selectionIndent = CodeActionSyntax.leadingWhitespace(file, SourceEdits.lineStartAt(file, from)),
			lines = file.slice(from, to).split("\n");
		for (index in 1...lines.length)
			if (lines[index].startsWith(selectionIndent))
				lines[index] = fnIndent + step + lines[index].removePrefix(selectionIndent);
		var body = lines.join("\n").replace("\r\n", "\n").replace("\n", newline),
			parameters = [for (entry in free) entry.name + ":" + entry.typeText].join(", "),
			values = [for (entry in free) entry.name].join(", "),
			modifier = enclosing.isClassMethod && enclosing.isStatic ? "static function" : "function",
			helper = '$newline$newline$fnIndent$modifier $fnName($parameters):$typeName {$newline'
				+ '$fnIndent${step}return $body;$newline$fnIndent}',
			after = CodeActionRewrite.endAt(tokens, enclosing.bodyClose);
		imports.push(edit(state, from, to, '$fnName($values)'));
		imports.push({
			path: file.path,
			span: new SourceSpan(file, after, after),
			replacement: helper,
			revision: state.revision,
			stale: false
		});
		push(result, "refactor.extract", "widget:" + from, "Extract widget", imports);
	}
}
