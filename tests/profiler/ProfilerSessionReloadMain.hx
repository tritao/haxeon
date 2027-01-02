import profiler.DiagnosticsClient;
import profiler.DiagnosticsCodec.DiagnosticsFrames;
import profiler.ProfilerSession;
import std.Int64;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.net.IpAddress;
import std.net.SocketAddress;
import std.net.TcpListener;
import std.net.TcpStream;
import std.thread.Thread;

/**
 * Verifies that `ProfilerSession` resolves samples whose frames arrive from the sampler thread ahead of
 * `EVENT_MODULE_REVISION`, `EVENT_MODULE_LOADED`, and `PUSH_METADATA` across a live reload, while still
 * reporting genuinely unresolvable frames when the session pauses or ends.
 */
class ProfilerSessionReloadMain {
	static inline final SERVICE_PROFILER = 2;
	static inline final PROFILE_START = 16;
	static inline final PROFILE_STOP = 17;
	static inline final FLAG_RESPONSE = 1;
	static inline final FLAG_PUSH = 4;

	static function require(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function main():Void {
		var listener = TcpListener.bind(new SocketAddress(IpAddress.loopback(), 0)).unwrap();
		var port = listener.localAddress().unwrap().port;
		var server = Thread.spawn("profiler.reload.mock", () -> serve(listener));
		var client = new DiagnosticsClient("127.0.0.1", port, 5.0);
		var session = new ProfilerSession(client);
		try {
			session.start(250);
			var deadline = std.time.Clock.unixTime() + 5.0;
			while (session.samples < 4 && std.time.Clock.unixTime() < deadline)
				session.poll(1024 * 1024, 0.05);
			// Drain the trailing unknown-address frame so it sits in pending before pause().
			session.poll(1024 * 1024, 0.05);

			require(session.metadataChanges.length == 1,
				'expected 1 metadata change, got ${session.metadataChanges.length}');
			var change = session.metadataChanges[0];
			require(change.moduleId == "1" && change.oldRevision == 1 && change.newRevision == 2,
				'unexpected metadata change ${change.moduleId}:${change.oldRevision}->${change.newRevision}');
			require(session.samples == 4, 'expected 4 resolved samples before pause, got ${session.samples}');
			require(session.unresolvedFrames == 0,
				'samples racing ahead of reload metadata produced ${session.unresolvedFrames} unresolved frames');

			var byKey = new Map<String, Int>();
			for (agg in session.functionAggregates())
				byKey.set(agg.key, agg.selfSamples);
			require(byKey.get("1:2:10") == 3, 'expected 3 rev-2 samples for 1:2:10, got ${byKey.get("1:2:10")}');
			require(byKey.get("2:1:20") == 1, 'expected 1 sample for loaded module 2:1:20, got ${byKey.get("2:1:20")}');

			session.pause();
			require(session.samples == 5, 'expected 5 total samples after pause, got ${session.samples}');
			require(session.unresolvedFrames == 1,
				'expected 1 genuinely unknown frame to flush on pause, got ${session.unresolvedFrames}');
		} catch (error:Exception) {
			session.close();
			listener.dispose();
			server.join();
			throw error;
		}
		session.close();
		listener.dispose();
		server.join();
		println("PASS: profiler session resolves out-of-order live-reload samples without hiding unknown frames");
	}

	static function serve(listener:TcpListener):Void {
		var stream = listener.accept().unwrap();
		try {
			// HLDI v2 greeting: "HLDI", version=2, caps=3, runtimeVersion=0x020000, pid=4242
			var hello = new BytesBuffer();
			hello.addString("HLDI");
			addU16(hello, 2);
			addU16(hello, 3);
			addU32(hello, 0x020000);
			addU32(hello, 4242);
			writeAll(stream, hello.getBytes());

			var startReq = readRequest(stream);
			require(startReq.type == PROFILE_START, 'expected PROFILE_START, got ${startReq.type}');
			sendFrame(stream, PROFILE_START, FLAG_RESPONSE, startReq.id, statusPayload(true));
			sendFrame(stream, DiagnosticsFrames.PUSH_SESSION, FLAG_PUSH, 0, sessionPayload());
			sendFrame(stream, DiagnosticsFrames.PUSH_METADATA, FLAG_PUSH, 0, metadataV1());
			sendFrame(stream, DiagnosticsFrames.PUSH_CLOCK, FLAG_PUSH, 0, clockPayload());

			// 1. Sampler thread (tid=2) drained BEFORE main thread (tid=1): 2 samples in rev-2 code (0x2010).
			var preEventRecords = new BytesBuffer();
			addSampleRecord(preEventRecords, 1000, 1, [Int64.make(0, 0x2010)]);
			addSampleRecord(preEventRecords, 2000, 1, [Int64.make(0, 0x2014)]);
			sendFrame(stream, DiagnosticsFrames.PUSH_DATA, FLAG_PUSH, 0, dataPayload(2, preEventRecords.getBytes()));

			// 2. Main thread (tid=1) emits EVENT_MODULE_REVISION (module 1 -> rev 2).
			var revPayload = new BytesBuffer();
			addU64(revPayload, Int64.ofInt(1));
			addU32(revPayload, 2);
			var revRecords = new BytesBuffer();
			addEventRecord(revRecords, 2500, ProfilerSession.EVENT_MODULE_REVISION, revPayload.getBytes());
			sendFrame(stream, DiagnosticsFrames.PUSH_DATA, FLAG_PUSH, 0, dataPayload(1, revRecords.getBytes()));

			// 3. Another rev-2 sample arrives between EVENT_MODULE_REVISION and PUSH_METADATA.
			var midRecords = new BytesBuffer();
			addSampleRecord(midRecords, 3000, 1, [Int64.make(0, 0x2020)]);
			sendFrame(stream, DiagnosticsFrames.PUSH_DATA, FLAG_PUSH, 0, dataPayload(2, midRecords.getBytes()));

			// 4. Runtime pushes metadata containing rev 1 + rev 2.
			sendFrame(stream, DiagnosticsFrames.PUSH_METADATA, FLAG_PUSH, 0, metadataV2());

			// 5. Dynamically loaded module 2: EVENT_MODULE_LOADED followed by sample before PUSH_METADATA.
			var loadedPayload = new BytesBuffer();
			addU64(loadedPayload, Int64.ofInt(2));
			var loadRecords = new BytesBuffer();
			addEventRecord(loadRecords, 4000, ProfilerSession.EVENT_MODULE_LOADED, loadedPayload.getBytes());
			addSampleRecord(loadRecords, 4500, 1, [Int64.make(0, 0x3010)]);
			sendFrame(stream, DiagnosticsFrames.PUSH_DATA, FLAG_PUSH, 0, dataPayload(1, loadRecords.getBytes()));
			sendFrame(stream, DiagnosticsFrames.PUSH_METADATA, FLAG_PUSH, 0, metadataV2WithModule2());

			// 6. A genuinely unknown frame that no metadata ever defines.
			var unknownRecords = new BytesBuffer();
			addSampleRecord(unknownRecords, 5000, 1, [Int64.make(0, 0x7EAD0010)]);
			sendFrame(stream, DiagnosticsFrames.PUSH_DATA, FLAG_PUSH, 0, dataPayload(2, unknownRecords.getBytes()));

			var stopReq = readRequest(stream);
			require(stopReq.type == PROFILE_STOP, 'expected PROFILE_STOP, got ${stopReq.type}');
			sendFrame(stream, DiagnosticsFrames.PUSH_END, FLAG_PUSH, 0, Bytes.alloc(16));
			sendFrame(stream, PROFILE_STOP, FLAG_RESPONSE, stopReq.id, statusPayload(false));
			// Keep the connection open like the real HLDI server until the client closes it.
			try
				_ = readExact(stream, 1)
			catch (_:Exception) {}
		} catch (_:Exception) {}
		_ = stream.close();
	}

	static function readRequest(stream:TcpStream):{type:Int, id:Int} {
		var header = readExact(stream, 16);
		var type = header.get(1);
		var id = header.getInt32(4);
		var length = header.getInt32(8);
		if (length > 0)
			_ = readExact(stream, length);
		return {type: type, id: id};
	}

	static function readExact(stream:TcpStream, length:Int):Bytes {
		var out = Bytes.alloc(length), pos = 0;
		while (pos < length) {
			var n = stream.read(out, pos, length - pos).unwrap();
			if (n <= 0)
				throw "unexpected EOF";
			pos += n;
		}
		return out;
	}

	static function writeAll(stream:TcpStream, bytes:Bytes):Void
		stream.write(bytes).unwrap();

	static function sendFrame(stream:TcpStream, type:Int, flags:Int, requestId:Int, payload:Bytes):Void {
		var header = new BytesBuffer();
		header.addByte(SERVICE_PROFILER);
		header.addByte(type);
		addU16(header, flags);
		addU32(header, requestId);
		addU32(header, payload.length);
		addU32(header, 0);
		writeAll(stream, header.getBytes());
		if (payload.length > 0)
			writeAll(stream, payload);
	}

	static function statusPayload(active:Bool):Bytes {
		var out = new BytesBuffer();
		addU32(out, active ? 1 : 0);
		addU32(out, DiagnosticsClient.SOURCE_SAMPLING);
		addU32(out, 16);
		addU32(out, 1);
		addU64(out, Int64.ofInt(0));
		addU64(out, Int64.ofInt(0));
		return out.getBytes();
	}

	static function sessionPayload():Bytes {
		var out = new BytesBuffer();
		addU32(out, 1);
		addU32(out, DiagnosticsClient.SOURCE_SAMPLING);
		addU32(out, 0);
		addU32(out, 0);
		addU64(out, Int64.ofInt(0));
		addU64(out, Int64.ofInt(1000000000));
		return out.getBytes();
	}

	static function clockPayload():Bytes {
		var out = new BytesBuffer();
		addU64(out, Int64.ofInt(0));
		addU64(out, Int64.ofInt(0));
		addU64(out, Int64.ofInt(0));
		return out.getBytes();
	}

	static function dataPayload(tid:Int, records:Bytes):Bytes {
		var out = new BytesBuffer();
		addU32(out, tid);
		addU32(out, 0);
		addU32(out, records.length);
		addU32(out, 0);
		out.add(records);
		return out.getBytes();
	}

	static function addSampleRecord(out:BytesBuffer, ticks:Int, sampleThread:Int, frames:Array<Int64>):Void {
		addU32(out, ticks);
		addU32(out, DiagnosticsFrames.RECORD_SAMPLE << 24);
		addU32(out, sampleThread);
		addU16(out, frames.length);
		out.addByte(0);
		out.addByte(0);
		for (frame in frames)
			addU64(out, frame);
	}

	static function addEventRecord(out:BytesBuffer, ticks:Int, id:Int, payload:Bytes):Void {
		addU32(out, ticks);
		addU32(out, DiagnosticsFrames.RECORD_EVENT << 24);
		addU32(out, id);
		addU32(out, payload.length);
		out.add(payload);
		var padded = (payload.length + 7) & ~7;
		for (_ in payload.length...padded)
			out.addByte(0);
	}

	static function metadataV1():Bytes {
		var out = new BytesBuffer();
		addU32(out, 4); // schema 4
		addU32(out, 1); // 1 module
		addModule(out, 1, 1, [{base: 0x1000, size: 0x100, rev: 1, fid: 10, name: "Work.work"}]);
		return out.getBytes();
	}

	static function metadataV2():Bytes {
		var out = new BytesBuffer();
		addU32(out, 4);
		addU32(out, 1);
		addModule(out, 1, 2, [
			{base: 0x1000, size: 0x100, rev: 1, fid: 10, name: "Work.work"},
			{base: 0x2000, size: 0x100, rev: 2, fid: 10, name: "Work.work"}
		]);
		return out.getBytes();
	}

	static function metadataV2WithModule2():Bytes {
		var out = new BytesBuffer();
		addU32(out, 4);
		addU32(out, 2);
		addModule(out, 1, 2, [
			{base: 0x1000, size: 0x100, rev: 1, fid: 10, name: "Work.work"},
			{base: 0x2000, size: 0x100, rev: 2, fid: 10, name: "Work.work"}
		]);
		addModule(out, 2, 1, [{base: 0x3000, size: 0x100, rev: 1, fid: 20, name: "Extra.run"}]);
		return out.getBytes();
	}

	static function addModule(out:BytesBuffer, moduleId:Int, revision:Int,
			regions:Array<{base:Int, size:Int, rev:Int, fid:Int, name:String}>):Void {
		addU64(out, Int64.ofInt(moduleId));
		addU32(out, revision);
		addU32(out, regions.length);
		addU32(out, 0); // 0 debug files
		for (region in regions) {
			addU64(out, Int64.make(0, region.base));
			addU64(out, Int64.make(0, region.size));
			addU32(out, 0); // flags
			addU32(out, region.rev);
			addU32(out, 1); // 1 function
			addU32(out, region.fid);
			addU32(out, 0); // offset
			addU32(out, region.size);
			var nameBytes = Bytes.ofString(region.name);
			addU32(out, nameBytes.length);
			out.add(nameBytes);
			addU32(out, 0); // 0 source lines
		}
	}

	static function addU16(out:BytesBuffer, v:Int):Void {
		out.addByte(v & 0xFF);
		out.addByte((v >>> 8) & 0xFF);
	}

	static function addU32(out:BytesBuffer, v:Int):Void {
		out.addByte(v & 0xFF);
		out.addByte((v >>> 8) & 0xFF);
		out.addByte((v >>> 16) & 0xFF);
		out.addByte((v >>> 24) & 0xFF);
	}

	static function addU64(out:BytesBuffer, v:Int64):Void {
		addU32(out, v.low);
		addU32(out, v.high);
	}
}
