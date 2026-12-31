package haxeon.ui.theme;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.Length;
import haxeon.ui.LengthInsets;

/**
 * The colors and metrics a theme is built from. Each color says what it means (`accent`, `textPrimary`, `surface`,
 * `border` and their kin), not where it is used: the widgets' rules refer to the tokens (`\ThemeTokens.accent`), and an
 * application restyles one widget with its own rules rather than with a token of that widget.
 *
 * Reads are tracked: a body that reads a token runs again when it changes, and a change to a token a rule refers to
 * restyles what the rule matches.
 */
class ThemeTokens implements Observable {
	/** Whether this palette is a dark color scheme. */
	public var isDark:Bool;

	/** The brand color: primary buttons, selected controls and progress. */
	public var accent:Color;

	/** The accent under the pointer. */
	public var accentHover:Color;

	/** The accent while pressed. */
	public var accentPressed:Color;

	/** Ordinary text. */
	public var textPrimary:Color;

	/** Secondary text: hints, captions, metadata. */
	public var textSecondary:Color;

	/** Text of disabled controls. */
	public var textDisabled:Color;

	/** Text drawn on the accent color, as on primary buttons. */
	public var textOnAccent:Color;

	/** The base background of panels. */
	public var surface:Color;

	/** Surfaces above the base, such as bars and popups. */
	public var surfaceRaised:Color;

	/** Surfaces set into the base, such as fields and tracks. */
	public var surfaceSunken:Color;

	/** A surface under the pointer. */
	public var surfaceHover:Color;

	/** Ordinary borders. */
	public var border:Color;

	/** Borders that must stand out; also the track of an unchecked toggle. */
	public var borderStrong:Color;

	/** Hairlines drawn over content, such as a split view's divider: the text color, faint. */
	public var separator:Color;

	/** The keyboard focus indicator. */
	public var focusRing:Color;

	/** Selected items in lists and trees. */
	public var selection:Color;

	/** The mark behind text a search found (`Text.MarkClass`). */
	public var textHighlight:Color;

	/** The mark behind code in running text (`Text.CodeClass`). */
	public var codeBackground:Color;

	/** Informational status. */
	public var info:Color;

	/** Soft tinted fill behind informational badges and status pills. */
	public var infoSurface:Color;

	/** Success status. */
	public var success:Color;

	/** Soft tinted fill behind success badges and status pills. */
	public var successSurface:Color;

	/** Warning status. */
	public var warning:Color;

	/** Soft tinted fill behind warning badges and status pills. */
	public var warningSurface:Color;

	/** Errors and destructive actions. */
	public var danger:Color;

	/** Soft tinted fill behind error and conflict badges. */
	public var dangerSurface:Color;

	/** Semantic X-axis (and width/red channel) indicator pip color for coordinate vectors. */
	public var axisX:Color;

	/** Semantic Y-axis (and height/green channel) indicator pip color for coordinate vectors. */
	public var axisY:Color;

	/** Semantic Z-axis (and depth/blue channel) indicator pip color for coordinate vectors. */
	public var axisZ:Color;

	/** The dimming behind modal overlays. */
	public var overlayBackdrop:Color;

	/** The fill of tooltips. */
	public var tooltipBackground:Color;

	/** The shadow under a select's popup. */
	public var selectionPopupShadow:Color;

	/**
	 * The size of a rem at text scale 1, in logical pixels: lengths in rems count it times the user's text size
	 * (`StyleEnvironment.textScale`). 16 by default.
	 */
	public var rootFontSize:Float = 16.0;

	/** The size of running text, which everything inherits unless a role or a rule says otherwise. */
	public var bodyFontSize:Length = Length.rem(1.0);

	/** The size of headings (`TextRole.Heading`). */
	public var headingFontSize:Length = Length.rem(1.5);

	/** The weight of headings (`TextRole.Heading`). */
	public var headingFontWeight:haxeon.ui.TextStyle.FontWeight = haxeon.ui.TextStyle.FontWeight.SemiBold;

	/** The weight of strong text in a paragraph (`Text.StrongClass`). */
	public var strongFontWeight:haxeon.ui.TextStyle.FontWeight = haxeon.ui.TextStyle.FontWeight.Bold;

	/** The size of control labels (`TextRole.Label`). */
	public var labelFontSize:Length = Length.rem(0.875);

	/** The size of captions, hints and metadata (`TextRole.Caption`). */
	public var captionFontSize:Length = Length.rem(0.75);

	/** Logical font size shared by ordinary tooltip content. */
	public var tooltipFontSize:Length = Length.rem(0.8125);

	/** The height of tab headers, in logical pixels. */
	public var tabHeaderHeight:Length = Length.rem(2.25);

	/** The font size of tab labels. */
	public var tabHeaderFontSize:Length = Length.rem(0.875);

	/** Corner radius of small surfaces: tooltips. */
	public var radiusSmall:Float = 3.0;

