package cli.live;

import build.BuildScope;
import build.BuildSession;
import build.ProjectBuild;
import compiler.core.InternalError;
import compiler.core.JsonText;
import compiler.core.JsonValues;
import compiler.core.Paths;
import compiler.driver.LiveRefusal;
import platform.Console;
import platform.HostFiles;
import platform.ProcessStatus;
import platform.Target;
import project.ResolvedProject;
import project.ShaderInputs;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.encoding.Base64;
import std.net.IpAddress;
import std.net.SocketAddress;
import std.net.TcpStream;
import std.time.Clock;

/** A compiled edit: what is sent to the device, and the baseline that becomes current if the device applies it. */
typedef AndroidEdit = {
	final kind:String;
	final payload:Bytes;
	final baseline:String;
	final output:String;
	final identity:String;
	final revision:Int;
}

/**
 * `haxeon run --target android --watch`: once the app is installed and running, each saved edit of the project's sources is
 * compiled by the structured build against the baseline the device's module was built from (`app.hl.hcs`, which the build
 * wrote beside the module) and sent to the app's patch port through `adb forward`: a body patch when the edit allows one, a
 * domain reload otherwise. The new baseline is kept only when the device applies it, so a rejected edit leaves the next one
 * compiled against what the device runs.
 *
 * The edit is compiled into `edit/` beside the module, by the compiler worker that built the module: while the baseline is
 * the one that worker last wrote, it builds on what it holds instead of loading the baseline again.
 */
class AndroidWatch {
	/** The loopback port the Android host (MainActivity) serves; forwarded to the same port here. */
	static inline final PATCH_PORT = 39817;

	public static function run(home:String, project:ResolvedProject, target:Target, module:String,
			defines:Array<String>,
			jobs:Int, selfHosted:Bool, session:Null<BuildSession>, adb:String, device:String):Int {
		var port = '$PATCH_PORT';
		if (ProcessStatus.run(adb, ["-s", device, "forward", 'tcp:$port', 'tcp:$port']) != 0)
			throw new InternalError('Could not forward the patch port $port to $device');
		var files = WatchRun.snapshot(project, target),
			watcher = WatchRun.openWatcher(WatchRun.watchedDirectories(project, files), project);
		println('Watching ${project.rootPackage.name} for edits; each is sent to $device (Ctrl-C stops)');
		while (true) {
			if (watcher != null) {
				var events = watcher.wait(WatchRun.POLL_SECONDS);
				if (session != null)
					session.keepWorkersAlive();
				if (events.length > 0)
					WatchRun.coalesce(watcher, events);
				else if (ShaderInputs.roots(project).length == 0)
					continue;
			} else {
				Clock.sleep(WatchRun.POLL_SECONDS);
				if (session != null)
					session.keepWorkersAlive();
			}
			var current = WatchRun.snapshot(project, target);
			if (WatchRun.same(files, current))
				continue;
			files = current;
			var edit = compile(home, project, target, module, defines, jobs, selfHosted, session);
			if (edit != null)
				send(edit, module + ".hcs");
		}
	}

	/** Where an edit of `module` is compiled. */
	public static function editPath(module:String):String
		return Paths.join([Paths.directory(module), "edit", Paths.withoutDirectory(module)]);

