package haxeon.canvas;

import haxeon.platform.BindingError;
import haxeon.platform.BindingErrorKind;
import haxeon.platform.PlatformError;
import nativekit.ffi.NativeKitCanvas.CanvasStatus;

/** Why the UI library could not do what was asked, when that is not the program's mistake. */
enum CanvasFailure {
	/** It ran out of memory. */
	OutOfMemory;

	/** The graphics backend could not initialize or execute the render. */
	RenderingFailed;

	/** A frame exceeded its stream budget or could not get another page; a later frame may succeed. */
	ResourceLimit;

	/** What went wrong, in a few words. */
	public function describe():String
		return switch this {
			case OutOfMemory: "out of memory";
			case RenderingFailed: "rendering failed";
			case ResourceLimit: "resource limit";
		};
}

/** A `CanvasFailure` thrown by an operation of the UI library. */
class CanvasException extends PlatformError {
	/** What failed. */
	public final failure:CanvasFailure;

	/** `failure`, raised by `operation`; `code` is the UI library's status code. */
	public function new(failure:CanvasFailure, operation:String, code:Int) {
		super("nativekit-ui", code, operation, failure.describe());
		this.failure = failure;
	}
}

/**
 * The UI library's status codes, told apart: a code that is the program's mistake throws a `BindingError` (a bad
 * argument, a display list that fails validation, a stale handle, a buffer too small), and any other is a `CanvasFailure`,
 * thrown as a `CanvasException`. The switch names every code, so a new one fails to build until it is classified.
 */
class CanvasResult {
	/** Does nothing for `Ok`; otherwise throws the failure `status` is. */
	public static function check(status:CanvasStatus, operation:String):Void {
		if (status != CanvasStatus.Ok)
			throw failure(status, operation);
	}

	/** What to throw for the failure `status`. */
	public static function failure(status:CanvasStatus, operation:String):PlatformError {
		var explanation = 'UI status ${status.rawValue}';
		return switch status {
			case CanvasStatus.Ok: throw BindingError.invalidState("CanvasResult.failure", "Ok is not a failure");
			case CanvasStatus.ErrorInvalidArgument, CanvasStatus.ErrorBufferTooSmall:
				new BindingError(BindingErrorKind.InvalidArgument, operation, explanation);
			case CanvasStatus.ErrorInvalidTransaction: new BindingError(BindingErrorKind.InvalidData, operation,
				explanation);
			case CanvasStatus.ErrorInvalidHandle: new BindingError(BindingErrorKind.Disposed, operation, explanation);
			case CanvasStatus.ErrorOutOfMemory: new CanvasException(OutOfMemory, operation, status.rawValue);
			case CanvasStatus.ErrorRendering: new CanvasException(RenderingFailed, operation, status.rawValue);
			case CanvasStatus.ErrorResourceLimit: new CanvasException(ResourceLimit, operation, status.rawValue);
		};
	}
}
