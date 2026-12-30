import haxeon.ui.Color;

/** Light and dark color palettes matching the Haxeon website tokens. */
struct CodePalette {
	public final editorBg:Color;
	public final gutterBg:Color;
	public final gutterText:Color;
	public final gutterActiveText:Color;
	public final activeLineBg:Color;
	public final bracketMatchBg:Color;
	public final highlightReadBg:Color;
	public final highlightWriteBg:Color;
	public final inlayHintBg:Color;
	public final inlayHintText:Color;
	public final toolbarBg:Color;
	public final statusBg:Color;
	public final border:Color;
	public final text:Color;
	public final muted:Color;
	public final accent:Color;
	public final errorColor:Color;
	public final warningColor:Color;
	public final successColor:Color;

	// Syntax & LSP semantic colors
	public final keyword:Color;
	public final typeName:Color;
	public final funcName:Color;
	public final variable:Color;
	public final property:Color;
	public final parameter:Color;
	public final enumMember:Color;
	public final stringLit:Color;
	public final numberLit:Color;
	public final comment:Color;
	public final operator:Color;

	public static function forTheme(light:Bool):CodePalette {
		if (light) {
			return CodePalette(editorBg: Color.rgba(0.985, 0.988, 0.994, 1.0),
				gutterBg: Color.rgba(0.955, 0.962, 0.975, 1.0),
				gutterText: Color.rgba(0.47, 0.52, 0.60, 1.0),
				gutterActiveText: Color.rgba(0.14, 0.18, 0.25, 1.0),
				activeLineBg: Color.rgba(0.18, 0.42, 0.85, 0.06),
				bracketMatchBg: Color.rgba(0.18, 0.42, 0.85, 0.16),
				highlightReadBg: Color.rgba(0.18, 0.42, 0.85, 0.14),
				highlightWriteBg: Color.rgba(0.76, 0.49, 0.05, 0.20),
				inlayHintBg: Color.rgba(0.18, 0.42, 0.85, 0.08),
				inlayHintText: Color.rgba(0.38, 0.45, 0.56, 0.92),
				toolbarBg: Color.rgba(0.945, 0.953, 0.968, 1.0),
				statusBg: Color.rgba(0.935, 0.945, 0.962, 1.0),
				border: Color.rgba(0.84, 0.87, 0.91, 1.0),
				text: Color.rgba(0.11, 0.14, 0.20, 1.0),
				muted: Color.rgba(0.42, 0.47, 0.55, 1.0),
				accent: Color.rgba(0.16, 0.44, 0.84, 1.0),
				errorColor: Color.rgba(0.82, 0.19, 0.22, 1.0),
				warningColor: Color.rgba(0.76, 0.49, 0.05, 1.0),
				successColor: Color.rgba(0.12, 0.56, 0.34, 1.0),
				keyword: Color.rgba(0.58, 0.16, 0.68, 1.0),
				typeName: Color.rgba(0.08, 0.46, 0.52, 1.0),
				funcName: Color.rgba(0.14, 0.37, 0.78, 1.0),
				variable: Color.rgba(0.14, 0.17, 0.23, 1.0),
				property: Color.rgba(0.20, 0.33, 0.58, 1.0),
				parameter: Color.rgba(0.62, 0.32, 0.08, 1.0),
				enumMember: Color.rgba(0.09, 0.49, 0.38, 1.0),
				stringLit: Color.rgba(0.13, 0.50, 0.26, 1.0),
				numberLit: Color.rgba(0.72, 0.34, 0.06, 1.0),
				comment: Color.rgba(0.46, 0.51, 0.58, 1.0),
				operator: Color.rgba(0.32, 0.37, 0.45, 1.0));
		}
		return CodePalette(editorBg: Color.rgba(0.067, 0.082, 0.118, 1.0),
			gutterBg: Color.rgba(0.055, 0.069, 0.102, 1.0),
			gutterText: Color.rgba(0.38, 0.44, 0.55, 1.0),
			gutterActiveText: Color.rgba(0.84, 0.88, 0.95, 1.0),
			activeLineBg: Color.rgba(0.42, 0.62, 0.98, 0.08),
			bracketMatchBg: Color.rgba(0.42, 0.62, 0.98, 0.22),
			highlightReadBg: Color.rgba(0.42, 0.62, 0.98, 0.17),
			highlightWriteBg: Color.rgba(0.95, 0.72, 0.28, 0.22),
			inlayHintBg: Color.rgba(0.42, 0.62, 0.98, 0.11),
			inlayHintText: Color.rgba(0.58, 0.66, 0.78, 0.92),
			toolbarBg: Color.rgba(0.085, 0.104, 0.148, 1.0),
			statusBg: Color.rgba(0.052, 0.065, 0.095, 1.0),
			border: Color.rgba(0.16, 0.20, 0.28, 1.0),
			text: Color.rgba(0.87, 0.90, 0.96, 1.0),
			muted: Color.rgba(0.55, 0.61, 0.72, 1.0),
			accent: Color.rgba(0.36, 0.64, 0.98, 1.0),
			errorColor: Color.rgba(0.96, 0.40, 0.44, 1.0),
			warningColor: Color.rgba(0.95, 0.72, 0.28, 1.0),
			successColor: Color.rgba(0.31, 0.80, 0.56, 1.0),
			keyword: Color.rgba(0.78, 0.57, 0.97, 1.0),
			typeName: Color.rgba(0.42, 0.84, 0.82, 1.0),
			funcName: Color.rgba(0.48, 0.72, 0.99, 1.0),
			variable: Color.rgba(0.87, 0.90, 0.96, 1.0),
			property: Color.rgba(0.66, 0.82, 0.99, 1.0),
			parameter: Color.rgba(0.96, 0.72, 0.48, 1.0),
			enumMember: Color.rgba(0.52, 0.88, 0.72, 1.0),
			stringLit: Color.rgba(0.56, 0.85, 0.56, 1.0),
			numberLit: Color.rgba(0.96, 0.68, 0.42, 1.0),
			comment: Color.rgba(0.44, 0.50, 0.61, 1.0),
			operator: Color.rgba(0.68, 0.74, 0.84, 1.0));
	}

	public function semanticColor(tokenType:String):Null<Color> {
		return switch tokenType {
			case "keyword" | "modifier": keyword;
			case "type" | "class" | "struct" | "enum" | "interface" | "typeParameter" | "namespace": typeName;
			case "function" | "method" | "macro": funcName;
			case "property" | "field": property;
			case "parameter": parameter;
			case "enumMember": enumMember;
			case "variable": variable;
			case "string": stringLit;
			case "number": numberLit;
			case "comment": comment;
			case "operator": operator;
			default: null;
		};
	}
}