	/** Corner radius of buttons and select popups. */
	public var radiusMedium:Float = 6.0;

	/** Corner radius for large surfaces; the built-in rules do not use it. */
	public var radiusLarge:Float = 10.0;

	/** The small gap, in logical pixels. */
	public var spacingSmall:Length = Length.rem(0.25);

	/** The medium gap. */
	public var spacingMedium:Length = Length.rem(0.5);

	/** The large gap. */
	public var spacingLarge:Length = Length.rem(0.75);

	/** The height of a dropdown control: a select or a combo box. */
	public var controlHeight:Length = Length.rem(2.5);

	/** The width a dropdown control takes when its caller sets none. */
	public var controlWidth:Float = 240.0;

	/** The height of a choice row: a checkbox, a toggle or a radio button with its label; and of a slider. */
	public var choiceHeight:Length = Length.rem(2.0);

	/** The space around a choice row's indicator and label. */
	public var choicePadding:LengthInsets = LengthInsets.rem(Insets(0.25, 0.3125, 0.25, 0.3125));

	/** The gap between a choice's indicator and its label. */
	public var choiceLabelGap:Length = Length.rem(0.5625);

	/** The height of a text field with its icons: a search field. */
	public var fieldHeight:Length = Length.rem(2.375);

	/** The space inside a button, around its label. */
	public var buttonPadding:LengthInsets = LengthInsets.rem(Insets(0.75, 0.5, 0.75, 0.5));

	/** The space inside a text field, around its text and icons. */
	public var fieldPadding:LengthInsets = LengthInsets.rem(Insets(0.625, 0.4375, 0.625, 0.4375));

	/** The width a slider takes when its caller sets none. */
	public var sliderWidth:Float = 220.0;

	/** The width of a progress bar when its caller sets none. */
	public var progressWidth:Float = 200.0;

	/** The thickness of a progress bar when its caller sets none; its ends are rounded by half the thickness. */
	public var progressThickness:Float = 8.0;

	/** The size of a spinner. */
	public var spinnerSize:Length = Length.rem(1.5);

	/** The default dark palette. */
	public function new() {
		isDark = true;
		accent = Color.rgba(0.22, 0.48, 0.86, 1.0);
		accentHover = Color.rgba(0.21, 0.46, 0.84, 1.0);
		accentPressed = Color.rgba(0.13, 0.34, 0.67, 1.0);
		textPrimary = Color.rgba(0.96, 0.97, 0.99, 1.0);
		textSecondary = Color.rgba(0.69, 0.72, 0.77, 1.0);
		textDisabled = Color.rgba(0.53, 0.55, 0.59, 1.0);
		textOnAccent = textPrimary;
		surface = Color.rgba(0.13, 0.14, 0.17, 1.0);
		surfaceRaised = Color.rgba(0.075, 0.10, 0.16, 1.0);
		surfaceSunken = Color.rgba(0.13, 0.14, 0.17, 1.0);
		surfaceHover = Color.rgba(0.12, 0.18, 0.28, 1.0);
		border = Color.rgba(0.31, 0.35, 0.42, 1.0);
		borderStrong = Color.rgba(0.16, 0.18, 0.22, 1.0);
		separator = Color.rgba(textPrimary.red, textPrimary.green, textPrimary.blue, 0.14);
		focusRing = Color.rgba(0.27, 0.52, 0.91, 1.0);
		selection = Color.rgba(0.16, 0.29, 0.50, 1.0);
		textHighlight = Color.rgba(accent.red, accent.green, accent.blue, 0.20);
		codeBackground = Color.rgba(textPrimary.red, textPrimary.green, textPrimary.blue, 0.08);
		info = Color.rgba(0.45, 0.74, 0.97, 1.0);
		infoSurface = Color.rgba(0.26, 0.58, 0.96, 0.18);
		success = Color.rgba(0.36, 0.88, 0.56, 1.0);
		successSurface = Color.rgba(0.18, 0.74, 0.42, 0.20);
		warning = Color.rgba(0.98, 0.76, 0.24, 1.0);
		warningSurface = Color.rgba(0.96, 0.68, 0.14, 0.20);
		danger = Color.rgba(0.98, 0.52, 0.53, 1.0);
		dangerSurface = Color.rgba(0.84, 0.22, 0.22, 0.20);
		axisX = Color.rgba(0.94, 0.40, 0.40, 1.0);
		axisY = Color.rgba(0.26, 0.76, 0.46, 1.0);
		axisZ = Color.rgba(0.35, 0.64, 0.96, 1.0);
		overlayBackdrop = Color.rgba(0.0, 0.0, 0.0, 0.48);
		tooltipBackground = Color.rgba(0.08, 0.09, 0.11, 0.96);
		selectionPopupShadow = Color.rgba(0.0, 0.0, 0.0, 0.36);
	}

}
