import 'dart:convert';

import 'package:http/http.dart' as http;

class ApiError implements Exception {
  const ApiError(this.message, [this.status = 0]);
  final String message;
  final int status;

  @override
  String toString() => message;
}

/// The panel server that also serves this page. The browser keeps the login
/// cookie, so no password or token is held here.
class PanelApi {
  PanelApi({http.Client? client, Uri? server})
      : _client = client ?? http.Client(),
        _server = server ?? Uri.base;

  final http.Client _client;
  final Uri _server;

  /// Called when the login has ended.
  void Function()? onSignedOut;

  Future<dynamic> get(List<String> path) => _send('GET', path, null);
  Future<dynamic> post(List<String> path, Map<String, dynamic> body) =>
      _send('POST', path, body);

  Future<dynamic> _send(String method, List<String> path, Map<String, dynamic>? body) async {
    final uri = Uri(
      scheme: _server.scheme,
      host: _server.host,
      port: _server.port,
      pathSegments: ['api', ...path],
    );
    // The server refuses requests without this header, as other sites can't add it.
    const headers = {'X-Panel': '1', 'Content-Type': 'application/json'};
    final http.Response response;
    try {
      response = await (method == 'GET'
              ? _client.get(uri, headers: headers)
              : _client.post(uri, headers: headers, body: jsonEncode(body)))
          .timeout(const Duration(seconds: 40));
    } catch (_) {
      throw const ApiError('تعذّر الاتصال بسيرفر اللوحة');
    }
    dynamic data;
    try {
      data = jsonDecode(utf8.decode(response.bodyBytes));
    } on FormatException {
      data = null;
    }
    if (response.statusCode == 200) return data;
    if (response.statusCode == 401 && path.first != 'login') onSignedOut?.call();
    final detail = data is Map ? data['detail'] : null;
    throw ApiError(
      detail is String ? detail : 'تأكد من البيانات وجرّب مرة ثانية',
      response.statusCode,
    );
  }
}
