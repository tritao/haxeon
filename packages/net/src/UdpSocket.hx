package haxeon.net;

import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import haxeon.platform.event.EventPump;
import haxeon.platform.interop.DisposalRegistration;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitIo;
import nativekit.ffi.NativeKitIoTypes.OwnedUdpHandle;
import nativekit.ffi.NativeKitTypes.EventKind;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import std.bytes.Bytes;

/**
 * A UDP socket: datagrams to and from any address. Each arrives whole or not at all, in any order. `onMessage` runs in
 * `EventPump.poll`, and is set on the thread that polls; `send` works from any thread. Using a disposed socket answers
 * `Err(Network(Closed))`.
 */
class UdpSocket implements Disposable {
	/** The address the socket is bound to, with the port the system chose for port 0. */
	public final address:NetAddress;

	final key:Int;
	final registration:DisposalRegistration;
	var messageHandler:Null<(Bytes, NetAddress) -> Void> = null;
	var drainHandler:Null<() -> Void> = null;
	var paused = false;
	var disposed = false;

	function new(final events:EventPump, final owned:OwnedUdpHandle, address:NetAddress) {
		this.address = address;
		key = owned.rawValue;
		registration = events.registerShutdown(dispose);
		IoRouter.attach(events, key, (kind, _) -> kind == EventKind.IoData ? drain : notifyDrain);
	}

	/** Opens a socket: on a free port of `127.0.0.1`, unless `options` say otherwise. */
	public static function open(events:EventPump, ?options:UdpOptions):Result<UdpSocket, NativeKitError> {
		IoRouter.requirePump(events, "UdpSocket.open");
		var created = NativeKitIo.nk_udp_open((options ?? UdpOptions()).nativeValue());
		return NativeKitStatus.made(created.status, "UdpSocket.open", NativeKit.nk_last_error(), () -> {
			var info = NativeKitIo.nk_udp_info_get(created.out_udp.borrow());
			NativeKitStatus.check(info.status, "UdpSocket.open", NativeKit.nk_last_error());
			UdpSocket(events, created.out_udp, NetAddress(info.out_info.get_local()));
		});
	}

	/** Gives each datagram and its sender to `handler`, starting with those that already arrived. */
	public function onMessage(escaping handler:(Bytes, NetAddress) -> Void):Void {
		messageHandler = handler;
		drain();
	}

	/** Registers `handler` to run when sending is possible again after it answered `Err(Busy)`. */
	public function onWriteDrain(escaping handler:() -> Void):Void
		drainHandler = handler;

	/** Stops giving datagrams to `onMessage`, until `resume`. The system drops those that fit in no buffer. */
	public function pause():Void
		paused = true;

	/** Goes on after `pause`, starting with what arrived meanwhile. */
	public function resume():Void {
		paused = false;
		drain();
	}

	/**
	 * Sends `bytes` as one datagram. `Err(Busy)` says that too many wait to be sent (see `onWriteDrain`), and
	 * `Err(TooLarge)` that no datagram is that large: 65507 bytes over IPv4. `Ok` does not say that it arrives.
	 */
	public function send(bytes:Bytes, to:NetAddress):Result<Void, NativeKitError>
		return StreamSocket.answer(NativeKitIo.nk_udp_send(owned.borrow(), to.nativeValue(), bytes), "UdpSocket.send");

	/** Sends `text` in UTF-8, as `send` does. */
	public function sendText(text:String, to:NetAddress):Result<Void, NativeKitError>
		return send(Bytes.ofString(text), to);

	/** Allows or forbids sending to broadcast addresses. */
	public function setBroadcast(enabled:Bool):Result<Void, NativeKitError>
		return StreamSocket.answer(NativeKitIo.nk_udp_set_broadcast(owned.borrow(), enabled), "UdpSocket.setBroadcast");

	/** Joins the multicast `group`, on the interface with the local address `on`, or the one the system chooses. */
	public function joinGroup(group:String, ?on:String):Result<Void, NativeKitError>
		return StreamSocket.answer(NativeKitIo.nk_udp_set_membership(owned.borrow(), group, on, true),
			"UdpSocket.joinGroup");

	/** Leaves the multicast `group` that `joinGroup` joined with the same arguments. */
	public function leaveGroup(group:String, ?on:String):Result<Void, NativeKitError>
		return StreamSocket.answer(NativeKitIo.nk_udp_set_membership(owned.borrow(), group, on, false),
			"UdpSocket.leaveGroup");

	/** How many routers a multicast datagram may cross (1 to 255), and whether this machine's own members receive it. */
	public function setMulticast(timeToLive:Int, loopback:Bool = true):Result<Void, NativeKitError>
		return StreamSocket.answer(NativeKitIo.nk_udp_set_multicast(owned.borrow(), timeToLive, loopback),
			"UdpSocket.setMulticast");

	/** How many datagrams the system refused after `send` took them, as when no route leads to their address. */
	public function sendFailures():Int64 {
		var info = NativeKitIo.nk_udp_info_get(owned.borrow());
		return info.status == NativeResult.Ok ? info.out_info.get_send_failures() : 0;
	}

	/** Closes the socket at once. No handler runs any more. Repeated calls are safe. */
	public function dispose():Void {
		if (disposed)
			return;
		disposed = true;
		messageHandler = null;
		drainHandler = null;
		IoRouter.detach(key);
		registration.detach();
		_ = owned.close();
	}

	/** Whether the socket was disposed. */
	public function isDisposed():Bool
		return disposed;

	function notifyDrain():Void
		if (drainHandler != null)
			drainHandler();

	function drain():Void {
		while (!paused) {
			final handler = messageHandler;
			if (handler == null)
				return;
			var received = NativeKitIo.nk_udp_receive(owned.borrow(), IoRouter.scratch, IoRouter.scratch.length);
			if (received.status != NativeResult.Ok)
				return;
			var bytes = IoRouter.scratch.sub(0, received.out_read.toInt());
			try handler(bytes, NetAddress(received.out_address)) catch (error:Exception) {
				// NativeKit announces nothing before the rest was read.
				events.post(drain);
				throw error;
			}
		}
	}
}
