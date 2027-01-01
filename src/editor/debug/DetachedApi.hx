package editor.debug;

import editor.debug.Api;

/** The debugging primitives of a debugger that is not attached to a process, or not anymore: none of them succeeds. */
class DetachedApi implements Api {
	public function new() {}

	public function start():Bool
		return false;

	public function stop():Void {}

	public function alive():Bool
		return false;

	public function breakpoint():Bool
		return false;

	public function read(ptr:Pointer, buffer:Buffer, size:Int):Bool
		return false;

	public function write(ptr:Pointer, buffer:Buffer, size:Int):Bool
		return false;

	public function readByte(ptr:Pointer, pos:Int):Int
		throw new Exception("The debugger is not attached");

	public function read32(ptr:Pointer):Int
		throw new Exception("The debugger is not attached");

	public function writeByte(ptr:Pointer, pos:Int, value:Int):Void
		throw new Exception("The debugger is not attached");

	public function flush(ptr:Pointer, size:Int):Bool
		return false;

	public function wait(timeout:Int):{r:WaitResult, tid:Int} return {r: Exit, tid: 0};

	public function resume(tid:Int):Bool
		return false;

	public function resumeAlone(tid:Int):Bool
		return false;

	public function readRegister(tid:Int, register:Register):Pointer
		throw new Exception("The debugger is not attached");

	public function writeRegister(tid:Int, register:Register, value:Pointer):Bool
		return false;
}
