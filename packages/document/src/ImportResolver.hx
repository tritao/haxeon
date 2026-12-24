package std.document;

/**
 * Finds the text of an imported file, or says why it cannot. `path` is normalized and relative to the directory of the main
 * document (or continues the main document's own path, when it was parsed with one), so a host can use it as a key as it is.
 */
typedef ImportResolver = (path:String) -> Result<String, String>;
