package haxeon.platform.http;

/** How far an HTTP request has got: bytes sent and received, and the totals where they are known (else 0). */
class HttpProgress {
	/** Response bytes received so far. */
	public final downloaded:Int64;

	/** The response's length, or 0 when it is not known. */
	public final downloadTotal:Int64;

	/** Request bytes sent so far. */
	public final uploaded:Int64;

	/** The request body's length, or 0 when it is not known. */
	public final uploadTotal:Int64;

	/** Progress of `downloaded` of `downloadTotal` and `uploaded` of `uploadTotal` bytes. */
	public function new(downloaded:Int64, downloadTotal:Int64, uploaded:Int64, uploadTotal:Int64) {
		this.downloaded = downloaded;
		this.downloadTotal = downloadTotal;
		this.uploaded = uploaded;
		this.uploadTotal = uploadTotal;
	}
}
