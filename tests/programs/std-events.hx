import std.events.Connection;
import std.events.Event;
import std.events.EventEmitter;
#if hl
import std.memory.Collector;
#end

struct ResizePayload {
	public final width:Int;
	public final height:Int;

	public function new(width:Int, height:Int) {
		this.width = width;
		this.height = height;
	}
}

function main():Int {
	var emitter = new EventEmitter<Int>();
	var event:Event<Int> = emitter.event;
	if (event.hasListeners() || event.listenerCount() != 0)
		return 1;

	// Same closure connected twice: disconnecting one leaves the other active (no closure equality).
	var sum = 0;
	var add = (value:Int) -> sum += value;
	var first = event.connect(add);
	var second = event.connect(add);
	if (!event.hasListeners() || event.listenerCount() != 2 || !first.isConnected() || !second.isConnected())
		return 2;
	emitter.emit(5);
	if (sum != 10)
		return 3;
	first.disconnect();
	first.disconnect(); // idempotent
	if (first.isConnected() || !second.isConnected() || event.listenerCount() != 1)
		return 4;
	emitter.emit(7);
	if (sum != 17)
		return 5;
	second.dispose();
	if (event.hasListeners() || event.listenerCount() != 0)
		return 6;

	// connectOnce fires once and disconnects before handler runs.
	var onceHits = 0;
	var onceConn:Null<Connection> = null;
	onceConn = event.connectOnce(value -> {
		var conn = onceConn;
		if (conn != null && !conn.isConnected())
			onceHits += value;
	});
	emitter.emit(3);
	emitter.emit(9);
	if (onceHits != 3 || onceConn.isConnected() || event.hasListeners())
		return 7;

	// Re-entrant disconnect and connect during emit: disconnected-before-turn is skipped, newly-connected waits for next emit.
	var log:Array<Int> = [];
	var c1:Null<Connection> = null;
	var c2:Null<Connection> = null;
	var c3:Null<Connection> = null;
	c1 = event.connect(v -> {
		log.push(v * 10 + 1);
		var secondConn = c2;
		if (secondConn != null)
			secondConn.disconnect();
		c3 = event.connect(v2 -> log.push(v2 * 10 + 3));
	});
	c2 = event.connect(v -> log.push(v * 10 + 2));
	emitter.emit(1);
	// c1 ran, disconnected c2 before its turn, connected c3 for next emit.
	if (log.length != 1 || log[0] != 11)
		return 8;
	if (c1 != null)
		c1.disconnect();
	emitter.emit(2);
	if (log.length != 2 || log[1] != 23)
		return 9;
	emitter.clear();
	if (event.hasListeners() || (c3 != null && c3.isConnected()))
		return 10;

	// Struct payload + zero allocations during emit on HashLink.
	var resizeEmitter = new EventEmitter<ResizePayload>();
	var lastArea = 0;
	var rConn = resizeEmitter.event.connect(p -> lastArea = p.width * p.height);
	resizeEmitter.emit(new ResizePayload(10, 20));
	if (lastArea != 200)
		return 11;
	#if hl
	var before = Collector.allocations();
	#end
	for (i in 1...17)
		resizeEmitter.emit(new ResizePayload(i, i + 1));
	#if hl
	if (Collector.allocations() != before)
		return 12;
	#end
	rConn.disconnect();
	if (lastArea != 272)
		return 13;

	return 42;
}
