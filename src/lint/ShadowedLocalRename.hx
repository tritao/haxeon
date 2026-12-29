package lint;

import std.text.TextCursor;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.formatter.FormatScanner;
import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.service.SourceEdits;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstObjectField;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.Parser;
import compiler.syntax.Token.TokenKind;
import compiler.types.analysis.BindingWalker;
import compiler.types.analysis.LocalBindingChecker;

/** One replacement of a rename, in byte offsets. */
typedef RenameEdit = {
	final start:Int;
	final end:Int;
	final text:String;
}

/** How `--fix` renames one shadowing local, or why it does not (`edits` is then empty). */
typedef ShadowRename = {
	final edits:Array<RenameEdit>;
	final replacement:Null<String>;
	final unsafeReason:Null<String>;
}

/** Where a name is written as an identifier, and what the tokens around it say it is. */
private typedef Mention = {
	final name:String;
	final start:Int;

	/** Follows a `.` or `?.`: a field, whatever the locals are. */
	final isField:Bool;

	/** Names a field or parameter before its `:`. */
	final isKey:Bool;

	/** `f(name:)`, which passes the local `name` to the parameter `name`. */
	final isNamedShorthand:Bool;

	/** In text the scanner does not read (`@formatter:off`). */
	final isOpaque:Bool;
}

/**
 * The `--fix` of rule `shadowed-local` (LocalBindingLint): renames the inner local to a name the file does not contain.
 *
 * `BindingWalker` resolves each use of a name as the typer scopes it, including those in interpolated strings, and every place
 * the enclosing function writes the name must then be explained: the local itself, another local of the name, a field, or a
 * key. One mention left over (in code `#if` leaves out, in a type path, ...) and the local is not renamed. Nor is a name a
 * bare case pattern binds, nor a local such a pattern hides: `case x:` matches a constant when the matched type has an `x`,
 * which only types tell.
 *
 * The renamed text is then parsed and walked again, and kept only if every name still resolves to the declaration it did.
 */
class ShadowedLocalRename extends BindingWalker {
	final file:SourceFile;

	/** The names being renamed, for which mentions are recorded. */
	final names:Map<String, Bool>;

	final mentions:Array<Mention>;

	/** The declaration whose name is written at an offset, and the offsets that refer to a declaration. */
	final declarationAt:Map<Int, Int> = [];

	final referenceAt:Map<Int, Int> = [];

	/** For each declaration, the function or initializer it is in. */
	final regions:Map<Int, SourceSpan> = [];

	/** Declarations that must keep their name, and why. */
	final unsafe:Map<Int, String> = [];

	/** Where an initializer's field `{x}` stands for `x = x`, and where a field is named before its `=`. */
	final fieldShorthands:Map<Int, Bool> = [];

	final fieldKeys:Map<Int, Bool> = [];

	/** Where a `name = pattern` capture starts, which always binds, and the names the current case captured. */
	final captures:Map<Int, Bool> = [];

	var caseCaptures:Map<String, Int> = [];

	/** What the walk resolved, in order, with each local as the number of its declaration: equal before and after a rename. */
	final resolved:Array<String> = [];

	final ordinals:Map<Int, Int> = [];
	var ordinalCount = 0;
	var region:SourceSpan;

	function new(file:SourceFile, names:Map<String, Bool>, mentions:Array<Mention>) {
		super();
		this.file = file;
		this.names = names;
		this.mentions = mentions;
		region = new SourceSpan(file, 0, 0);
	}

