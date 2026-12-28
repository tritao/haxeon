package lint;

import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Token.TokenKind;

/** A class that implements a UI description interface, found by rule `class-view`. */
typedef ClassView = {
	/** Where the class's name is. */
	final start:Int;
	final name:String;
	/** The interface it implements, as written. */
	final implemented:String;
}

/**
 * Opt-in syntax lint rule `class-view`: flags a class that implements `View`, `ScopedView`, `Component` or `Stateful`,
 * named alone or by its package path (ADR 0046, decision 6). A UI description is a value: a struct, whose equality the
 * compiler synthesizes from its fields' types, where a class compares by identity and builds its body again each time its
 * caller runs. A package of descriptions enables the rule in its `[lint]`; there is no fix, since making a class a struct
 * changes how its fields compare.
 *
 * A class implementing them through a superclass is not flagged here: its superclass is, where it is declared.
 */
class ClassViewLint {
	/** What the rule says of a class description it finds. */
	public static function message(item:ClassView):String
		return 'class "${item.name}" implements ${item.implemented}: a description is a struct, whose '
			+ 'equality is synthesized from the types of its fields';

	static final Interfaces = ["View", "ScopedView", "Component", "Stateful"];

	public static function find(code:Array<FormatToken>):Array<ClassView> {
		var found:Array<ClassView> = [];
		for (i in 0...code.length) {
			if (FormatTokenTools.syntaxKind(code[i]) != TokenKind.Class || i + 1 >= code.length
				|| FormatTokenTools.syntaxKind(code[i + 1]) != TokenKind.Identifier) continue;
			var name = code[i + 1];
			var cursor = i + 2, angles = 0;
			while (cursor < code.length) {
				var kind = FormatTokenTools.syntaxKind(code[cursor]);
				if (kind == TokenKind.LeftBrace || kind == TokenKind.Semicolon) break;
				if (kind == TokenKind.Less) angles++;
				else if (kind == TokenKind.Greater) angles--;
				else if (kind == TokenKind.Implements && angles == 0) {
					var implemented = interfaceAt(code, cursor + 1);
					if (implemented != null) {
						found.push({start: name.start, name: name.text, implemented: implemented});
						break;
					}
				}
				cursor++;
			}
		}
		return found;
	}

	/** The description interface named from `index` (`View`, `haxeon.ui.core.View`), or null for another type. */
	static function interfaceAt(code:Array<FormatToken>, index:Int):Null<String> {
		if (index >= code.length || FormatTokenTools.syntaxKind(code[index]) != TokenKind.Identifier) return null;
		var written = code[index].text, last = code[index].text, cursor = index + 1;
		while (cursor + 1 < code.length && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Dot
			&& FormatTokenTools.syntaxKind(code[cursor + 1]) == TokenKind.Identifier) {
			last = code[cursor + 1].text;
			written += "." + last;
			cursor += 2;
		}
		return Interfaces.contains(last) ? written : null;
	}
}
