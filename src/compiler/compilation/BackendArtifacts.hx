package compiler.compilation;

/**
 * Reads one backend's artifact where a caller knows which backend built it (`using compiler.compilation.BackendArtifacts`). It
 * imports every backend's: a host that links only one reads through that artifact's `of` instead.
 */
class BackendArtifacts {
	/** The HashLink artifact; a build by another backend is an error. */
	public static function hashLink(artifact:BackendArtifact):HlArtifact
		return HlArtifact.of(artifact);

	/** The Wasm artifact; a build by another backend is an error. */
	public static function wasm(artifact:BackendArtifact):WasmArtifact
		return WasmArtifact.of(artifact);

	/** The bytes of a HashLink build's module: its sections. */
	public static function hashLinkBytes(build:HlArtifact):std.bytes.SegmentedBytes
		return build.sections;

	/** The C artifact; a build by another backend is an error. */
	public static function c(artifact:BackendArtifact):HlcArtifact
		return HlcArtifact.of(artifact);
}
