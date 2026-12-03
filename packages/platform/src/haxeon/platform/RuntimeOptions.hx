package haxeon.platform;

import nativekit.ffi.NativeKitTypes.InitOptions;
import nativekit.ffi.NativeKitTypes.RenderThread;

/** Application identity, event-queue and render-thread options used to start a runtime. */
class RuntimeOptions {
	/** How many events may queue, or zero for the default. */
	public var eventQueueCapacity:Int = 0;

	/** A reverse-DNS identifier for the app, or null. */
	public var applicationId:Null<String> = null;

	/** The app's display name, or null. */
	public var applicationName:Null<String> = null;

	/**
	 * The thread frames render on: `Default` is the platform's own, a dedicated thread everywhere but the web. GTK can
	 * render on its UI thread instead (`Ui`), for a GL driver that shares contexts badly; a platform that cannot render
	 * where asked fails `Runtime.start`. The launch argument `--render-thread=ui|dedicated|default` overrides it.
	 */
	public var renderThread:RenderThread = RenderThread.Default;

	/** The default options. */
	public function new() {}

	/** The generated ABI record for these options, for the `Native` interop entry points. */
	public function nativeValue():InitOptions {
		var value = new InitOptions();
		value.struct_size = InitOptions.byteSize();
		value.event_queue_capacity = eventQueueCapacity;
		value.application_id = applicationId;
		value.application_name = applicationName;
		value.render_thread = renderThread;
		value.api_version = nativekit.ffi.NativeKit.nk_api_version();
		return value;
	}
}
