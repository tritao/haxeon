import haxeon.platform.BindingError;
import haxeon.platform.app.Runtime;
import haxeon.platform.event.PlatformEvent;
import haxeon.platform.interop.TransportInterop;
import nativekit.ffi.NativeKitTypes;
import std.bytes.Bytes;
import std.test.Expect;
import std.time.Instant;

/**
 * A loopback TCP link through `TransportInterop`: the accept and connect events arrive through the event pump, bytes
 * travel both ways, the send queue reports its capacity, and closing ends the link. Apps such as Materia build their
 * device links on this façade, so it is exercised here rather than only by its consumers.
 */
@:test function transportLoopback():Void {
  final port = 36311;
  var runtime = Runtime.start();
  var listener = TransportInterop.listen(port);
  var accepted:Null<TransportHandle> = null;
  var client = TransportInterop.connect("127.0.0.1", port);
  var connected = false;
  var subscription = runtime.events.listen((event:PlatformEvent) -> switch event {
    case Raw(kind, source, _, _, _, _, data):
      if (kind == EventKind.TransportAccepted && source.rawValue == listener.borrow().rawValue)
        accepted = new TransportHandle(data.getInt32(4));
      else if (kind == EventKind.TransportConnected && source.rawValue == client.borrow().rawValue)
        connected = true;
    case _:
  });
  function waitFor(done:Void->Bool):Bool {
    var started = Instant.now();
    while (!done() && started.elapsed() < 2.0) {
      runtime.events.poll();
      runtime.events.wait(0.001);
    }
    return done();
  }
  Expect.that(waitFor(() -> accepted != null && connected), "the listener accepts and the client connects");
  var acceptedHandle = accepted;
  if (acceptedHandle == null) return;
  final server:TransportHandle = acceptedHandle;

  Expect.equal(TransportInterop.receive(client.borrow()).length, 0);
  TransportInterop.send(client.borrow(), Bytes.ofString("ping"));
  var request = "";
  waitFor(() -> {
    request += TransportInterop.receive(server, 64).toString();
    request.length >= 4;
  });
  Expect.equal(request, "ping");
  Expect.equal(TransportInterop.sendStatus(server, Bytes.ofString("pong")), Result.Ok);
  var reply = "";
  waitFor(() -> {
    reply += TransportInterop.receive(client.borrow()).toString();
    reply.length >= 4;
  });
  Expect.equal(reply, "pong");
  Expect.that(TransportInterop.sendQueue(server).capacity.toInt() > 0, "the send queue reports its capacity");

  var refused = false;
  try TransportInterop.receive(client.borrow(), 0) catch (_:BindingError) refused = true;
  Expect.that(refused, "a receive needs a positive capacity");

  TransportInterop.close(server);
  subscription.dispose();
  client.close();
  listener.close();
  runtime.dispose();
}
