package haxeon.mcp;

import std.json.JsonValue;
import std.rpc.ServiceDispatch.DispatchError;
import std.rpc.ServiceDispatch.ProgressEvent;
import std.rpc.ServiceDispatch.ServiceMethodInfo;

/**
 * The commands a program offers by name, gathered from the tables `std.rpc.ServiceDispatch.of<Service>(handler)` makes.
 * Only a JSON boundary such as `McpProtocol` calls through it: code in the same process calls the handlers themselves,
 * with typed values.
 */
class CommandRegistry {
	final commands:Map<String, ServiceMethodInfo> = [];

	public function new() {}

	/** Adds a service's methods under their own names (`@:name("domain.verb")`). Throws, adding none, when a name is taken. */
	public function register(methods:Array<ServiceMethodInfo>):Void {
		for (method in methods) {
			if (commands.exists(method.name)) {
				throw new Exception('A command named "${method.name}" is already registered');
			}
		}
		for (method in methods) commands.set(method.name, method);
	}

	/** Every command, in the order they were registered. */
	public function list():Array<ServiceMethodInfo> return commands.valueArray();

	public function find(name:String):Null<ServiceMethodInfo> return commands.get(name);

	/**
	 * Calls a command with a JSON object of arguments. The `Err` is `InvalidArgs` for an unknown name or a bad argument,
	 * which calls nothing, and `HandlerError` for the command's own refusal. `listener` hears, during the call, what a
	 * command that takes a `ProgressReporter` reports.
	 */
	public function dispatchJson(name:String, args:JsonValue,
			escaping ?listener:(ProgressEvent) -> Void):Result<JsonValue, DispatchError> {
		final command = find(name);
		if (command == null) return Err(InvalidArgs('Unknown command "$name"'));
		return listener == null ? command.invokeJson(args) : command.invokeWithProgress(args, listener);
	}
}
