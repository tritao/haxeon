typedef Position = {
	final x:Float;
	final y:Float;
}

enum Direction {
	East;
	South;
	West;
	North;
	Stopped;
}

enum Tile {
	Wall;
	Floor;
	Node;
}

enum RoundOutcome {
	Captured;
	Cleared;
}

enum RoundState {
	Playing;
	Finished(outcome:RoundOutcome);
}

enum CircuitEvent {
	NodeCollected;
	RoundFinished(outcome:RoundOutcome);
}

/** Owns the maze, steering, pursuit, and round rules. */
class Circuit {
	static final travelDirections = [East, South, West, North];
	// The neighbor search relies on a solid wall border around the 15×11 layout.
	static final layout = [
		"###############",
		"#P....#.......#",
		"#.##..#.###.#.#",
		"#....##.....#.#",
		"###......##...#",
		"#...###.....#.#",
		"#.#.....###...#",
		"#...##......#.#",
		"#.#....##.....#",
		"#...#.....##.D#",
		"###############"
	];

	public static inline final width = 15;
	public static inline final height = 11;
	public static inline final ticksPerSecond = 120;

	static inline final playerStepsPerTile = 17;
	static inline final droneStepsPerTile = 51;
	static inline final captureDistance = 0.6;
	static inline final captureDistanceSquared = captureDistance * captureDistance;

	/** The layout's tiles, row by row, as a round starts. */
	static final startTiles = [for (row in layout)
		for (x in 0...width)
		switch row.utf8Bytes().get(x) {
			case "#".code: Wall;
			case ".".code: Node;
			case _: Floor;
		}];
	static final playerStart = startOf("P");
	static final droneStart = startOf("D");
	static final nodeCount = countNodes();

	var player = new Actor(playerStart, width, playerStepsPerTile);
	var drone = new Actor(droneStart, width, droneStepsPerTile);
	public var remaining(default, null) = nodeCount;
	public var state(default, null) = Playing;

	var cells = startTiles.copy();
	var heading = Stopped;
	var queued = Stopped;

	public function new() {}

	public function reset():Void {
		player = new Actor(playerStart, width, playerStepsPerTile);
		drone = new Actor(droneStart, width, droneStepsPerTile);
		remaining = nodeCount;
		state = Playing;
		cells = startTiles.copy();
		heading = Stopped;
		queued = Stopped;
	}

	/** The tile `marker` stands on in the layout. */
	static function startOf(marker:String):Int {
		for (y in 0...height) {
			// The layout is ASCII, a byte a tile.
			var row = layout[y], at = row.find(marker);
			if (at != null)
				return y * width + row.slice(row.startIndex(), at).byteLength();
		}
		throw new Exception('The layout has no "$marker"');
	}

	static function countNodes():Int {
		var count = 0;
		for (tile in startTiles) {
			if (tile == Node)
				count++;
		}
		return count;
	}

	public function tile(index:Int):Tile return cells[index];

	public function steer(direction:Direction):Void queued = direction;

	static function neighbor(index:Int, direction:Direction):Int {
		return index + switch direction {
			case East: 1;
			case South: width;
			case West: -1;
			case North: -width;
			case Stopped: 0;
		};
	}

	public function playerPosition():Position return {x: player.x(), y: player.y()};
	public function dronePosition():Position return {x: drone.x(), y: drone.y()};

	/** Advances one simulation tick and emits transitions in gameplay order. */
	public function step(emit:(CircuitEvent) -> Void):Void {
		if (state != Playing || (queued == Stopped && heading == Stopped))
			return;

		if (player.atCenter()) {
			if (queued != Stopped && cells[neighbor(player.tile, queued)] != Wall) {
				heading = queued;
				queued = Stopped;
			}
			var next = neighbor(player.tile, heading);
			if (cells[next] != Wall)
				player.moveTo(next);
		}

		var pickedUpNode = player.advance() && cells[player.tile] == Node;
		if (pickedUpNode) {
			cells[player.tile] = Floor;
			remaining--;
		}

		if (drone.atCenter())
			drone.moveTo(pursue(player.target));
		drone.advance();

		var dx = player.x() - drone.x();
		var dy = player.y() - drone.y();
		if (dx * dx + dy * dy < captureDistanceSquared)
			finish(Captured, emit);
		else if (remaining == 0)
			finish(Cleared, emit);
		else if (pickedUpNode)
			emit(NodeCollected);
	}

	function finish(outcome:RoundOutcome, emit:(CircuitEvent) -> Void):Void {
		state = Finished(outcome);
		emit(RoundFinished(outcome));
	}

	function pursue(target:Int):Int {
		// Search from the player’s target tile back to the drone to find its next step.
		var visited = [for (_ in 0...cells.length) false];
		if (target == drone.tile)
			return drone.tile;
		var queue = [target];
		visited[target] = true;
		var head = 0;
		while (head < queue.length) {
			var current = queue[head++];
			for (direction in travelDirections) {
				var next = neighbor(current, direction);
				if (next == drone.tile)
					return current;
				if (!visited[next] && cells[next] != Wall) {
					visited[next] = true;
					queue.push(next);
				}
			}
		}
		return drone.tile;
	}
}

/** Moves one grid occupant between adjacent tile centers over a fixed number of ticks. */
private class Actor {
	public var tile(default, null):Int;
	public var target(default, null):Int;

	final rowWidth:Int;
	final stepsPerTile:Int;
	var progress = 0;

	public function new(tile:Int, rowWidth:Int, stepsPerTile:Int) {
		this.tile = tile;
		this.target = tile;
		this.rowWidth = rowWidth;
		this.stepsPerTile = stepsPerTile;
	}

	public function atCenter():Bool return tile == target;

	public function moveTo(next:Int):Void target = next;

	/** Returns true when this tick reaches a new tile center. */
	public function advance():Bool {
		if (atCenter())
			return false;
		progress++;
		if (progress < stepsPerTile)
			return false;
		tile = target;
		progress = 0;
		return true;
	}

	public function x():Float
		return interpolate(tile % rowWidth, target % rowWidth);

	public function y():Float
		return interpolate((tile / rowWidth).toInt(), (target / rowWidth).toInt());

	inline function interpolate(from:Int, to:Int):Float
		return from + (to - from) * progress / stepsPerTile;
}
