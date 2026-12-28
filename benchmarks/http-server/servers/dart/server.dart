// The benchmark's server on dart:io's HttpServer, one isolate.
import 'dart:convert';
import 'dart:io';

Future<void> main(List<String> arguments) async {
  final file = File(arguments[0]);
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0, backlog: 512);
  print('PORT ${server.port}');
  server.listen((request) => handle(request, file));
}

void text(HttpResponse response, int status, String body, ContentType type) {
  final bytes = utf8.encode(body);
  response.statusCode = status;
  response.headers.contentType = type;
  response.contentLength = bytes.length;
  response.add(bytes);
  response.close();
}

Future<void> handle(HttpRequest request, File file) async {
  final response = request.response;
  switch (request.uri.path) {
    case '/plaintext':
      text(response, 200, 'Hello, World!', ContentType.text);
    case '/json':
      final body = jsonEncode({
        'message': 'Hello, World!',
        'name': request.uri.queryParameters['name'] ?? '',
        'id': request.headers.value('x-request-id') ?? '',
      });
      text(response, 200, body, ContentType.json);
    case '/upload':
      var size = 0, sum = 0;
      await for (final chunk in request) {
        size += chunk.length;
        for (var index = 0; index < chunk.length; index++) {
          sum = (sum + chunk[index]) & 0x7fffffff;
        }
      }
      text(response, 200, '$size:$sum', ContentType.text);
    case '/file':
      final size = file.lengthSync();
      final range = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(request.headers.value('range') ?? '');
      final start = range == null ? 0 : int.parse(range[1]!);
      final end = range == null || range[2]!.isEmpty ? size : int.parse(range[2]!) + 1;
      response.statusCode = range == null ? 200 : 206;
      if (range != null) response.headers.set('Content-Range', 'bytes $start-${end - 1}/$size');
      response.headers.contentType = ContentType.binary;
      response.contentLength = end - start;
      await response.addStream(file.openRead(start, end));
      await response.close();
    case '/events':
      response.bufferOutput = false;
      response.headers.set('Content-Type', 'text/event-stream');
      response.headers.set('Cache-Control', 'no-cache');
      response.write('data: ready\n\n');
      await response.flush();
    default:
      text(response, 404, 'not found', ContentType.text);
  }
}
