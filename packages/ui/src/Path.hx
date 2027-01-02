package haxeon.ui;

/** Re-exported from `haxeon.canvas.Path`. */
typedef Path = haxeon.canvas.Path;

/** Re-exported from `haxeon.canvas.Path.PathBuilder`. */
typedef PathBuilder = haxeon.canvas.Path.PathBuilder;

/**
 * Reused `PathBuilder` for synchronous leaf path creation inside `haxeon.ui`.
 * Native `nkcanvas_path_create` copies the element array synchronously, so callers build and finish
 * without allocating a fresh `PathBuilder` or `nkcanvas_path_element` array on every paint.
 */
internal class PathScratch {
	static final builder = PathBuilder();

	/** Clears and returns the shared scratch builder for one synchronous path build. */
	public static inline function begin():PathBuilder
		return builder.clear();

	/** Builds the current path and clears the scratch element list immediately. */
	public static inline function finish():Path {
		defer builder.clear();
		return builder.build();
	}
}
