using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.types.Type.CompilerType;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import std.process.Environment;

/**
 * The malformed sequences use stock Haxe/HL results; NUL rejection is the native String contract. The program reads through
 * Haxe's BytesInput too, which only Haxe compatibility has.
 */
class BytesAsciiMain {
	static function main():Void {
		var nativePath = "out/bytes_decode_guards.hdll";
		var hashlink = TestHashLink.directory();
		// The VM loads the guard library, which takes the VM's API from it: hl.lib, the executable's import library, with MSVC
		// (the VM is built with MSVC on Windows, from the Visual Studio environment CI sets up), and nothing elsewhere.
		var built = HostSystem.systemName() == "Windows" ? ProcessStatus.run("cl", [
			"-nologo",
			"-LD",
			"-Ivendor/hashlink/src",
			"tests/native/bytes_decode_guards.c",
			"-Fe" + nativePath,
			"-Foout/",
			"-link",
			"-LIBPATH:" + hashlink,
			"hl.lib"
		]) : ProcessStatus.run("cc", [
			"-shared",
			"-fPIC",
			"-Ivendor/hashlink/src",
			"tests/native/bytes_decode_guards.c"
		].concat(HostSystem.systemName() == "Mac" ? ["-Wl,-undefined,dynamic_lookup"] : []).concat([
			"-o",
			nativePath
		]));
		if (built != 0)
			throw "Could not build byte snapshot guard";
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({compatHaxe: true});
		compiler.registerNative("armSnapshot", "bytes_decode_guards", "arm", [CompilerType.TBytes], CompilerType.TVoid);
		compiler.registerNative("disarmSnapshot", "bytes_decode_guards", "disarm", [], CompilerType.TInt);
		compiler.update("Main.hx",
			'
import haxe.io.Bytes;
import haxe.io.BytesInput;
function main():Int {
 var cases:Array<Array<Int>> = [[128,65,66,67],[65,128,66,67],[194,65,66,67],[226,130,65,66],[240,159,65,66]];
 var lengths:Array<Int> = [0,1,0,0,0];
 for (index in 0...cases.length) {
  var bytes = Bytes.alloc(4);
  for (i in 0...4) bytes.set(i,cases[index][i]);
  var text = bytes.toString();
  if (text.byteLength() != lengths[index]) return 1;
  if (text.byteLength() == 1 && text.utf8Bytes().get(0) != 65) return 2;
 }
 var bytes = Bytes.alloc(4);
 for (i in 0...4) bytes.set(i,65+i);
 bytes.set(1,0);
 var caught = 0;
 try { bytes.toString(); } catch (error:Dynamic) { caught++; }
 try { bytes.getString(0,2); } catch (error:Dynamic) { caught++; }
 var input = new BytesInput(bytes);
 try { input.readString(4); } catch (error:Dynamic) { caught++; }
 if (caught != 3 || input.position != 0) return 3;
 if (bytes.getString(2,2) != "CD") return 4;
 try { bytes.getString(-1,1); } catch (error:Dynamic) { caught++; }
 try { bytes.getString(3,2); } catch (error:Dynamic) { caught++; }
 if (caught != 5) return 5;
 for (length in [1, 60, 128, 129]) {
  var mutable = Bytes.alloc(length);
  for (i in 0...length) mutable.set(i,65);
  armSnapshot(mutable);
  var snapshot = mutable.toString();
  var calls = disarmSnapshot();
  if (calls != 1 || mutable.get(0) != 90 || snapshot.utf8Bytes().get(0) != 65) return 6;
 }
 return 42;
}');
		var path = "out/bytes-ascii-edge.hl";
		HostFiles.writeBytes(path, compiler.compile("Main").artifact.hashLink().hashLinkBytes().toBytes());
		var status = ProcessStatus.run(Environment.variable("HAXEON_SDK") + "/bin/hl", [path]);
		HostFiles.deleteFile(path);
		HostFiles.deleteFile(nativePath);
		if (status != 42)
			throw 'byte decoder edge checks failed: $status';
		println("PASS: malformed UTF-8 fallback, NUL rejection, byte-range bounds and allocation-time snapshots");
	}
}
