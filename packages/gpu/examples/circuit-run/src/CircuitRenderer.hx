import haxeon.gpu.Batch;
import haxeon.gpu.Buffer;
import haxeon.gpu.BufferDesc;
import haxeon.gpu.CommandBuffer;
import haxeon.gpu.Enums;
import haxeon.gpu.GpuError;
import haxeon.gpu.Pipeline;
import haxeon.gpu.Renderer;
import haxeon.platform.window.Surface;
import std.bytes.Bytes;

import Circuit.Position;
import shaders.Maze;

class CircuitRenderer {
	static inline final tileSize = 36;
	public static inline final width = Circuit.width * tileSize;
	public static inline final height = Circuit.height * tileSize;
	public static inline final surfaceHeight = height + CircuitHud.height;
	static inline final floatBytes = 4;
	static inline final wallInset = 1;
	static inline final wallHighlightInset = 4;
	static inline final wallHighlightHeight = 3;
	static inline final nodeSize = 6;
	static inline final actorInset = 7;
	static inline final actorCoreInset = 11;
	static inline final verticesPerRectangle = 6;
	static inline final backgroundRectangles = 1;
	static inline final maxRectanglesPerTile = 2;
	static inline final actorCount = 2;
	static inline final rectanglesPerActor = 3;

	final vertices = Bytes.alloc((backgroundRectangles + Circuit.width * Circuit.height * maxRectanglesPerTile
		+ actorCount * rectanglesPerActor) * verticesPerRectangle * Maze.Vertex.stride);
	var writeOffset = 0;
	var hudFraction = 0.0;

	final renderer:Renderer;
	final commands:CommandBuffer;
	final pipeline:Pipeline;
	final buffer:Buffer;

	/** The game's drawing on `surface`, or why the GPU cannot do it. */
	public static function create(surface:Surface):Result<CircuitRenderer, GpuError> {
		var renderer = try Renderer.create(surface);
		var shader = try Maze.create(renderer);
		var pipeline = try Pipeline.begin(renderer, shader, Maze.Vertex.layout).build();
		return Ok(new CircuitRenderer(renderer, pipeline));
	}

	function new(renderer:Renderer, pipeline:Pipeline) {
		this.renderer = renderer;
		this.pipeline = pipeline;
		commands = renderer.commandBuffer(64);
		var desc = new BufferDesc(vertices.length, BufferUsage.Vertex);
		desc.dynamicUpdate = true;
		buffer = Buffer.create(renderer, desc);
	}

	public function record(game:Circuit, player:Position, drone:Position, width:Int, height:Int):Batch {
		hudFraction = (CircuitHud.height * (width / CircuitRenderer.width) / height).min(1.0);
		prepareVertices(game, player, drone);
		commands.reset();
		commands.applyPipeline(pipeline);
		commands.applyVertexBuffer(0, buffer, 0);
		commands.draw(0, (writeOffset / Maze.Vertex.stride).toInt(), 1);
		return renderer.batch().windowPass(width, height).commands(commands).seal();
	}

	function prepareVertices(game:Circuit, player:Position, drone:Position):Void {
		writeOffset = 0;
		var background = switch game.state {
			case Playing: 0x10131e;
			case Finished(Captured): 0x381627;
			case Finished(Cleared): 0x153a32;
		};
		rect(0, 0, width, height, background);
		for (index in 0...(Circuit.width * Circuit.height)) {
			var x = (index % Circuit.width) * tileSize;
			var y = (index / Circuit.width).toInt() * tileSize;
			switch game.tile(index) {
				case Wall:
					insetTile(x, y, wallInset, 0x303b58);
					rect(x + wallHighlightInset, y + wallHighlightInset, tileSize - 2 * wallHighlightInset,
						wallHighlightHeight, 0x536988);
				case Node: tileMarker(x, y, nodeSize, nodeSize, 0x82a3be);
				case Floor:
			}
		}
		actor(player, 0x54edc2, 6, 6);
		actor(drone, 0xff6b90, 18, 4);

		buffer.update(0, vertices);
	}

	function actor(position:Position, color:Int, markerWidth:Int, markerHeight:Int):Void {
		var x = position.x * tileSize;
		var y = position.y * tileSize;
		insetTile(x, y, actorInset, color);
		insetTile(x, y, actorCoreInset, 0x10131e);
		tileMarker(x, y, markerWidth, markerHeight, color);
	}

	function insetTile(x:Float, y:Float, inset:Int, color:Int):Void {
		var size = tileSize - 2 * inset;
		rect(x + inset, y + inset, size, size, color);
	}

	function tileMarker(x:Float, y:Float, width:Int, height:Int, color:Int):Void
		rect(x + (tileSize - width) / 2, y + (tileSize - height) / 2, width, height, color);

	function rect(x:Float, y:Float, w:Int, h:Int, color:Int):Void {
		vertex(x, y, color);
		vertex(x, y + h, color);
		vertex(x + w, y, color);
		vertex(x + w, y, color);
		vertex(x, y + h, color);
		vertex(x + w, y + h, color);
	}

	function vertex(x:Float, y:Float, color:Int):Void {
		vertices.setFloat(writeOffset + Maze.Vertex.positionOffset, 2.0 * x / width - 1.0);
		vertices.setFloat(writeOffset + Maze.Vertex.positionOffset + floatBytes,
			1.0 - 2.0 * (hudFraction + y / height * (1.0 - hudFraction)));
		vertices.setFloat(writeOffset + Maze.Vertex.rgbOffset, ((color >> 16) & 255) / 255.0);
		vertices.setFloat(writeOffset + Maze.Vertex.rgbOffset + floatBytes, ((color >> 8) & 255) / 255.0);
		vertices.setFloat(writeOffset + Maze.Vertex.rgbOffset + 2 * floatBytes, (color & 255) / 255.0);
		writeOffset += Maze.Vertex.stride;
	}
}
