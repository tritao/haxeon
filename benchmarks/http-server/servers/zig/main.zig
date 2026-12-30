//! The benchmark's server on std.http.Server over std.Io.Threaded, a thread for each connection.
const std = @import("std");
const Io = std.Io;
const http = std.http;

// Each thread would otherwise be given 256 KiB for a signal handler's stack traces, which a thread per connection pays for.
pub const std_options: std.Options = .{ .signal_stack_size = null };

const plain = "text/plain; charset=utf-8";

fn text(request: *http.Server.Request, status: http.Status, body: []const u8, kind: []const u8) !void {
    try request.respond(body, .{ .status = status, .extra_headers = &.{.{ .name = "content-type", .value = kind }} });
}

fn headerValue(request: *const http.Server.Request, name: []const u8) ?[]const u8 {
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

fn queryValue(query: []const u8, name: []const u8, buffer: []u8) []const u8 {
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        const equals = std.mem.findScalar(u8, pair, '=') orelse pair.len;
        if (!std.mem.eql(u8, pair[0..equals], name)) continue;
        const value = pair[@min(equals + 1, pair.len)..];
        const copy = buffer[0..@min(value.len, buffer.len)];
        @memcpy(copy, value[0..copy.len]);
        std.mem.replaceScalar(u8, copy, '+', ' ');
        return std.Uri.percentDecodeInPlace(copy);
    }
    return "";
}

fn json(request: *http.Server.Request, query: []const u8) !void {
    var name: [1024]u8 = undefined;
    var body: [4096]u8 = undefined;
    var writer: Io.Writer = .fixed(&body);
    try std.json.Stringify.value(.{
        .message = "Hello, World!",
        .name = queryValue(query, "name", &name),
        .id = headerValue(request, "x-request-id") orelse "",
    }, .{}, &writer);
    try text(request, .ok, writer.buffered(), "application/json");
}

// Not inlined, here and below: their buffers would be on the stack of every connection, waiting watchers' too.
noinline fn upload(request: *http.Server.Request) !void {
    var buffer: [65536]u8 = undefined;
    const reader = try request.readerExpectContinue(&buffer);
    var size: u64 = 0;
    var sum: u32 = 0;
    while (true) {
        const chunk = reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        size += chunk.len;
        for (chunk) |byte| sum = (sum +% byte) & 0x7fffffff;
        reader.toss(chunk.len);
    }
    var answer: [64]u8 = undefined;
    try text(request, .ok, try std.fmt.bufPrint(&answer, "{d}:{d}", .{ size, sum }), plain);
}

noinline fn sendFile(io: Io, request: *http.Server.Request, path: []const u8) !void {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const size = try file.length(io);
    var start: u64 = 0;
    var end: u64 = size;
    var status: http.Status = .ok;
    var content_range: [96]u8 = undefined;
    var headers: [2]http.Header = .{ .{ .name = "content-type", .value = "application/octet-stream" }, undefined };
    var count: usize = 1;
    if (headerValue(request, "range")) |range| {
        if (std.mem.startsWith(u8, range, "bytes=")) {
            const dash = std.mem.findScalar(u8, range, '-') orelse return error.BadRange;
            start = try std.fmt.parseInt(u64, range[6..dash], 10);
            if (dash + 1 < range.len) end = try std.fmt.parseInt(u64, range[dash + 1 ..], 10) + 1;
            status = .partial_content;
            headers[1] = .{ .name = "content-range", .value = try std.fmt.bufPrint(&content_range, "bytes {d}-{d}/{d}", .{ start, end - 1, size }) };
            count = 2;
        }
    }
    var read_buffer: [65536]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    try reader.seekTo(start);
    var body_buffer: [4096]u8 = undefined;
    var body = try request.respondStreaming(&body_buffer, .{
        .content_length = end - start,
        .respond_options = .{ .status = status, .extra_headers = headers[0..count] },
    });
    var left = end - start;
    while (left > 0) {
        const sent = try body.writer.sendFileAll(&reader, .limited64(left));
        if (sent == 0) return error.FileShrank;
        left -= sent;
    }
    try body.end();
}

// Chunked, and never ended: the thread waits for the client to close.
fn events(request: *http.Server.Request) !void {
    var buffer: [256]u8 = undefined;
    var body = try request.respondStreaming(&buffer, .{ .respond_options = .{ .keep_alive = false, .transfer_encoding = .chunked, .extra_headers = &.{
        .{ .name = "content-type", .value = "text/event-stream" },
        .{ .name = "cache-control", .value = "no-cache" },
    } } });
    try body.writer.writeAll("data: ready\n\n");
    // The first makes a chunk of what the body's buffer holds; the second sends it.
    try body.writer.flush();
    try body.flush();
    _ = try request.server.reader.in.discardRemaining();
}

fn serve(io: Io, stream: Io.net.Stream, path: []const u8) void {
    defer stream.close(io);
    // As the other servers: a response's last bytes do not wait for the client to acknowledge the ones before.
    std.posix.setsockopt(stream.socket.handle, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, &std.mem.toBytes(@as(c_int, 1))) catch {};
    var read_buffer: [8192]u8 = undefined;
    var write_buffer: [8192]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var writer = stream.writer(io, &write_buffer);
    var server: http.Server = .init(&reader.interface, &writer.interface);
    // An error here is the client's disconnect.
    while (true) {
        var request = server.receiveHead() catch return;
        const target = request.head.target;
        const mark = std.mem.findScalar(u8, target, '?') orelse target.len;
        const route = target[0..mark];
        const result = if (std.mem.eql(u8, route, "/plaintext"))
            text(&request, .ok, "Hello, World!", plain)
        else if (std.mem.eql(u8, route, "/json"))
            json(&request, target[@min(mark + 1, target.len)..])
        else if (std.mem.eql(u8, route, "/upload"))
            upload(&request)
        else if (std.mem.eql(u8, route, "/file"))
            sendFile(io, &request, path)
        else if (std.mem.eql(u8, route, "/events"))
            return events(&request) catch {}
        else
            text(&request, .not_found, "not found", plain);
        result catch return;
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    if (arguments.len < 2) return error.MissingFileArgument;
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{ .reuse_address = true, .kernel_backlog = 1024 });
    defer server.deinit(io);
    var line: [32]u8 = undefined;
    var out = Io.File.stdout().writer(io, &line);
    try out.interface.print("PORT {d}\n", .{server.socket.address.getPort()});
    try out.interface.flush();
    var connections: Io.Group = .init;
    defer connections.cancel(io);
    while (true) {
        const stream = try server.accept(io);
        connections.concurrent(io, serve, .{ io, stream, arguments[1] }) catch stream.close(io);
    }
}
