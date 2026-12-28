// The benchmark's server on Node's own node:http: the same libuv and llhttp as NativeKit's, on one thread.
import { createReadStream, statSync } from "node:fs";
import { createServer } from "node:http";

const file = process.argv[2];

function text(response, status, body, type = "text/plain; charset=utf-8") {
	response.writeHead(status, { "Content-Type": type, "Content-Length": Buffer.byteLength(body) });
	response.end(body);
}

function sendFile(request, response) {
	const size = statSync(file).size;
	const range = /^bytes=(\d+)-(\d*)$/.exec(request.headers.range ?? "");
	const start = range ? Number(range[1]) : 0;
	const end = range?.[2] ? Math.min(Number(range[2]), size - 1) : size - 1;
	const headers = { "Content-Type": "application/octet-stream", "Content-Length": end - start + 1 };
	if (range) headers["Content-Range"] = `bytes ${start}-${end}/${size}`;
	response.writeHead(range ? 206 : 200, headers);
	createReadStream(file, { start, end }).pipe(response);
}

const server = createServer((request, response) => {
	const target = request.url;
	const mark = target.indexOf("?");
	switch (mark < 0 ? target : target.slice(0, mark)) {
		case "/plaintext":
			text(response, 200, "Hello, World!");
			break;
		case "/json": {
			const name = new URLSearchParams(target.slice(mark + 1)).get("name") ?? "";
			const id = request.headers["x-request-id"] ?? "";
			text(response, 200, JSON.stringify({ message: "Hello, World!", name, id }), "application/json");
			break;
		}
		case "/upload": {
			let size = 0, sum = 0;
			request.on("data", (chunk) => {
				size += chunk.length;
				for (let index = 0; index < chunk.length; index++) sum = (sum + chunk[index]) & 0x7fffffff;
			});
			request.on("end", () => text(response, 200, `${size}:${sum}`));
			break;
		}
		case "/file":
			sendFile(request, response);
			break;
		case "/events":
			response.writeHead(200, { "Content-Type": "text/event-stream", "Cache-Control": "no-cache" });
			response.write("data: ready\n\n");
			break;
		default:
			text(response, 404, "not found");
	}
});
server.listen({ port: 0, host: "127.0.0.1", backlog: 512 }, () => console.log(`PORT ${server.address().port}`));
