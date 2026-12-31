// Share links: a program's files as deflate-raw + base64url (`u:` marks uncompressed), and the clipboard.

const enc = new TextEncoder();
const dec = new TextDecoder();

function bytesToBase64Url(bytes) {
  let bin = "";
  for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

function base64UrlToBytes(b64) {
  const padded = b64.replace(/-/g, "+").replace(/_/g, "/") + "===".slice((b64.length + 3) % 4);
  const bin = atob(padded);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

/** The `#code=` body for the program a `share` or `openFull` message carries. */
export async function encodeProgram(msg) {
  const files = Array.isArray(msg.files) ? msg.files : [];
  const raw = enc.encode(JSON.stringify({
    v: 1,
    s: msg.sampleId || "custom",
    f: files.map((f) => ({ p: f.path, c: f.text })),
  }));
  if (typeof CompressionStream === "function") {
    const stream = new Blob([raw]).stream().pipeThrough(new CompressionStream("deflate-raw"));
    const compressed = new Uint8Array(await new Response(stream).arrayBuffer());
    return bytesToBase64Url(compressed);
  }
  return "u:" + bytesToBase64Url(raw);
}

async function decodeCodePayload(body) {
  if (!body) return null;
  try {
    let jsonText;
    if (body.startsWith("u:")) {
      jsonText = dec.decode(base64UrlToBytes(body.slice(2)));
    } else if (typeof DecompressionStream === "function") {
      const compressed = base64UrlToBytes(body);
      const stream = new Blob([compressed]).stream().pipeThrough(new DecompressionStream("deflate-raw"));
      jsonText = await new Response(stream).text();
    } else {
      return null;
    }
    const parsed = JSON.parse(jsonText);
    if (parsed && Array.isArray(parsed.f) && parsed.f.length > 0) {
      return {
        sampleId: typeof parsed.s === "string" ? parsed.s : "shared",
        files: parsed.f
          .filter((item) => item && typeof item.p === "string" && typeof item.c === "string")
          .map((item) => ({ path: item.p, text: item.c })),
      };
    }
  } catch (error) {
    console.warn("[playground share decode]", error);
  }
  return null;
}

export async function decodeSharedHash(hash) {
  if (!hash || !hash.startsWith("#code=")) return null;
  return await decodeCodePayload(hash.slice("#code=".length));
}

/** A `?code=` parameter: an encoded program, or else the source of `Main.hx` itself. */
export async function decodeQueryCode(rawCode, sampleId) {
  if (!rawCode) return null;
  if (rawCode.startsWith("u:")) {
    const decoded = await decodeCodePayload(rawCode);
    if (decoded) return decoded;
  }
  return {
    sampleId: sampleId || "custom",
    files: [{ path: "Main.hx", text: rawCode }],
  };
}

export async function copyToClipboard(text) {
  try {
    if (navigator.clipboard && typeof navigator.clipboard.writeText === "function") {
      await navigator.clipboard.writeText(text);
      return true;
    }
  } catch (_) {}
  try {
    const ta = document.createElement("textarea");
    ta.value = text;
    ta.style.position = "fixed";
    ta.style.opacity = "0";
    document.body.appendChild(ta);
    ta.focus();
    ta.select();
    const ok = document.execCommand("copy");
    ta.remove();
    return ok;
  } catch (_) {
    return false;
  }
}
