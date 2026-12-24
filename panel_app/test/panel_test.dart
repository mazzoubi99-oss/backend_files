import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:magic_pos_panel/api.dart';
import 'package:magic_pos_panel/main.dart';
import 'package:magic_pos_panel/models.dart';
import 'package:magic_pos_panel/panel_controller.dart';

Map<String, dynamic> store({int? setAt, String subscription = 'active', Map? device}) => {
      'id': '1', 'name': 'متجر الأمل', 'phone': '', 'email': 'amal', 'valid_to': 5,
      'subscription': subscription, 'set_at': setAt,
      'branches': [
        {'id': '2', 'name': 'فرع', 'type': '2', 'state': 'problem',
          'problems': [{'at': null, 'text': 'رقم الفاتورة مستخدم'}], 'device': device},
      ],
    };

void main() {
  tearDown(Get.reset);

  test('a store the panel never set follows its own device', () {
    expect(Store.fromJson(store(subscription: 'expired')).subscription, isNull);
    final device = {'state': 'active', 'valid_to': openEnded, 'applied_at': null};
    final untouched = Store.fromJson(store(subscription: 'expired', device: device));
    expect(untouched.subscription!.term, 'مفتوح');
    expect(untouched.isStopped, isFalse);
    final set = Store.fromJson(store(setAt: 9, subscription: 'suspended', device: device));
    expect(set.isStopped, isTrue);
    expect(set.isPending(set.branches.single), isTrue);
  });

  testWidgets('signs in, then suspends a store', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var signedIn = false;
    Map<String, dynamic>? sent;
    final api = PanelApi(
      server: Uri.parse('http://panel:9603/app/'),
      client: MockClient((request) async {
        http.Response reply(Object body, [int status = 200]) =>
            http.Response.bytes(utf8.encode(jsonEncode(body)), status);
        if (request.headers['X-Panel'] != '1') return reply({'detail': 'طلب غير مسموح'}, 403);
        if (request.url.path == '/api/login') {
          signedIn = jsonDecode(request.body)['password'] == 'right';
          return signedIn ? reply({}) : reply({'detail': 'كلمة المرور غير صحيحة'}, 401);
        }
        if (!signedIn) return reply({'detail': 'سجّل الدخول أولاً'}, 401);
        if (request.url.path == '/api/stores/1/subscription') sent = jsonDecode(request.body);
        return reply({'now': 0, 'stores': [store(setAt: 9)]});
      }),
    );
    Get.put(PanelController(api));
    await tester.pumpWidget(const PanelApp());
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'wrong');
    await tester.tap(find.text('دخول'));
    await tester.pumpAndSettle();
    expect(find.text('كلمة المرور غير صحيحة'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'right');
    await tester.tap(find.text('دخول'));
    await tester.pumpAndSettle();
    expect(find.text('رقم الفاتورة مستخدم'), findsOneWidget);

    await tester.tap(find.text('الاشتراك والإيقاف'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('فعّال').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('موقوف').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('حفظ'));
    await tester.pumpAndSettle();
    expect(sent, {'active': false, 'valid_to': null});
    expect(find.text('حفظ'), findsNothing);
    Get.delete<PanelController>();
  });
}
