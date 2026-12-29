package haxeon.platform.event;

import haxeon.platform.NativeKitError;
import haxeon.platform.dialog.MessageAnswer;
import haxeon.platform.resource.Resource;
import haxeon.platform.system.ClipboardImage;
import nativekit.ffi.NativeKitTypes.Handle;

/**
 * A native request's answer. The event pump hands it to `Requests`, which settles the request's future; no listener
 * sees it, so what a caller asked for reaches only the caller. Each failure is already a `NativeKitError`, a dismissed
 * dialog `Cancelled` among them.
 */
internal enum Completion {
	ClipboardText(request:Int64, text:Result<String, NativeKitError>);
	ClipboardFiles(request:Int64, paths:Result<Array<String>, NativeKitError>);
	ClipboardResources(request:Int64, items:Result<Array<Resource>, NativeKitError>);
	ClipboardImage(request:Int64, image:Result<Null<ClipboardImage>, NativeKitError>);
	DialogResources(request:Int64, items:Result<Array<Resource>, NativeKitError>);
	DialogMessage(request:Int64, answer:Result<MessageAnswer, NativeKitError>);
	WebViewEvaluation(request:Int64, json:Result<String, NativeKitError>);
	ResourceCommit(request:Int64, downloadInitiated:Result<Bool, NativeKitError>);
	ResourceData(request:Int64, bytes:Result<std.bytes.Bytes, NativeKitError>);

	/** A task reported progress; its request stays open. */
	TaskProgress(task:Handle, data:std.bytes.Bytes);

	TaskComplete(task:Handle, data:std.bytes.Bytes);
	TaskFailed(task:Handle, error:NativeKitError, data:std.bytes.Bytes);
	TaskCancelled(task:Handle);
}
