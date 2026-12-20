package haxeon.ui;

/** An amount in a unit: logical pixels, or a multiple of the text's size (`Em`) or of the root size (`Rem`). */
struct Length implements Hashable {
	/** How many units. */
	public final amount:Float;

	/** The unit `amount` counts. */
	public final unit:LengthUnit;

	/** `amount` of `unit`. Throws when `amount` is not finite. */
	public function new(amount:Float, unit:LengthUnit) {
		if (!amount.isFinite()) throw Exception("Lengths require a finite amount");
		this.amount = amount;
		this.unit = unit;
	}

	/** `amount` logical pixels. */
	public static function px(amount:Float):Length return Length(amount, LengthUnit.Px);

	/** `amount` times the text's size. */
	public static function em(amount:Float):Length return Length(amount, LengthUnit.Em);

	/** `amount` times the root size. */
	public static function rem(amount:Float):Length return Length(amount, LengthUnit.Rem);

	/** The length in pixels, with `em` and `rem` the sizes of those units. */
	public function pixels(em:Float, rem:Float):Float
		return switch unit {
			case Px: amount;
			case Em: amount * em;
			case Rem: amount * rem;
		};
}
