package haxeon.ui;

/** Insets whose four sides count one unit, as a `Length` does: a theme's padding that can follow the text. */
struct LengthInsets implements Hashable {
	/** The four amounts. */
	public final insets:Insets;

	/** The unit each side counts. */
	public final unit:LengthUnit;

	/** `insets`, each side counting `unit`. */
	public function new(insets:Insets, unit:LengthUnit) {
		this.insets = insets;
		this.unit = unit;
	}

	/** `insets` in logical pixels. */
	public static function px(insets:Insets):LengthInsets return LengthInsets(insets, LengthUnit.Px);

	/** `insets` in multiples of the text's size. */
	public static function em(insets:Insets):LengthInsets return LengthInsets(insets, LengthUnit.Em);

	/** `insets` in multiples of the root size. */
	public static function rem(insets:Insets):LengthInsets return LengthInsets(insets, LengthUnit.Rem);

	/** The insets in pixels, with `em` and `rem` the sizes of those units. */
	public function pixels(em:Float, rem:Float):Insets {
		var scale = switch unit {
			case Px: 1.0;
			case Em: em;
			case Rem: rem;
		};
		return scale == 1.0 ? insets : Insets(insets.left * scale, insets.top * scale, insets.right * scale,
			insets.bottom * scale);
	}
}
