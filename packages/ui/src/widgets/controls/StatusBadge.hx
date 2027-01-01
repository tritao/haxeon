package haxeon.ui.widgets.controls;

import haxeon.ui.Color;
import haxeon.ui.CornerRadii;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.Length;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Box;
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
 * When `dotColor` is provided (or via `StatusBadge.dot`), renders a compact neutral `surfaceSunken` pill with a 6 px
 * colored dot and primary caption text.
 */
struct StatusBadge implements View implements Equatable {
	static final LabelTextStyle = TextStyleOverride.paragraph(TextWrap.None);
	static final DotLabelTextStyle = TextStyleOverride.combine(TextStyleOverride.text(Length.px(11.0)),
		TextStyleOverride.paragraph(TextWrap.None));
	static final NoClasses:Array<StyleClass> = [];

	/** Short status text displayed inside the badge. */
	public final label:String;

	/** Semantic tone selecting foreground and pill-fill colors from `ThemeTokens`. */
	public final tone:StatusTone;

	/** Optional custom dot color switching the badge to compact `surfaceSunken` dot-pill presentation. */
	public final dotColor:Null<Color>;

	final classes:Array<StyleClass>;

	/** Creates a status badge with `label`, optional semantic `tone`, optional `dotColor`, and optional `classes`. */
	public function new(label:String, tone:StatusTone = StatusTone.Neutral, ?dotColor:Color,
			?classes:Array<StyleClass>) {
		this.label = label;
		this.tone = tone;
		this.dotColor = dotColor;
		this.classes = classes == null || classes.length == 0 ? NoClasses : classes.copy();
	}

	/** Creates a compact neutral pill with a 6 px `tint` dot and 11 px primary text. */
	public static function dot(label:String, tint:Color, ?classes:Array<StyleClass>):StatusBadge
		return StatusBadge(label, StatusTone.Neutral, tint, classes);

	public function build(context:BuildContext):ViewRoot {
		var tokens = context.theme.tokens;
		var dotTint = dotColor;
		if (dotTint != null) {
			var dotStyle = LayoutStyle {
				width = LayoutAxis.fit(),
				height = LayoutAxis.fit(),
				padding = Insets(5.0, 2.0, 5.0, 2.0),
				childGap = 4.0,
				childAlignY = LayoutAlignmentY.Center,
				background = tokens.surfaceSunken,
				radius = CornerRadii.all(tokens.radiusSmall)
			};
			return Row([
				Keyed("dot", Box(LayoutAxis.fixed(6.0), LayoutAxis.fixed(6.0), dotTint, 3.0)),
				Keyed("text", Text(label, null, tokens.textPrimary, DotLabelTextStyle))
			], dotStyle, null, classes).build(context);
		}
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
		return Row([Keyed("text", Text(label, null, foreground, LabelTextStyle))], pillStyle, null, classes)
			.build(context);
	}
}
