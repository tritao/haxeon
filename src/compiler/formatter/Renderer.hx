package compiler.formatter;

import compiler.formatter.FormatConfig.FormatConfigTools;
import compiler.formatter.FormatToken.FormatTokenKind;
import compiler.formatter.LayoutSolver.LineLayout;

/** Renders a solved logical line without consulting the original whitespace. */
class Renderer {
	public static function render(line:UnwrappedLine, layout:LineLayout, boundaries:Array<Boundary>,
			config:FormatConfig):Array<String> {
		var result:Array<String> = [];
		for (physical in layout.lines) {
			var output = new StringBuf();
			var verbatim = line.tokens.length == 1 && line.tokens[0].kind.match(FormatTokenKind.FormatterOff);
			var indentText = verbatim ? "" : FormatConfigTools.indentation(physical.indent, config);
			if (!verbatim)
				output.add(indentText);
			for (index in physical.start...physical.end + 1) {
				if (index > physical.start)
					addSpaces(output, boundaries[index - 1].spaces);
				var token = line.tokens[index];
				if (token.kind == FormatTokenKind.DocComment && token.text.indexOf("\n") >= 0)
					output.add(reindentDocComment(token.text, indentText, config));
				else
					output.add(token.text);
			}
			result.push(output.toString());
		}
		return result;
	}

	/** Normalizes continuation-line indentation of a multi-line doc comment to match `config`. */
	static function reindentDocComment(text:String, baseIndent:String, config:FormatConfig):String {
		var hasCrLf = text.indexOf("\r\n") >= 0;
		var newline = hasCrLf ? "\r\n" : "\n";
		var lines = hasCrLf ? text.split("\r\n") : text.split("\n");
		var unit = FormatConfigTools.indentation(1, config);
		var out = new StringBuf();
		out.add(lines[0]);
		for (i in 1...lines.length) {
			out.add(newline);
			var raw = lines[i];
			var trimmed = StringTools.ltrim(raw);
			if (trimmed.length == 0)
				continue;
			if (StringTools.startsWith(trimmed, "*")) {
				out.add(baseIndent);
				out.add(" ");
				out.add(trimmed);
			} else if (!config.useTabs && raw.indexOf("\t") >= 0) {
				var cursor = 0;
				while (cursor < raw.length
					&& (raw.charCodeAt(cursor) == "\t".code || raw.charCodeAt(cursor) == " ".code)) {
					if (raw.charCodeAt(cursor) == "\t".code)
						out.add(unit);
					else
						out.add(" ");
					cursor++;
				}
				out.add(raw.substr(cursor));
			} else {
				out.add(raw);
			}
		}
		return out.toString();
	}

	static function addSpaces(output:StringBuf, count:Int):Void
		for (_ in 0...count)
			output.add(" ");
}
