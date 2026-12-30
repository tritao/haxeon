package haxeon.ui.widgets.controls;

import haxeon.ui.Color;
import haxeon.ui.CornerRadii;
import haxeon.ui.Insets;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.Text;

/** Semantic tone of a `StatusBadge`, resolved against the active theme's status tokens. */
enum StatusTone {
	/** Unaccented secondary-text status with no pill background. */
	Neutral;

	/** Informational status using the theme's `info` / `infoSurface` tokens. */
	Info;

	/** Positive/passing status using the theme's `success` / `successSurface` tokens. */
	Success;

	/** Cautionary status using the theme's `warning` / `warningSurface` tokens. */
	Warning;

	/** Error/critical status using the theme's `danger` / `dangerSurface` tokens. */
	Danger;
}

/**
 * Compact, theme-aware status pill whose foreground and tinted fill come from `ThemeTokens`
 * (`info`/`success`/`warning`/`danger` and their `*Surface` fills), guaranteeing WCAG AA contrast in both light and dark themes.
 */
struct StatusBadge implements View implements Equatable {
	static final LabelTextStyle = TextStyleOverride.paragraph(TextWrap.None);

	/** Short status text displayed inside the badge. */
	public final label:String;

	/** Semantic tone selecting foreground and pill-fill colors from `ThemeTokens`. */
	public final tone:StatusTone;

	/** Creates a status badge with `label` and an optional semantic `tone` (defaults to `StatusTone.Neutral`). */
	public function new(label:String, tone:StatusTone = StatusTone.Neutral) {
		this.label = label;
		this.tone = tone;
	}

	public function build(context:BuildContext):ViewRoot {
		var tokens = context.theme.tokens;
		var foreground:Color = switch tone {
			case Neutral: tokens.textSecondary;
			case Info: tokens.info;
			case Success: tokens.success;
			case Warning: tokens.warning;
			case Danger: tokens.danger;
		};
		var fill:Null<Color> = switch tone {
			case Neutral: null;
			case Info: tokens.infoSurface;
			case Success: tokens.successSurface;
			case Warning: tokens.warningSurface;
			case Danger: tokens.dangerSurface;
		};
		if (fill == null) {
			return Text(label, null, foreground, LabelTextStyle).build(context);
		}
		var pillStyle = LayoutStyle {
			padding = Insets(8.0, 2.0, 8.0, 2.0),
			background = fill,
			radius = CornerRadii.all(999.0)
		};
		return Row([Keyed("text", Text(label, null, foreground, LabelTextStyle))], pillStyle).build(context);
	}
}