	/** The rename of each local whose name `starts` says is written there, in order. `program` is `file` parsed without defines. */
	public static function plan(file:SourceFile, program:AstProgram,
			shadows:Array<{start:Int, name:String}>):Array<ShadowRename> {
		var names:Map<String, Bool> = [];
		for (shadow in shadows)
			names.set(shadow.name, true);
		var mentions:Array<Mention> = [];
		try
			collectMentions(file, file.text, 0, names, mentions)
		catch (_:haxe.Exception)
			return [for (_ in shadows) refused("the file's tokens cannot be read")];
		var walker = new ShadowedLocalRename(file, names, mentions);
		walker.walkProgram(program);
		var taken:Map<String, Bool> = [],
			plans = [for (shadow in shadows) walker.rename(shadow.start, shadow.name, taken)];
		if (walker.preserved(plans))
			return plans;
		// One of them changes what a name means: keep those that do not on their own.
		plans = [for (plan in plans)
			plan.edits.length == 0 || walker.preserved([plan]) ? plan : refused("renaming it changes what another name means")];
		return walker.preserved(plans) ? plans : [for (_ in shadows) refused("renaming it changes what another name means")];
	}

	static function refused(reason:String):ShadowRename
		return {edits: [], replacement: null, unsafeReason: reason};

	function rename(start:Int, name:String, taken:Map<String, Bool>):ShadowRename {
		var declaration = declarationAt.get(start);
		if (declaration == null)
			return refused("its declaration was not found");
		var reason = unsafe.get(declaration);
		if (reason != null)
			return refused(reason);
		var within = regions.get(declaration);
		if (within == null)
			return refused("its declaration was not found");
		var replacement = freshName(name, within.start, taken), edits:Array<RenameEdit> = [], found = 0;
		for (mention in mentions) {
			if (mention.name != name || mention.start < within.start || mention.start >= within.end)
				continue;
			var at = mention.start, end = at + name.byteLength();
			if (at == start) {
				edits.push({start: at, end: end, text: replacement});
				found++;
			} else if (referenceAt.exists(at)) {
				if (referenceAt.get(at) != declaration)
					continue;
				found++;
				if (mention.isNamedShorthand)
					edits.push({start: end, end: end + colonLength(end), text: ': $replacement'});
				else if (fieldShorthands.exists(at))
					edits.push({start: end, end: end, text: ' = $replacement'});
				else
					edits.push({start: at, end: end, text: replacement});
			} else if (at > start && (mention.isOpaque || (!declarationAt.exists(at) && !fieldKeys.exists(at) && !mention.isField
				&& !mention.isKey)))
				return refused('line ${file.lineAt(at)} mentions "$name" where its meaning is not known');
		}
		var expected = 1;
		for (reference in referenceAt)
			if (reference == declaration)
				expected++;
		if (found != expected)
			return refused("one of its uses was not found");
		taken.set('${within.start}:$replacement', true);
		return {edits: edits, replacement: replacement, unsafeReason: null};
	}

	/** From the end of a named argument's name past its colon. */
	function colonLength(from:Int):Int {
		var at = from;
		while (file.bytes.get(at) != ":".code)
			at++;
		return at + 1 - from;
	}

	/**
	 * `innerName`, or the first of `innerName2`, `innerName3`, ... that is written nowhere in the file, so it can hide nothing,
	 * and that no other rename in the function at `within` takes.
	 */
	function freshName(name:String, within:Int, taken:Map<String, Bool>):String {
		var second = name.isEmpty() ? name.endIndex() : name.indexAfter(name.startIndex());
		var base = "inner" + name.slice(name.startIndex(), second).toUpperCase() + name.slice(second),
			candidate = base, suffix = 2;
		while (taken.exists('$within:$candidate') || LocalBindingChecker.wordAt(file.bytes, candidate, 0, file.bytes.length) >= 0)
			candidate = base + suffix++;
		return candidate;
	}

	/** Whether every name of the file resolves to the same declaration once `plans` are applied. */
	function preserved(plans:Array<ShadowRename>):Bool {
		var edits = new SourceEdits(file);
		for (plan in plans)
			for (edit in plan.edits)
				edits.replace(edit.start, edit.end, edit.text);
		var edited = new SourceFile(file.path, edits.apply()), program = UnwrapInTryLint.parseProgram(edited);
		if (program == null)
			return false;
		var after = new ShadowedLocalRename(edited, new Map<String, Bool>(), []);
		after.walkProgram(program);
		if (after.resolved.length != resolved.length)
			return false;
		for (index in 0...resolved.length)
			if (after.resolved[index] != resolved[index])
				return false;
		return true;
	}

