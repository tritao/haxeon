package cli.lint;

import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Token.TokenKind;

/** One legacy Haxe 4 property declaration `var name(read, write)` found by rule `legacy-property`. */
typedef LegacyProperty = {
	final start:Int;
	final name:String;
	final read:String;
	final write:String;
	final suggestion:String;
}

/**
 * Opt-in syntax lint rule `legacy-property`: flags legacy Haxe 4 property syntax `var name(read, write):T` and suggests
 * modern Haxeon property syntax (`private(set) var` or `var name:T { get ...; set(v) ... }`).
 */
class LegacyPropertyLint {
	public static function find(code:Array<FormatToken>):Array<LegacyProperty> {
		var found:Array<LegacyProperty> = [];
		var index = 0;
		while (index + 6 < code.length) {
			if (FormatTokenTools.syntaxKind(code[index]) == TokenKind.Var
				&& FormatTokenTools.syntaxKind(code[index + 1]) == TokenKind.Identifier
				&& FormatTokenTools.syntaxKind(code[index + 2]) == TokenKind.LeftParen
				&& isAccessMode(code[index + 3])
				&& FormatTokenTools.syntaxKind(code[index + 4]) == TokenKind.Comma
				&& isAccessMode(code[index + 5])
				&& FormatTokenTools.syntaxKind(code[index + 6]) == TokenKind.RightParen) {
				var name = code[index + 1].text,
					read = code[index + 3].text,
					write = code[index + 5].text;
				found.push({
					start: code[index].start,
					name: name,
					read: read,
					write: write,
					suggestion: suggest(name, read, write)
				});
				index += 7;
				continue;
			}
			index++;
		}
		return found;
	}

	static function isAccessMode(token:FormatToken):Bool {
		return switch FormatTokenTools.syntaxKind(token) {
			case TokenKind.Default: true;
			case TokenKind.Identifier:
				switch token.text {
					case "null", "never", "get", "set", "dynamic": true;
					default: false;
				}
			default: false;
		};
	}

	static function suggest(name:String, read:String, write:String):String {
		return switch [read, write] {
			case ["default", "null"]: 'use "private(set) var $name"';
			case ["get", "never"]: 'use "var $name:T { get ... }"';
			case ["get", "set"]: 'use "var $name:T { get ...; set(v) ... }"';
			case ["never", "set"]: 'use "var $name:T { set(v) ... }"';
			case ["default", "never"]: 'use "final $name" or "private(set) var $name"';
			default: 'prefer modern property syntax "{ get ...; set(v) ... }" or "private(set) var"';
		};
	}
}
