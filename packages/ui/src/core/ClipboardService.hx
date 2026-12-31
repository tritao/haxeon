package haxeon.ui.core;

import haxeon.platform.NativeKitError;
import haxeon.platform.async.Requests;
import nativekit.ffi.NativeKitWindow;
import std.async.Future;

using haxeon.platform.async.DesktopRequests;

/**
 * The clipboard text fields copy to and paste from. Reads go through the requests of the event pump the context is
 * connected to (`UiSurfaceBinding`); unconnected, as in a headless test, a read answers `Unsupported`.
 */
class ClipboardService implements Disposable {
	final reads:Array<Future<Result<String, NativeKitError>>> = [];
	var requests:Null<Requests> = null;
	var disposed = false;

	/** The clipboard bridge; `UiContext` makes the one its widgets share. */
	public function new() {}

	/** Reads through `requests` from now on. */
	public function attach(requests:Requests):Void {
		ensureLive();
		this.requests = requests;
	}

	/**
	 * Stops reading through `requests` if they are the attached ones; a read still in flight answers nothing, its
	 * reader having gone. Requests attached since are kept.
	 */
	public function detach(requests:Requests):Void {
		if (this.requests != requests)
			return;
		this.requests = null;
		stopReads();
	}

	/** Optional internal sink used by headless tests to observe clipboard writes without a display. */
	internal var writeHandler:Null<(String) -> Void> = null;

	/** Copies UTF-8 text to the system clipboard. */
	public function writeText(text:String):Void {
		ensureLive();
		var value = text ?? "";
		var handler = writeHandler;
		if (handler != null) {
			handler(value);
			return;
		}
		NativeKitWindow.nk_clipboard_set_text_checked(value);
	}

	/**
	 * Reads the clipboard's text and answers `handler` with it, or with why not: `Unsupported` without a host,
	 * `Cancelled` when the read was, or what the platform reported.
	 */
	public function readText(escaping handler:(Result<String, NativeKitError>) -> Void):Void {
		ensureLive();
		if (handler == null)
			throw Exception("Clipboard reads require a completion handler");
		var source = requests;
		if (source == null) {
			handler(Err(Unsupported("no platform clipboard is attached")));
			return;
		}
		var read = source.readClipboardText();
		reads.push(read);
		read.onComplete(outcome -> {
			reads.remove(read);
			switch outcome {
				case Success(answer): handler(answer);
				case Cancelled: handler(Err(Cancelled));
				case Failed(error): throw error;
				case Stopped:
			}
		});
	}

	public function dispose():Void {
		if (disposed)
			return;
		stopReads();
		requests = null;
		disposed = true;
	}

	function stopReads():Void {
		for (read in reads.copy())
			read.stopObserving();
		reads.truncate(0);
	}

	function ensureLive():Void {
		if (disposed)
			throw Exception("Clipboard service has been disposed");
	}
}
