#!/usr/bin/env bash
# Code the compiler generates calls `internal` declarations of the standard library, also in the sources of a manifest package,
# whose own code may not (E1031): ServiceDispatch.of and ofAsync, RpcConnection.serve and of, JsonSchema.of, Json.encode and Json.decode.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
haxeon=$root/scripts/haxeon
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-generated-visibility.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
export HAXEON_COMPILER_SERVER=0

mkdir -p "$work/commands/src/demo/commands" "$work/app/src/demo/app"
cat > "$work/haxeon.toml" <<'TOML'
version = 1

[workspace]
members = ["commands", "app"]
TOML
cat > "$work/commands/haxeon.toml" <<'TOML'
version = 1
sourceRoots = ["src"]

[package]
name = "demo-commands"
TOML
# The service, its structs and the call of ServiceDispatch.of in one package.
cat > "$work/commands/src/demo/commands/Rooms.hx" <<'HAXE'
package demo.commands;

import std.json.Json;
import std.rpc.ServiceDispatch;
import std.wire.JsonSchema;

@:wire struct Size {
	/** In metres. */
	public final width:Int;
	public final height:Int;
}

@:wire struct ResizeRoom {
	public final room:String;
	public final size:Size;
	public final note:Null<String>;
}

@:wire struct Room {
	public final name:String;
	public final area:Int;
}

interface Rooms {
	/** Resizes one room. */
	@:mutating
	function resize(request:ResizeRoom):Result<Room, String>;

	/**
	 * Adds a room.
	 * @param name what to call it
	 */
	function add(name:String, width:Int, height:Int = 2, ?owner:String):Room;

	function remove(name:String):Result<Void, String>;

	function clear():Void;

	@:readOnly function count():Int;
}

class House implements Rooms {
	final rooms:Map<String, Int> = ["hall" => 6];

	public function new() {}

	public function resize(request:ResizeRoom):Result<Room, String> {
		if (!rooms.exists(request.room))
			return Err('no room ${request.room}');
		final area = request.size.width * request.size.height;
		rooms.set(request.room, area);
		return Ok(Room(request.room, area));
	}

	public function add(name:String, width:Int, height:Int = 2, ?owner:String):Room {
		rooms.set(name, width * height);
		return Room(name, width * height);
	}

	public function remove(name:String):Result<Void, String> {
		if (!rooms.exists(name))
			return Err('no room $name');
		rooms.remove(name);
		return Ok();
	}

	public function clear():Void
		rooms.clear();

	public function count():Int
		return [for (name in rooms.keys()) name].length;
}

function methods():Array<ServiceMethodInfo>
	return ServiceDispatch.of<Rooms>(House());

/** `request` through JSON and back, and the schema of its type. */
function roundTrip(request:ResizeRoom):String {
	final decoded = Json.decode<ResizeRoom>(Json.encode(request)).unwrap();
	return '${decoded.room} ${decoded.size.width} ' + (JsonSchema.of<Size>().toString().contains("In metres.") ? "described" : "bare");
}
HAXE
cat > "$work/app/haxeon.toml" <<'TOML'
version = 1
entry = "demo.app.Main"
sourceRoots = ["src"]

[package]
name = "demo-app"

[dependencies]
demo-commands = { path = "../commands" }
TOML
# Another package: it dispatches the first one's service itself, and serves one of its own over a connection.
cat > "$work/app/src/demo/app/Main.hx" <<'HAXE'
package demo.app;

import demo.commands.Rooms;
import std.async.Future;
import std.json.Json;
import std.rpc.MemoryTransport;
import std.rpc.RpcConnection;
import std.rpc.ServiceDispatch;
import std.time.ManualTime;

@:wire struct Question {
	public final text:String;
}

@:wire struct Answer {
	public final text:String;
}

interface Oracle {
	function ask(question:Question):Answer;
	function ponder(question:Question):Future<Answer>;
}

