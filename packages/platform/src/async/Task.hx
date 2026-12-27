package haxeon.platform.async;

import haxeon.platform.BindingError;
import haxeon.platform.NativeKitStatus;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes.Result;
import nativekit.ffi.NativeKitTypes.TaskHandle;
import nativekit.ffi.NativeKitTypes.TaskState;

/** Managed owner for a native task handle; it never supplies a worker callback. */
class Task implements Disposable {
	final value:TaskHandle;
	var disposed:Bool = false;

	private function new(value:TaskHandle) this.value = value;

	/** Adopts a handle returned by native code or a Haxeon native trampoline. */
	public static function adopt(value:TaskHandle):Task {
		if (value == null || value.rawValue == 0) {
			throw BindingError.invalidArgument("Task.adopt",
				"Task cannot adopt an invalid handle");
		}
		return Task(value);
	}

	/** The native task, for interop. */
	public function nativeHandle():TaskHandle {
		ensureLive();
		return value;
	}

	/** Asks the task to stop. */
	public function cancel():Void {
		ensureLive();
		check(NativeKit.nk_task_cancel(value), "task.cancel");
	}

	/** Whether it is running, yielded, completed, failed or cancelled. */
	public function state():TaskState {
		ensureLive();
		return NativeKit.nk_task_get_state_checked(value);
	}

	public function dispose():Void {
		if (disposed) return;
		check(NativeKit.nk_task_destroy(value), "task.dispose");
		disposed = true;
	}

	/** Whether it has been disposed. */
	public function isDisposed():Bool return disposed;

	function ensureLive():Void if (disposed) throw BindingError.disposed("Task.ensureLive", "Task has been disposed");

	static function check(status:Result, operation:String):Void
		if (status != Result.Ok)
			throw NativeKitStatus.failure(status, operation, NativeKit.nk_last_error());
}
