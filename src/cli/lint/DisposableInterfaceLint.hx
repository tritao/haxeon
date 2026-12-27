package cli.lint;

import compiler.core.Source.SourceFile;
import compiler.formatter.FormatScanner;
import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.AstVisibility;
import compiler.syntax.Token.TokenKind;

/** One class declaring `public function dispose():Void` without implementing `std.Disposable`. */
typedef DisposableInterfaceFinding = {
	final start:Int;
	final className:String;

	/** Where `--fix` writes ` implements std.Disposable`, at the end of the class's header; -1 when it cannot. */
	final insertAt:Int;
}

/**
 * Opt-in syntax/AST lint rule `disposable-interface`: flags classes declaring a non-override, non-static
 * `public function dispose():Void` (zero parameters, `Void` or omitted return type) without declaring
 * `implements std.Disposable` or `implements Disposable`.
 *
 * `--fix` adds `implements std.Disposable` after what the header already extends and implements. It leaves a class whose
 * header holds an `#if`, one that cannot implement an interface (`@:value`), and a `dispose` that does not satisfy the
 * interface as written: `async`, generic, or with no result type and a `return` of a value.
 */
class DisposableInterfaceLint {
	public static final INSERTED = " implements std.Disposable";

	public static function find(path:String, source:String):Array<DisposableInterfaceFinding> {
		var file = new SourceFile(path, source), program = UnwrapInTryLint.parseProgram(file);
		return program == null ? [] : findInProgram(file, program);
	}

	public static function findInProgram(file:SourceFile, program:AstProgram):Array<DisposableInterfaceFinding> {
		var tokens:Null<Array<FormatToken>> = null;
		var findings:Array<DisposableInterfaceFinding> = [];
		var disposableAliases:Array<String> = ["Disposable", "std.Disposable"];
		for (imp in program.imports)
			if ((imp.path == "std.Disposable" || imp.path == "Disposable") && imp.alias != null)
				disposableAliases.push(imp.alias);
		for (cls in program.classes) {
			if (cls.isExtern == true)
				continue;
			if (implementsDisposable(cls.interfaces, disposableAliases))
				continue;
			for (method in cls.methods)
				if (isDisposeMethod(method)) {
					var scanned = tokens ?? (try new FormatScanner(file).scan() catch (_:haxe.Exception) []);
					tokens = scanned;
					findings.push({
						start: (method.nameSpan ?? method.span).start,
						className: cls.name,
						insertAt: canImplement(cls, method, scanned) ? headerEnd(cls, scanned) : -1
					});
				}
		}
		return findings;
	}

	static function implementsDisposable(interfaces:Array<AstType>, aliases:Array<String>):Bool {
		for (iface in interfaces)
			switch iface {
				case NamedType(name):
					if (aliases.indexOf(name) >= 0)
						return true;
				default:
			}
		return false;
	}

	static function canImplement(cls:AstClass, method:AstFunction, tokens:Array<FormatToken>):Bool {
		for (entry in cls.metadata)
			if (entry.name == "value")
				return false;
		if (method.isAsync == true || (method.typeParameters ?? []).length > 0)
			return false;
		return switch method.result {
			case InferredType: !returnsValue(method, tokens);
			default: true;
		};
	}

	/** Whether the text of `method` has a `return` of a value, in a lambda or not: its result may then be no `Void`. */
	static function returnsValue(method:AstFunction, tokens:Array<FormatToken>):Bool {
		for (index in 0...tokens.length)
			if (tokens[index].start >= method.span.start && tokens[index].start < method.span.end
				&& FormatTokenTools.syntaxKind(tokens[index]) == TokenKind.Return) {
				var next = FormatTokenTools.nextSyntax(tokens, index);
				if (next < 0 || FormatTokenTools.syntaxKind(tokens[next]) != TokenKind.Semicolon)
					return true;
			}
		return false;
	}

	/** The end of the last token before the `{` of the class's body, or -1 when a directive is in the way. */
	static function headerEnd(cls:AstClass, tokens:Array<FormatToken>):Int {
		var name = cls.nameSpan;
		if (name == null)
			return -1;
		// A structure in a type argument or constraint has braces too, but inside `<...>`.
		var angles = 0, end = -1;
		for (token in tokens) {
			if (token.start < name.start)
				continue;
			if (token.start >= cls.span.end)
				break;
			switch token.kind {
				case Syntax(kind):
					if (kind == TokenKind.LeftBrace && angles == 0)
						return end;
					if (kind == TokenKind.Less)
						angles++;
					else if (kind == TokenKind.Greater)
						angles--;
					end = token.end;
				case Directive | FormatterOff:
					return -1;
				default:
			}
		}
		return -1;
	}

	static function isDisposeMethod(method:AstFunction):Bool {
		if (method.name != "dispose" || method.isStatic || method.isOverride == true)
			return false;
		if (method.visibility != AstVisibility.Public)
			return false;
		if (method.arguments.length != 0)
			return false;
		return switch method.result {
			case VoidType | InferredType: true;
			default: false;
		};
	}
}
