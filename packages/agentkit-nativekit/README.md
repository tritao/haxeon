# Haxeon AgentKit transport for NativeKit

`haxeon-agentkit` runs an agent without knowing the platform it is on, and leaves the network to its host as an `HttpTransport`.
`haxeon-agentkit-nativekit` is that transport on NativeKit's HTTP client: `NativeKitHttpTransport` posts a request and streams the
response to the agent as it arrives.

```haxe
import haxeon.agent.AnthropicProvider;
import haxeon.agent.nativekit.NativeKitHttpTransport;
import haxeon.platform.event.EventPump;

/** A model provider whose requests go on while `events` is polled. */
function provider(events:EventPump, apiKey:String):AnthropicProvider
	return AnthropicProvider(NativeKitHttpTransport(events), apiKey);
```

- Progress comes from the event pump the program already polls (`runtime.events`); the transport blocks nothing and owns no
  thread.
- Plain `http://` URLs are refused unless `allowHttp` is true, which tests and local gateways need.
- `postStream` answers a `Cancelable`. A request that cannot start fails through its sink, at a later poll, like one that breaks.
- `dispose` cancels the open requests; a request made after it fails through its sink.

It needs only NativeKit's `io` feature, so an agent without windows links no desktop library. [AgentKit](../agentkit/README.md)
describes the agent itself.

## Tests

`tests/` checks that the transport compiles and links:

```sh
scripts/haxeon run --project packages/agentkit-nativekit/tests/haxeon.toml
```
