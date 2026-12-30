package std.net;

#if wasm
#error "std.net is not available on Wasm: a Wasm module has no sockets until its host offers them"
#end
import runtime.NativeHandle;
import std.bytes.Bytes;
import std.io.IoError;
import std.time.Duration;

// The runtime's sockets (native/runtime/net.c). An address crosses as ADDRESS bytes: the family (4 or 6) and the port as
// 32-bit integers, then the 16 address bytes. A failure is recorded on its thread and read back as a NetError or an IoError.

/** A socket the runtime holds open. */
internal typedef SocketHandle = runtime.NativeHandle<"hx_net_socket">;

/** The size of an address as it crosses to the runtime. */
internal inline final ADDRESS = 24;

@:hlNative("haxeon_runtime", "__net_parse_address")
internal extern function parseAddress(text:String, out:Bytes):Bool;

@:hlNative("haxeon_runtime", "__net_format_address")
internal extern function formatAddress(address:Bytes):String;

@:hlNative("haxeon_runtime", "__net_resolve")
internal extern function resolve(name:String):Null<Bytes>;

@:hlNative("haxeon_runtime", "__net_connect")
internal extern function connect(address:Bytes, milliseconds:Int):Null<SocketHandle>;

@:hlNative("haxeon_runtime", "__net_bind")
internal extern function bind(address:Bytes, stream:Bool, backlog:Int):Null<SocketHandle>;

@:hlNative("haxeon_runtime", "__net_accept")
internal extern function accept(listener:SocketHandle):Null<SocketHandle>;

@:hlNative("haxeon_runtime", "__net_receive")
internal extern function receive(socket:SocketHandle, buffer:Bytes, offset:Int, length:Int):Int;

@:hlNative("haxeon_runtime", "__net_send")
internal extern function send(socket:SocketHandle, buffer:Bytes, offset:Int, length:Int):Bool;

@:hlNative("haxeon_runtime", "__net_send_to")
internal extern function sendTo(socket:SocketHandle, buffer:Bytes, offset:Int, length:Int, address:Bytes):Bool;

@:hlNative("haxeon_runtime", "__net_receive_from")
internal extern function receiveFrom(socket:SocketHandle, buffer:Bytes, offset:Int, length:Int, from:Bytes):Int;

@:hlNative("haxeon_runtime", "__net_connect_datagrams")
internal extern function connectDatagrams(socket:SocketHandle, address:Bytes):Bool;

@:hlNative("haxeon_runtime", "__net_set_timeout")
internal extern function setTimeout(socket:SocketHandle, receive:Bool, milliseconds:Int):Bool;

@:hlNative("haxeon_runtime", "__net_shutdown")
internal extern function shutdown(socket:SocketHandle, how:Int):Bool;

@:hlNative("haxeon_runtime", "__net_address")
internal extern function address(socket:SocketHandle, peer:Bool, out:Bytes):Bool;

@:hlNative("haxeon_runtime", "__net_close")
internal extern function close(socket:SocketHandle):Bool;

// A socket opened before it is bound or connected, as Haxe's sys.net.Socket has it, and what that API adds.
@:hlNative("haxeon_runtime", "__net_open")
internal extern function open(family:Int, stream:Bool):Null<SocketHandle>;

@:hlNative("haxeon_runtime", "__net_connect_socket")
internal extern function connectSocket(socket:SocketHandle, address:Bytes, milliseconds:Int):Bool;

@:hlNative("haxeon_runtime", "__net_bind_socket")
internal extern function bindSocket(socket:SocketHandle, address:Bytes, stream:Bool):Bool;

@:hlNative("haxeon_runtime", "__net_listen")
internal extern function listen(socket:SocketHandle, backlog:Int):Bool;

@:hlNative("haxeon_runtime", "__net_set_blocking")
internal extern function setBlocking(socket:SocketHandle, blocking:Bool):Bool;

@:hlNative("haxeon_runtime", "__net_set_no_delay")
internal extern function setNoDelay(socket:SocketHandle, on:Bool):Bool;

/**
 * Keeps in each array the sockets that are ready, ready ones first and then a null; false when the wait failed. A null list is
 * not polled.
 */
@:hlNative("haxeon_runtime", "__net_poll")
internal extern function poll(read:Null<Array<Null<SocketHandle>>>, write:Null<Array<Null<SocketHandle>>>,
		others:Null<Array<Null<SocketHandle>>>, milliseconds:Int):Bool;

@:hlNative("haxeon_runtime", "__net_reverse")
internal extern function reverse(address:Bytes):Null<String>;

@:hlNative("haxeon_runtime", "__net_host_name")
internal extern function hostName():Null<String>;

@:hlNative("haxeon_runtime", "__net_error")
internal extern function nativeError():Int;

@:hlNative("haxeon_runtime", "__net_error_code")
internal extern function nativeErrorCode():Int;

@:hlNative("haxeon_runtime", "__net_error_message")
internal extern function nativeErrorMessage():String;

@:hlNative("haxeon_runtime", "__net_stream_error")
internal extern function nativeStreamError():Int;

/**
 * Waits up to `timeoutSeconds` (negative: without limit) until `socket` can be read without waiting. `polled` is the
 * socket's own one-element array, so that polling in a loop allocates nothing for it.
 */
internal function waitReadable(polled:Array<Null<SocketHandle>>, socket:SocketHandle,
		timeoutSeconds:Float):Result<Bool, IoError> {
	polled[0] = socket;
	if (!poll(polled, null, null, milliseconds(timeoutSeconds)))
		return Err(lastStreamError());
	return Ok(polled[0] != null);
}

/** Why the last opening on this thread failed. */
internal function lastError():NetError
	return switch nativeError() {
		case 0: NotFound;
		case 1: ConnectionRefused;
		case 2: Unreachable;
		case 3: AddressInUse;
		case 4: AddressNotAvailable;
		case 5: PermissionDenied;
		case 6: TimedOut;
		case 7: Unsupported;
		case _: Io(nativeErrorCode(), nativeErrorMessage());
	}

/** Why the last read or write of an open socket on this thread failed, as every stream fails. */
internal function lastStreamError():IoError
	return switch nativeStreamError() {
		case 0: Closed;
		case 1: IoError.TimedOut;
		case 2: IoError.Unsupported;
		case _: IoError.Io(nativeErrorCode(), nativeErrorMessage());
	}

/** Seconds as the natives take them: negative waits without limit. */
internal function milliseconds(seconds:Float):Int
	return Duration.fromTimeoutSeconds(seconds).toNativeMillis();

/** Validates `offset`/`length` (with `-1` meaning to the end of `buffer`) and returns the byte count. */
internal function checkRangeCount(buffer:Bytes, offset:Int, length:Int):Int {
	if (buffer == null)
		throw Exception("the range is outside the buffer");
	var count = length == -1 ? buffer.length - offset : length;
	if (offset < 0 || count < 0 || offset > buffer.length - count)
		throw Exception("the range is outside the buffer");
	return count;
}

/** Throws unless the range is inside `buffer`: a misuse. */
internal function checkRange(buffer:Bytes, offset:Int, length:Int):Void
	if (buffer == null || offset < 0 || length < 0 || offset > buffer.length - length)
		throw Exception("the range is outside the buffer");
