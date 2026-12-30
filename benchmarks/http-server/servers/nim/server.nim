## The benchmark's server on std/asynchttpserver, one thread. The port argument makes it one of several processes on it.
import std/[asyncdispatch, asynchttpserver, asyncnet, json, nativesockets, os, strutils, uri]

const
  plain = "text/plain; charset=utf-8"
  chunkSize = 65536

proc text(request: Request, code: HttpCode, body: string, kind = plain): Future[void] =
  request.respond(code, body, newHttpHeaders({"Content-Type": kind}))

proc queryValue(request: Request, name: string): string =
  for key, value in decodeQuery(request.url.query):
    if key == name: return value

proc upload(request: Request) {.async.} =
  # asynchttpserver has no streaming request: the body arrives whole.
  var sum = 0'u32
  for c in request.body:
    sum = (sum + uint32(ord(c))) and 0x7fffffff'u32
  await request.text(Http200, $request.body.len & ":" & $sum)

proc sendFile(request: Request, path: string) {.async.} =
  var file: File
  if not file.open(path):
    await request.text(Http404, "not found")
    return
  defer: file.close()
  let size = file.getFileSize()
  var
    first = 0'i64
    last = size - 1
    code = Http200
    head = ""
  let range = $request.headers.getOrDefault("range")
  if range.startsWith("bytes="):
    let ends = range[6 .. ^1].split('-')
    first = parseBiggestInt(ends[0])
    if ends[1].len > 0: last = parseBiggestInt(ends[1])
    code = Http206
    head = "Content-Range: bytes " & $first & "-" & $last & "/" & $size & "\c\L"
  var left = last - first + 1
  await request.client.send("HTTP/1.1 " & $code & "\c\LContent-Type: application/octet-stream\c\L" & head &
    "Content-Length: " & $left & "\c\L\c\L")
  file.setFilePos(first)
  var buffer = newString(chunkSize)
  while left > 0:
    buffer.setLen(chunkSize)
    let count = file.readBuffer(addr buffer[0], int(min(left, chunkSize)))
    if count <= 0:
      request.client.close()
      return
    buffer.setLen(count)
    await request.client.send(buffer)
    left -= count

proc events(request: Request) {.async.} =
  # An unframed body that lasts as long as the connection. Waiting for the client's end keeps the server from reading a
  # next request off it.
  await request.client.send("HTTP/1.1 200 OK\c\LContent-Type: text/event-stream\c\LCache-Control: no-cache\c\L\c\Ldata: ready\n\n")
  while (await request.client.recv(1024)).len > 0:
    discard
  request.client.close()

proc main() {.async.} =
  let
    path = paramStr(1)
    port = if paramCount() > 1: parseInt(paramStr(2)) else: 0
    # Reused ports, for --workers; and the default limit on a body is 8 MiB.
    server = newAsyncHttpServer(reusePort = true, maxBody = 1 shl 30)

  proc handle(request: Request) {.async, gcsafe.} =
    case request.url.path
    of "/plaintext":
      await request.text(Http200, "Hello, World!")
    of "/json":
      let body = %*{"message": "Hello, World!", "name": request.queryValue("name"),
                    "id": $request.headers.getOrDefault("x-request-id")}
      await request.text(Http200, $body, "application/json")
    of "/upload":
      await request.upload()
    of "/file":
      await request.sendFile(path)
    of "/events":
      await request.events()
    else:
      await request.text(Http404, "not found")

  server.listen(Port(port), "127.0.0.1")
  echo "PORT ", server.getPort.uint16
  stdout.flushFile()
  while true:
    if server.shouldAcceptRequest():
      await server.acceptRequest(handle)
    else:
      await sleepAsync(500)

waitFor main()