	/**
	 * Compiles the sources as they are now against the baseline into a patch or a reload bundle, with the next baseline beside
	 * it; null when the edit did not compile or changed nothing the device runs.
	 */
	public static function compile(home:String, project:ResolvedProject, target:Target, module:String,
			defines:Array<String>, jobs:Int, selfHosted:Bool, session:Null<BuildSession>):Null<AndroidEdit> {
		var baseline = module + ".hcs", output = editPath(module);
		if (!HostFiles.exists(baseline))
			throw new InternalError('No Android baseline at $baseline: build and install the app first');
		// What the last edit left would describe this one if it changed nothing.
		for (suffix in [
			"",
			".hli",
			".hlp",
			".hcs",
			".live.json",
			".live.patch.json",
			".live.stamp",
			".live.full"
		])
			if (HostFiles.exists(output + suffix))
				HostFiles.deleteFile(output + suffix);
		var status = try ProjectBuild.build(project, home, output, {
			defines: defines,
			jobs: jobs,
			selfHosted: selfHosted,
			scope: CompilerOnly,
			session: session,
			target: target,
			baseline: baseline
		}) catch (error:Exception) {
			Console.writeError("haxeon: " + '$error' + "\n");
			1;
		};
		if (status != 0) {
			println("haxeon: the edit did not compile; fix it and save again");
			return null;
		}
		var description = JsonValues.parse(HostFiles.readText(output + ".live.json")),
			identity = Base64.encode(HostFiles.readBytes(output + ".hli").sub(4, 16)),
			revision = JsonValues.int(description.field("revision"));
		if (JsonText.field(description, "requiresReload")?.asBool() == true) {
			var bundle = reloadBundle(HostFiles.readBytes(output), HostFiles.readBytes(output + ".hli"));
			println('compiled Android reload revision $revision (${bundle.length} bytes)');
			return {
				kind: "reload",
				payload: bundle,
				baseline: output + ".hcs",
				output: output,
				identity: identity,
				revision: revision
			};
		}
		if (JsonText.field(description, "patchAvailable")?.asBool() == true) {
			var patch = HostFiles.readBytes(output + ".hlp");
			println('compiled Android patch revision $revision (${patch.length} bytes)');
			return {
				kind: "patch",
				payload: patch,
				baseline: output + ".hcs",
				output: output,
				identity: identity,
				revision: revision
			};
		}
		return null; // nothing the device runs changed
	}

	/** Sends the edit; the device's acknowledgement makes its baseline the one the next edit compiles against. */
	static function send(edit:AndroidEdit, baseline:String):Void {
		var reply = try exchange(edit.payload) catch (error:Exception) {
			println('haxeon: could not send the ${edit.kind}: $error (is the app running?)');
			HostFiles.deleteFile(edit.baseline);
			return;
		};
		if (reply.status == 0) {
			if (HostFiles.exists(baseline))
				HostFiles.deleteFile(baseline);
			HostFiles.rename(edit.baseline, baseline);
			println('applied the ${edit.kind}; the device runs revision ${reply.revision}');
		} else {
			HostFiles.deleteFile(edit.baseline);
			HostFiles.writeText(LiveRefusal.path(edit.output),
				new LiveRefusal(edit.identity, reply.revision, edit.revision).encode());
			println('haxeon: the device rejected the ${edit.kind} (status ${reply.status}); it still runs revision ${reply.revision}');
		}
	}

	/** HXR 2: magic, version, then the little-endian HLB and HLI lengths, then the HLB and the HLI. The host finds `main` by name. */
	public static function reloadBundle(module:Bytes, identity:Bytes):Bytes {
		var output = new BytesBuffer();
		output.addString("HXR");
		output.addByte(2);
		output.addInt32(module.length);
		output.addInt32(identity.length);
		output.add(module);
		output.add(identity);
		return output.getBytes();
	}

	/** The host's protocol: a big-endian length and the artifact; it answers with its status and its revision. */
	static function exchange(payload:Bytes):{status:Int, revision:Int} {
		scoped var socket = TcpStream.connect(new SocketAddress(IpAddress.loopback(), PATCH_PORT), 30).unwrap();
		socket.setReadTimeout(30).unwrap();
		socket.setWriteTimeout(30).unwrap();
		var length = Bytes.alloc(4);
		length.setInt32(0, swapped(payload.length));
		socket.write(length).unwrap();
		socket.write(payload).unwrap();
		var reply = Bytes.alloc(8), received = 0;
		while (received < reply.length) {
			var count = socket.read(reply, received).unwrap();
			if (count == 0)
				throw Exception("the Android host closed the connection before it answered");
			received += count;
		}
		return {status: swapped(reply.getInt32(0)), revision: swapped(reply.getInt32(4))};
	}

	/** `value` with its four bytes in the other order: the host's protocol is big-endian. */
	static inline function swapped(value:Int):Int
		return (value << 24) | ((value & 0xff00) << 8) | ((value >>> 8) & 0xff00) | (value >>> 24);
}
