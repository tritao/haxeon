package editor.debug;

import editor.debug.Api;
import runtime.ProcessDebug;
import std.bytes.Bytes;

/** The debugged process through this machine's debugging primitives (`runtime.ProcessDebug`), from the one thread that attached. */
class HostApi implements Api {
	final pid:Int;
	final is64:Bool;
	final byte = new Buffer(1);
	final stopped = Bytes.alloc(4);

	public function new(pid:Int, is64:Bool) {
		this.pid = pid;
		this.is64 = is64;
	}

	public function start():Bool
		return ProcessDebug.start(pid);

	public function stop():Void
		ProcessDebug.stop(pid);

	public function alive():Bool
		return ProcessDebug.alive(pid);

	public function breakpoint():Bool
		return ProcessDebug.breakpoint(pid);

	public function read(ptr:Pointer, buffer:Buffer, size:Int):Bool
		return ProcessDebug.read(pid, ptr.i64, buffer.bytes, size);

	public function write(ptr:Pointer, buffer:Buffer, size:Int):Bool
		return ProcessDebug.write(pid, ptr.i64, buffer.bytes, size);

	public function readByte(ptr:Pointer, pos:Int):Int {
		if (!read(ptr.offset(pos), byte, 1))
			throw new Exception("Failed to read @" + ptr.offset(pos).toString());
		return byte.getUI8(0);
	}

	public function read32(ptr:Pointer):Int {
		var word = new Buffer(4);
		if (!read(ptr, word, 4))
			throw new Exception("Failed to read @" + ptr.toString());
		return word.getI32(0);
	}

	public function writeByte(ptr:Pointer, pos:Int, value:Int):Void {
		byte.setUI8(0, value & 0xFF);
		if (!write(ptr.offset(pos), byte, 1))
			throw new Exception("Failed to write @" + ptr.offset(pos).toString());
	}

	public function flush(ptr:Pointer, size:Int):Bool
		return ProcessDebug.flush(pid, ptr.i64, size);

	public function wait(timeout:Int):{r:WaitResult, tid:Int} {
		var result = ProcessDebug.wait(pid, stopped, timeout);
		return {r: cast result, tid: stopped.getInt32(0)};
	}

	public function resume(tid:Int):Bool
		return ProcessDebug.resume(pid, tid);

	public function resumeAlone(tid:Int):Bool
		return ProcessDebug.resumeAlone(pid, tid);

	public function readRegister(tid:Int, register:Register):Pointer {
		var value = new Pointer(ProcessDebug.readRegister(pid, tid, register.toInt(), is64));
		return register == EFlags ? Pointer.make(value.toInt() & 0xFFFF, 0) : value;
	}

	public function writeRegister(tid:Int, register:Register, value:Pointer):Bool
		return ProcessDebug.writeRegister(pid, tid, register.toInt(), value.i64, is64);
}