	function walkProgram(program:AstProgram):Void {
		for (fn in UnwrapInTryLint.functionsOf(program))
			walkRegion(fn.span, () -> walkFunctionBody(fn.arguments, fn.body));
		for (initializer in UnwrapInTryLint.initializersOf(program))
			walkRegion(Parser.expressionSpan(initializer), () -> expression(initializer));
	}

	function walkRegion(span:SourceSpan, walk:() -> Void):Void {
		region = span;
		var scope = enterScope();
		walk();
		leaveScope(scope);
	}

	// Bindings.

	override function declared(name:String, declaration:Int, kind:BindingKind, type:Null<AstType>,
			initializer:Null<AstExpression>, nameSpan:Null<SourceSpan>):Void {
		if (!ordinals.exists(declaration))
			ordinals.set(declaration, ordinalCount++);
		resolved.push('declare ${ordinals.get(declaration)}');
		if (!names.exists(name) || nameSpan == null)
			return;
		var at = nameSpan.start, known = declarationAt.get(at);
		if (known != null && known != declaration)
			keepBoth(known, declaration);
		declarationAt.set(at, declaration);
		if (!regions.exists(declaration))
			regions.set(declaration, region);
		if (kind != Pattern)
			return;
		if (!captures.exists(at)) {
			// A constant of the matched type, perhaps: then the case's `x` is an outer local, which must keep its name too.
			var reason = 'a case pattern "$name" may name a constant';
			unsafe.set(declaration, reason);
			for (index in 0...bindingNames.length)
				if (bindingNames[index] == name)
					unsafe.set(bindingDeclarations[index], reason);
			return;
		}
		var other = caseCaptures.get(name);
		if (other != null)
			keepBoth(other, declaration);
		caseCaptures.set(name, declaration);
	}

	function keepBoth(left:Int, right:Int):Void {
		unsafe.set(left, "several declarations share it");
		unsafe.set(right, "several declarations share it");
	}

	function refer(root:String, declaration:Int, at:Int):Void {
		if (declaration == BindingWalker.NONE || !names.exists(root))
			return;
		var known = referenceAt.get(at);
		if (known != null && known != declaration)
			keepBoth(known, declaration);
		referenceAt.set(at, declaration);
	}

	function resolvedTo(what:String, name:String, declaration:Int):Void {
		var dot = name.find("."), ordinal = ordinals.get(declaration);
		resolved.push(ordinal == null ? '$what "$name"' : '$what $ordinal${dot == null ? "" : name.slice(dot)}');
	}

	override function used(name:String, declaration:Int, span:SourceSpan):Void {
		resolvedTo("read", name, declaration);
		refer(BindingWalker.rootOf(name), declaration, span.start);
	}

	override function memberCall(local:String, declaration:Int, name:String, dot:Int, span:SourceSpan):Void {
		resolvedTo("call", name, declaration);
		refer(local, declaration, span.start);
	}

	override function written(name:String, declaration:Int, span:SourceSpan):Void {
		resolvedTo("write", name, declaration);
		var root = BindingWalker.rootOf(name);
		if (declaration == BindingWalker.NONE || !names.exists(root))
			return;
		// The statement's span, whose target comes first, after the `++` or `--` of a prefix form.
		for (mention in mentions)
			if (mention.name == root && mention.start >= span.start && mention.start < span.end) {
				refer(root, declaration, mention.start);
				return;
			}
		unsafe.set(declaration, "one of its uses was not found");
	}

	// Case patterns.

	override function bindCasePatterns(patterns:Array<AstExpression>, span:SourceSpan):Void {
		var outer = caseCaptures;
		caseCaptures = [];
		super.bindCasePatterns(patterns, span);
		caseCaptures = outer;
	}

