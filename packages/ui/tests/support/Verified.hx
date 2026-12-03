import haxeon.ui.core.UiDiagnostics;

/**
 * The UI's checks against full rebuilds, for tests that do not count builds: every frame that does work is built again
 * from scratch and compared, and every retained layout solve is compared with a full one.
 */
class Verified {
	/** Diagnostics verifying every frame's retention and layout, for `UiContext.diagnose`. */
	public static function everyFrame():UiDiagnostics {
		var diagnostics = new UiDiagnostics();
		diagnostics.verifyLayout = true;
		diagnostics.verifyRetentionEvery = 1;
		return diagnostics;
	}
}
