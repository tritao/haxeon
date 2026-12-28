package haxeon.net;

import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import haxeon.platform.event.EventPump;
import haxeon.platform.interop.DisposalRegistration;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitIo;
import nativekit.ffi.NativeKitIoTypes.IoFamily;
import nativekit.ffi.NativeKitTypes.Event;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import std.async.Future;
import std.async.Promise;

/** Looks host names up without blocking. */
class Dns {
	/** The names being looked up, by request ID. */
	static final lookups:Map<String, Lookup> = [];

	/**
	 * The addresses of `host`, as the system finds them (its hosts file, DNS), with `port` for a socket to use. A name
	 * without any is `Err(Network(HostNotFound))`; an address is itself. The future settles in `EventPump.poll`. Cancelling
	 * it settles it, though the system's own lookup may go on for a while, which the runtime's shutdown waits for.
	 */
	public static function resolve(events:EventPump, host:String, port:Int = 0,
			family:AddressFamily = Any):Future<Result<Array<NetAddress>, NativeKitError>> {
		IoRouter.requirePump(events, "Dns.resolve");
		NetAddress.checkPort(port, "Dns.resolve");
		IoRouter.install(events);
		var started = NativeKitIo.nk_dns_resolve(host, switch family {
			case Any: IoFamily.None;
			case IPv4: IoFamily.Ipv4;
			case IPv6: IoFamily.Ipv6;
		});
		if (started.status != NativeResult.Ok) {
			return Future.resolved(Err(NativeKitStatus.error(started.status, "Dns.resolve",
				NativeKit.nk_last_error())));
		}
		final request = started.out_request;
		var promise = Promise<Result<Array<NetAddress>, NativeKitError>>();
		// One that is complete already has its event in the queue.
		promise.setControls(() -> _ = NativeKitIo.nk_dns_cancel(request));
		var registration = events.registerShutdown(() -> {
			lookups.remove('$request');
			promise.cancel();
		});
		lookups.set('$request', Lookup(promise, registration, port));
		return promise.future;
	}

	/**
	 * The addresses of `host` as text, looked up as `resolve` does through this thread's event pump (`EventPump.current`),
	 * for `await`. Throws where there is no pump.
	 */
	public static async function resolveAsync(host:String,
			family:AddressFamily = Any):Future<Result<Array<String>, NativeKitError>> {
		final found = await resolve(IoRouter.currentPump("Dns.resolveAsync"), host, 0, family);
		return switch found {
			case Ok(addresses): Ok([for (address in addresses) address.host()]);
			case Err(error): Err(error);
		};
	}

	/** Copies the addresses of a finished lookup, before the pump releases its event, and answers how to deliver them. */
	internal static function decode(event:Event):() -> Void {
		var key = '${event.get_request_id()}';
		var found = lookups.get(key);
		if (found == null)
			return IoRouter.settled;
		final lookup:Lookup = found;
		lookups.remove(key);
		lookup.registration.detach();
		var status = event.get_result();
		if (status == NativeResult.ErrorCancelled)
			return () -> lookup.promise.cancel();
		if (status != NativeResult.Ok) {
			var error = NativeKitStatus.reported(status, "");
			return () -> lookup.promise.resolve(Success(Err(error)));
		}
		var addresses:Array<NetAddress> = [];
		for (index in 0...event.get_data_count()) {
			var read = NativeKitIo.nk_dns_event_address(event, index);
			if (read.status != NativeResult.Ok)
				continue;
			var address = read.out_address;
			address.set_port(lookup.port);
			addresses.push(NetAddress(address));
		}
		return () -> lookup.promise.resolve(Success(Ok(addresses)));
	}
}

/** One name being looked up. */
private class Lookup {
	public function new(public final promise:Promise<Result<Array<NetAddress>, NativeKitError>>,
			public final registration:DisposalRegistration, public final port:Int) {}
}