	override function bindColumnarCasePatterns(body:AstBody, start:Int, count:Int, span:SourceSpan):Void {
		var outer = caseCaptures;
		caseCaptures = [];
		super.bindColumnarCasePatterns(body, start, count, span);
		caseCaptures = outer;
	}

	override function bindPattern(pattern:AstExpression, span:SourceSpan):Void {
		switch pattern {
			case Capture(_, _, captureSpan):
				captures.set(captureSpan.start, true);
			default:
		}
		super.bindPattern(pattern, span);
	}

	override function bindColumnarPattern(body:AstBody, patternId:AstExprId, span:SourceSpan):Void {
		if (body.exprKindAt(patternId) == KCapture)
			captures.set(body.exprSpanAt(patternId).start, true);
		super.bindColumnarPattern(body, patternId, span);
	}

	// Names that are not locals.

	override function columnarExpression(body:AstBody, id:AstExprId):Void {
		var kind = body.exprKindAt(id);
		switch kind {
			case KObjectLiteral:
				columnarFields(body, body.exprArg0At(id), body.exprArg1At(id), false);
			case KObjectInitializer:
				columnarFields(body, body.exprArg1At(id), body.exprAuxAt(id), true);
			case KRecordUpdate:
				columnarFields(body, body.exprArg1At(id), body.exprAuxAt(id), false);
			case KNamedArgument:
				resolved.push('argument ${body.strings[body.exprArg0At(id)]}');
			case KMember | KMethodCall:
				resolved.push('member ${body.strings[body.exprArg1At(id)]}');
			case KStringLiteral:
				resolved.push('text ${body.strings[body.exprArg0At(id)]}');
			default:
		}
		super.columnarExpression(body, id);
	}

	function columnarFields(body:AstBody, start:Int, count:Int, initializer:Bool):Void
		for (index in 0...count) {
			var valueId:AstExprId = body.poolAt(start + index * 3 + 1);
			field(body.strings[body.poolAt(start + index * 3)], body.extraSpanAt(body.poolAt(start + index * 3 + 2)),
				body.exprSpanAt(valueId), initializer);
		}

	override function expression(value:AstExpression):Void {
		switch value {
			case ObjectLiteral(fields, _):
				syntaxFields(fields, false);
			case ObjectInitializer(_, fields, _, isUpdate):
				syntaxFields(fields, isUpdate != true);
			case NamedArgument(name, _, _):
				resolved.push('argument $name');
			case Member(_, name, _), MethodCall(_, name, _, _):
				resolved.push('member $name');
			case StringLiteral(text, _):
				resolved.push('text $text');
			default:
		}
		super.expression(value);
	}

	function syntaxFields(fields:Array<AstObjectField>, initializer:Bool):Void
		for (entry in fields)
			field(entry.name, entry.span, Parser.expressionSpan(entry.value), initializer);

	/** A field given a value: its span starts at its name, and so does the value's when `{x}` is written for `{x = x}`. */
	function field(name:String, span:SourceSpan, value:SourceSpan, initializer:Bool):Void {
		resolved.push('field $name');
		if (names.exists(name))
			(initializer && span.start == value.start ? fieldShorthands : fieldKeys).set(span.start, true);
	}

	// Tokens.

