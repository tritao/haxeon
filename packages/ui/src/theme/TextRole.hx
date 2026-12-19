package haxeon.ui.theme;


/**
 * Semantic typography roles. Each but `Body` is a style class of text (`Text.HeadingClass` and its kin) that the
 * theme's rules give a size, wrapping or color over its tokens; what a role does not set, text inherits.
 */
enum TextRole implements Hashable {
	/** Running text. */
	Body;

	/** Titles. */
	Heading;

	/** Short labels for controls; does not wrap. */
	Label;

	/** Small secondary text, such as hints and metadata. */
	Caption;

	/** Button labels; does not wrap. */
	Button;
}
