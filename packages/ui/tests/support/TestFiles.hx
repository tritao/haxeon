/**
 * Files the tests read, by paths from the tests project's directory, where `haxeon test` runs them: the package's own font,
 * and fonts and an image of the libraries it vendors.
 */
class TestFiles {
	/** The text font the package ships. */
	public static inline final TEXT_FONT = "../assets/fonts/IBMPlexSans-Regular.ttf";

	/** The bold and italic faces of the text font's family. */
	public static inline final BOLD_FONT =
		"../../../vendor/nativekit/modules/canvas/vendor/skribidi/example/data/IBMPlexSans-Bold.ttf";
	public static inline final ITALIC_FONT =
		"../../../vendor/nativekit/modules/canvas/vendor/skribidi/example/data/IBMPlexSans-Italic.ttf";

	/** A monochrome emoji font, for text that mixes scripts and emoji. */
	public static inline final EMOJI_FONT =
		"../../../vendor/nativekit/modules/canvas/vendor/skribidi/example/data/NotoEmoji-Regular.ttf";

	/** A 22 by 22 pixel PNG image. */
	public static inline final IMAGE = "../../../vendor/nativekit/vendor/sokol/assets/logo_s_small.png";
}
