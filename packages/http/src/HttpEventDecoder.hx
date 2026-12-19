package haxeon.http;

import haxeon.platform.BindingError;
import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import haxeon.platform.event.EventBytes;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitNet;
import nativekit.ffi.NativeKitNetTypes.HttpProgress as NativeHttpProgress;
import nativekit.ffi.NativeKitNetTypes.NativeHttpHeader;
import nativekit.ffi.NativeKitNetTypes.NativeHttpResponse;
import nativekit.ffi.NativeKitTypes.Event;
import nativekit.ffi.NativeKitTypes.EventKind;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;

/** Copies NativeKit HTTP event views into managed values before event release. */
internal class HttpEventDecoder {
	public static function decode(event:Event):HttpSignal {
		var request = event.get_request_id();
		return switch event.get_kind() {
			case EventKind.HttpHeaders: Headers(request, outcome(event));
			case EventKind.HttpComplete: Complete(request, outcome(event));
			case EventKind.HttpDataAvailable: DataAvailable(request);
			case EventKind.HttpProgress:
				var decoded = NativeKitNet.nk_http_event_progress(event);
				check(decoded.status, "nk_http_event_progress");
				var progress:NativeHttpProgress = decoded.out_progress;
				Progress(request, new HttpProgress(progress.get_downloaded(),
					progress.get_download_total(), progress.get_uploaded(), progress.get_upload_total()));
			case _:
				throw BindingError.invalidData("HttpEventDecoder.decode", "Not an HTTP event");
		};
	}

	public static function requestKey(signal:HttpSignal):String
		return switch signal {
			case Headers(id, _) | DataAvailable(id) | Progress(id, _) | Complete(id, _): '$id';
		};

	/** The response an event carries, or why its request failed. */
	static function outcome(event:Event):Result<HttpResponse, NativeKitError>
		return event.get_result() == NativeResult.Ok
			? Ok(response(event)) : Err(NativeKitStatus.reported(event.get_result(), null));

	static function response(event:Event):HttpResponse {
		var decoded = NativeKitNet.nk_http_event_response(event);
		check(decoded.status, "nk_http_event_response");
		var view:NativeHttpResponse = decoded.out_response;
		var headers:Array<HttpHeader> = [];
		for (index in 0...view.get_header_count()) {
			var decodedHeader = NativeKitNet.nk_http_response_header(view, index);
			check(decodedHeader.status, "nk_http_response_header");
			var header:NativeHttpHeader = decodedHeader.out_header;
			var name = EventBytes.readUtf8Slice(header.get_name_bytes(), 0,
				header.get_name_size(), 0);
			var value = EventBytes.readUtf8Slice(header.get_value_bytes(), 0,
				header.get_value_size(), 0);
			if (name == null || value == null)
				throw BindingError.invalidData("HttpEventDecoder.response",
					"NativeKit HTTP response contains an invalid UTF-8 header");
			headers.push(new HttpHeader(name, value));
		}
		return new HttpResponse(view.get_status_code(), view.get_flags(),
			view.get_content_length(), headers, view.get_body_bytes());
	}

	static function check(result:NativeResult, operation:String):Void
		if (result != NativeResult.Ok)
			throw NativeKitStatus.failure(result, operation, NativeKit.nk_last_error());
}