	/** Adds where `text`, which starts `shift` bytes into the file, writes one of `names`, interpolated expressions included. */
	static function collectMentions(file:SourceFile, text:String, shift:Int, names:Map<String, Bool>,
			mentions:Array<Mention>):Void {
		var part = new SourceFile(file.path, text), all = new FormatScanner(part).scan(), code:Array<FormatToken> = [];
		for (token in all)
			if (FormatTokenTools.isSyntax(token))
				code.push(token);
			else if (token.kind == FormatTokenKind.FormatterOff)
				for (name in names.keys()) {
					var at = LocalBindingChecker.wordAt(part.bytes, name, token.start, token.end);
					if (at >= 0)
						mentions.push(mention(name, shift + at, true));
				}
		for (index in 0...code.length) {
			var token = code[index];
			switch FormatTokenTools.codeKind(token) {
				case TokenKind.Identifier if (names.exists(token.text)):
					var before = kindAt(code, index - 1), after = kindAt(code, index + 1), last = kindAt(code, index + 2);
					// The third dot of `0...x` is not a field's.
					var isField = before == TokenKind.QuestionDot || (before == TokenKind.Dot && kindAt(code, index - 2) != TokenKind.Dot),
						opens = before == TokenKind.LeftBrace || before == TokenKind.LeftParen || before == TokenKind.Comma,
						omitted = last == TokenKind.Comma || last == TokenKind.RightParen;
					mentions.push({
						name: token.text,
						start: shift + token.start,
						isField: isField,
						isKey: opens && after == TokenKind.Colon && !omitted,
						isNamedShorthand: opens && after == TokenKind.Colon && omitted,
						isOpaque: false
					});
				case TokenKind.StringLiteral if (StringTools.startsWith(token.text, "'") && token.text.contains("$")):
					collectInterpolated(file, token.text, shift + token.start, names, mentions);
				default:
			}
		}
	}

	/** Reads a single-quoted string as `Parser.parseStringExpressionCol` does: `$$` is a dollar, `$name` and `${...}` are code. */
	static function collectInterpolated(file:SourceFile, text:String, shift:Int, names:Map<String, Bool>,
			mentions:Array<Mention>):Void {
		var bytes = text.utf8Bytes(), index = 1, end = bytes.length - 1;
		while (index < end) {
			var code = bytes.get(index);
			if (code == "\\".code) {
				index += 2;
				continue;
			}
			if (code != "$".code || index + 1 >= end) {
				index++;
				continue;
			}
			var start = index + 1, next = bytes.get(start);
			if (next == "$".code)
				index += 2;
			else if (next == "{".code) {
				start++;
				index = interpolationClose(text, start, new SourceSpan(file, shift, shift));
				collectMentions(file, text.slice(bytes.textIndex(start), bytes.textIndex(index)), shift + start, names,
					mentions);
				index++;
			} else if (Parser.isInterpolationIdentifierStart(next)) {
				index = start;
				while (index < end && Parser.isInterpolationIdentifierPart(bytes.get(index)))
					index++;
				var name = text.slice(bytes.textIndex(start), bytes.textIndex(index));
				if (names.exists(name))
					mentions.push(mention(name, shift + start, false));
			} else
				index++;
		}
	}

	/**
		The byte of the string literal `text` where the `${` expression that begins at byte `start` ends.
		`Parser.interpolationEnd` takes and answers UTF-16 units, so the two are converted around it.
	 **/
	static function interpolationClose(text:String, start:Int, span:SourceSpan):Int {
		var bytes = text.utf8Bytes(),
			from = bytes.textIndex(start),
			units = 0,
			total = 0;
		for (_ in text.slice(text.startIndex(), from).utf16Units())
			units++;
		for (_ in text.utf16Units())
			total++;
		// The literal's closing quote is one unit.
		var close = Parser.interpolationEnd(text, units, total - 1, span),
			cursor = new TextCursor(text, from);
		while (units < close)
			units += cursor.advance() >= 0x10000 ? 2 : 1;
		return text.slice(text.startIndex(), cursor.index()).byteLength();
	}

	static function mention(name:String, start:Int, isOpaque:Bool):Mention
		return {
			name: name,
			start: start,
			isField: false,
			isKey: false,
			isNamedShorthand: false,
			isOpaque: isOpaque
		};

	static function kindAt(code:Array<FormatToken>, index:Int):Null<TokenKind>
		return index < 0 || index >= code.length ? null : FormatTokenTools.syntaxKind(code[index]);
}
