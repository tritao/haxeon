package haxeon.ui;

/** What a length is measured in. */
enum LengthUnit implements Hashable {
	/** Logical pixels. */
	Px;

	/** The font size of the node it applies to; for a font size, its parent's. */
	Em;

	/** The root size: the theme's `rootFontSize` at the user's text size. */
	Rem;
}
