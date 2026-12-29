package haxeon.platform.async;

import std.async.Future;
import std.async.Outcome;
import haxeon.platform.BindingError;
import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import haxeon.platform.dialog.FileDialogOptions;
import haxeon.platform.dialog.MessageAnswer;
import haxeon.platform.dialog.MessageDialogOptions;
import haxeon.platform.resource.Resource;
import haxeon.platform.system.ClipboardImage;
import haxeon.platform.window.WebView;
import haxeon.platform.window.Window;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes.Handle;
import nativekit.ffi.NativeKitWindow;
import nativekit.ffi.NativeKitWindowTypes.ClipboardFormatFlags;
import std.bytes.Bytes;

/**
 * The requests a desktop answers: the clipboard, dialogs and web views. With `using haxeon.platform.async.DesktopRequests`
 * they read as methods of `events.requests`.
 */
class DesktopRequests {
	/** Reads the clipboard's text. */
	public static function readClipboardText(requests:Requests):Future<Result<String, NativeKitError>> {
		requests.ensureLive();
		return requests.registerRequest(NativeKitWindow.nk_clipboard_read_text_checked(), (value, _) -> switch value {
			case Answered(ClipboardText(_, text)): Requests.settled(text);
			case _: Requests.wrongEvent("clipboard text read");
		});
	}

	/** Reads the clipboard's file paths. */
	public static function readClipboardFiles(requests:Requests):Future<Result<Array<String>, NativeKitError>> {
		requests.ensureLive();
		return requests.registerRequest(NativeKitWindow.nk_clipboard_read_files_checked(), (value, _) -> switch value {
			case Answered(ClipboardFiles(_, paths)): Requests.settled(paths);
			case _: Requests.wrongEvent("clipboard file read");
		});
	}

	/** Reads the clipboard's resources. */
	public static function readClipboardResources(requests:Requests):Future<Result<Array<Resource>, NativeKitError>> {
		requests.ensureLive();
		return requests.registerRequest(NativeKitWindow.nk_clipboard_read_resources_checked(),
			(value, _) -> switch value {
				case Answered(ClipboardResources(_, items)): Requests.settled(items);
				case _: Requests.wrongEvent("clipboard resource read");
			});
	}

	/** Reads the clipboard's image as tightly packed RGBA8 pixels, or `null` when no image is present. */
	public static function readClipboardImage(
			requests:Requests):Future<Result<Null<ClipboardImage>, NativeKitError>> {
		requests.ensureLive();
		return requests.registerRequest(NativeKitWindow.nk_clipboard_read_image_checked(),
			(value, _) -> switch value {
				case Answered(ClipboardImage(_, image)): Requests.settled(image);
				case _: Requests.wrongEvent("clipboard image read");
			});
	}

	/** Queries which clipboard formats are currently available without reading their contents. */
	public static function clipboardFormats():Result<ClipboardFormatFlags, NativeKitError> {
		var result = NativeKitWindow.nk_clipboard_formats();
		return NativeKitStatus.made(result.status, "clipboard.formats", NativeKit.nk_last_error(),
			() -> result.out_formats);
	}

	/** Copies tightly packed RGBA8 pixels into the system clipboard. */
	public static function writeClipboardImage(width:Int, height:Int,
			pixels:Bytes):Result<Void, NativeKitError> {
		var status = NativeKitWindow.nk_clipboard_set_image(width, height, pixels);
		return NativeKitStatus.result(status, "clipboard.setImage", NativeKit.nk_last_error());
	}

	/** Asks the user to pick resources to open. */
	public static function openResource(requests:Requests, parent:Window,
			options:FileDialogOptions):Future<Result<Array<Resource>, NativeKitError>> {
		requests.ensureLive();
		requireDialog("openResource", parent, options);
		return resourceDialog(requests, NativeKitWindow.nk_dialog_open_resource_checked(owner(parent),
			options.nativeValue()));
	}

	/** Asks the user where to save. */
	public static function saveResource(requests:Requests, parent:Window,
			options:FileDialogOptions):Future<Result<Array<Resource>, NativeKitError>> {
		requests.ensureLive();
		requireDialog("saveResource", parent, options);
		return resourceDialog(requests, NativeKitWindow.nk_dialog_save_resource_checked(owner(parent),
			options.nativeValue()));
	}

	/** Asks the user to pick a directory. */
	public static function selectResourceDirectory(requests:Requests, parent:Window,
			options:FileDialogOptions):Future<Result<Array<Resource>, NativeKitError>> {
		requests.ensureLive();
		requireDialog("selectResourceDirectory", parent, options);
		return resourceDialog(requests, NativeKitWindow.nk_dialog_select_resource_directory_checked(owner(parent),
			options.nativeValue()));
	}

	/** Shows a message dialog and resolves with the button chosen, and its checkbox's state. */
	public static function messageDialog(requests:Requests, parent:Window,
			options:MessageDialogOptions):Future<Result<MessageAnswer, NativeKitError>> {
		requests.ensureLive();
		requireDialog("messageDialog", parent, options);
		var request = NativeKitWindow.nk_dialog_message_checked(owner(parent), options.nativeValue());
		return requests.registerRequest(request, (value, cancellationRequested) -> switch value {
			case Answered(DialogMessage(_, answer)):
				cancellationRequested ? Outcome.Cancelled : Requests.settled(answer);
			case _: Requests.wrongEvent("message dialog");
		}, () -> NativeKitWindow.nk_dialog_cancel_checked(request));
	}

	/** Runs `script` in a web view and resolves with its result as JSON. */
	public static function evaluateWebView(requests:Requests, webview:WebView,
			script:String):Future<Result<String, NativeKitError>> {
		requests.ensureLive();
		if (webview == null || script == null) {
			throw BindingError.invalidArgument("DesktopRequests.evaluateWebView",
				"WebView and script cannot be null");
		}
		return requests.registerRequest(NativeKitWindow.nk_webview_eval_checked(webview.nativeHandle(), script),
			(value, _) -> switch value {
				case Answered(WebViewEvaluation(_, json)): Requests.settled(json);
				case _: Requests.wrongEvent("WebView evaluation");
			});
	}

	static function resourceDialog(requests:Requests, request:Int64):Future<Result<Array<Resource>, NativeKitError>> {
		return requests.registerRequest(request, (value, _) -> switch value {
			case Answered(DialogResources(_, items)): Requests.settled(items);
			case _: Requests.wrongEvent("resource dialog");
		}, () -> NativeKitWindow.nk_dialog_cancel_checked(request));
	}

	static function requireDialog<T>(operation:String, parent:Null<Window>, options:Null<T>):Void {
		if (parent == null || options == null) {
			throw BindingError.invalidArgument('DesktopRequests.$operation', "Parent and options cannot be null");
		}
	}

	static inline function owner(parent:Window):Handle
		return Handle(parent.nativeHandle().rawValue);
}
