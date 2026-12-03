import haxeon.ui.MeshSurface;

/** The Graphics Lab's cube: six coloured faces, turned about two axes. */
class ShowcaseCube {
	static final FACE_COLORS = [0x34BEEEFF, 0xF2688FFF, 0x32D68FFF, 0xF7AB4CFF, 0x8F69F5FF, 0xE2E8F0FF];

	/** Each face's four corners, counter-clockwise from outside. */
	static final CORNERS = [
		[-1, -1, 1, 1, -1, 1, 1, 1, 1, -1, 1, 1],
		[1, -1, -1, -1, -1, -1, -1, 1, -1, 1, 1, -1],
		[1, -1, 1, 1, -1, -1, 1, 1, -1, 1, 1, 1],
		[-1, -1, -1, -1, -1, 1, -1, 1, 1, -1, 1, -1],
		[-1, 1, 1, 1, 1, 1, 1, 1, -1, -1, 1, -1],
		[-1, -1, -1, 1, -1, -1, 1, -1, 1, -1, -1, 1]
	];

	/** The camera's distance, leaving room for the cube's widest rotated extent on short viewports. */
	static inline final DISTANCE = 4.4;

	static inline final FIELD_OF_VIEW = 0.7853981633974483;

	public static function create():MeshSurface {
		var positions:Array<Float> = [], colors:Array<Int> = [], indices:Array<Int> = [];
		for (face in 0...6) {
			for (value in CORNERS[face])
				positions.push(value);
			for (_ in 0...4)
				colors.push(FACE_COLORS[face]);
			var first = face * 4;
			for (corner in [0, 1, 2, 0, 2, 3])
				indices.push(first + corner);
		}
		return MeshSurface.create(positions, colors, indices);
	}

	/** Turns the cube by `radians` about the x and y axes, as seen from in front of it. */
	public static function setRotation(surface:MeshSurface, radians:Float):Void {
		var cosine = Math.cos(radians), sine = Math.sin(radians);
		// Column-major translation * rotateY * rotateX.
		surface.setView([
			cosine, 0.0, -sine, 0.0,
			sine * sine, cosine, sine * cosine, 0.0,
			cosine * sine, -sine, cosine * cosine, 0.0,
			0.0, 0.0, -DISTANCE, 1.0
		], FIELD_OF_VIEW, 0.1, 20.0);
	}
}