class Echo implements Oracle {
	public function new() {}

	public function ask(question:Question):Answer
		return Answer('${question.text}!');

	public function ponder(question:Question):Future<Answer>
		return Future.resolved(Answer('${question.text}?'));
}

function invoke(methods:Array<ServiceMethodInfo>, name:String, input:String):String {
	for (method in methods)
		if (method.name == name)
			return switch method.invokeJson(Json.parse(input).unwrap()) {
				case Ok(value): value.toString();
				case Err(error): 'error: ${error.describe()}';
			}
	return "no method";
}

function main():Void {
	for (methods in [demo.commands.Rooms.methods(), ServiceDispatch.of<Rooms>(House())]) {
		println(invoke(methods, "resize", '{"room":"hall","size":{"width":3,"height":4}}'));
		println(invoke(methods, "add", '{"name":"den","width":3}'));
		println(invoke(methods, "add", '{"name":"den"}'));
		println(invoke(methods, "remove", '{"name":"attic"}'));
		println(invoke(methods, "count", '{}'));
		println(invoke(methods, "clear", '{}'));
	}
	println(demo.commands.Rooms.roundTrip(ResizeRoom("hall", Size(3, 4), null)));

	for (method in ServiceDispatch.ofAsync<Oracle>(Echo()))
		method.invokeJson(Json.parse('{"text":"well"}').unwrap()).onComplete(outcome -> println(switch outcome {
			case Success(Ok(value)): value.toString();
			case _: "failed";
		}));

	final time = ManualTime();
	final pair = MemoryTransport.pair(4096, 16);
	final server = RpcConnection(pair.server, time);
	final client = RpcConnection(pair.client, time);
	server.serve<Oracle>(Echo());
	final oracle = client.of<Oracle>();
	final asked = oracle.ask(Question("really"));
	final pondered = oracle.ponder(Question("really"));
	asked.onComplete(outcome -> println(outcome.match(Success(Ok(_))) ? "asked" : "failed"));
	pondered.onComplete(outcome -> println(outcome.match(Success(Ok(_))) ? "pondered" : "failed"));
	server.poll();
	client.poll();
}
HAXE

cd "$work/app"
"$haxeon" run --quiet > "$work/out.txt" 2> "$work/err.txt" || {
	echo "FAIL: generated code in a package did not build and run:" >&2
	cat "$work/err.txt" "$work/out.txt" >&2
	exit 1
}
dispatched='{"name":"hall","area":12}
{"name":"den","area":6}
error: Missing required argument "width"
error: no room attic
2
null'
diff -u <(printf '%s\n%s\nhall 3 described\n{"text":"well!"}\n{"text":"well?"}\nasked\npondered\n' "$dispatched" "$dispatched") "$work/out.txt"

# What the package writes itself still may not name them, next to a generated call or as one's argument.
expect_internal() {
	cat > "$work/app/src/demo/app/Main.hx" <<HAXE
package demo.app;

import demo.commands.Rooms;
import std.rpc.ServiceDispatch;

function main():Void {
	$1
}
HAXE
	if "$haxeon" check > "$work/out.txt" 2>&1 || ! grep -q "E1031" "$work/out.txt" || ! grep -q "$2" "$work/out.txt"; then
		echo "FAIL: $1 did not report E1031 with \"$2\":" >&2
		cat "$work/out.txt" >&2
		exit 1
	fi
}
expect_internal 'println(std.rpc.ServiceDispatch.join("a", "b"));' "std.rpc.ServiceDispatch.join"
expect_internal 'ServiceDispatch.of<Rooms>({ std.rpc.ServiceDispatch.join("a", "b"); House(); });' "std.rpc.ServiceDispatch.join"
expect_internal 'var run = async () -> { std.rpc.ServiceDispatch.join("a", "b"); };' "std.rpc.ServiceDispatch.join"
echo "PASS: generated code uses the standard library's internals in any package, whose own code still may not"
