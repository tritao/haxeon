package haxeon.platform.system;

import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import nativekit.ffi.NativeKitWindow;
import nativekit.ffi.NativeKitWindowTypes.ColorScheme;
import nativekit.ffi.NativeKitWindowTypes.SystemAppearance;

/** How the user set up the platform's look: a dark color scheme, high contrast, and their text size. */
struct Appearance implements Equatable {
	/** Whether the platform uses a dark color scheme. */
	public final dark:Bool;

	/** Whether the platform's high-contrast mode is on. */
	public final highContrast:Bool;

	/** The user's text size as a multiple of the platform's default: 1 there, and where the platform reports none. */
	public final textScale:Float;

	/** An appearance with these settings; `current` reads the platform's. */
	public function new(dark:Bool, highContrast:Bool, textScale:Float) {
		this.dark = dark;
		this.highContrast = highContrast;
		this.textScale = textScale;
	}

	/**
	 * The platform's appearance now, or null where it reports none (no display, or a platform without the query).
	 * UI thread only.
	 */
	public static function current():Null<Appearance> {
		var native = SystemAppearance();
		native.struct_size = SystemAppearance.byteSize();
		if (NativeKitWindow.nk_system_get_appearance(native) != NativeResult.Ok) return null;
		var scale:Float = native.text_scale;
		return Appearance(native.color_scheme == ColorScheme.Dark, native.high_contrast != 0,
			scale > 0.0 && scale.isFinite() ? scale : 1.0);
	}
}
