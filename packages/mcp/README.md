# Haxeon MCP package

`haxeon-mcp` serves a program's commands as tools of the Model Context Protocol. It is the protocol alone, with no transport and
no native code: one JSON-RPC message in, at most one answer out. It is not published to the registry; a checkout uses it by path.

Commands are the methods of ordinary interfaces. `std.rpc.ServiceDispatch` reads their names, documentation and JSON schemas, a
`CommandRegistry` gathers them, and `McpProtocol` offers each as a tool:

```haxe
import haxeon.mcp.CommandError;
import haxeon.mcp.CommandRegistry;
import haxeon.mcp.McpProtocol;
import std.rpc.ServiceDispatch;

@:wire struct AddRequest {
	public final a:Int;
	public final b:Int;
}

interface MathService {
	/** Adds two integers. */
	@:name("math.add") @:readOnly function add(request:AddRequest):Result<Int, CommandError>;
}

class MathHandler implements MathService {
	public function new() {}

	public function add(request:AddRequest):Result<Int, CommandError>
		return Ok(request.a + request.b);
}

function main():Void {
	final registry = CommandRegistry();
	registry.register(ServiceDispatch.of<MathService>(MathHandler()));
	final server = McpProtocol(registry, "1.0.0", "calculator");
	println(server.handle('{"jsonrpc":"2.0","id":1,"method":"tools/list"}') ?? "");
}
```

- `McpProtocol.handle(message, notify)` answers a message's JSON, or null for a notification. When a `tools/call` has a progress
  token, `notify` is given a `notifications/progress` message for each step the command reports to its `ProgressReporter`.
- A command refuses with a `CommandError` (`code`, `message`, `details`). Unknown tools and arguments that do not fit the schema
  are answered as errors without calling the command.
- `CommandRegistry.dispatchJson` calls a command by name from any other JSON boundary.

## Tests

```sh
scripts/haxeon test --project packages/mcp
```
