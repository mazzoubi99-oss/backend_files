import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../format.dart';
import '../models.dart';
import '../panel_controller.dart';
import 'widgets.dart';

PanelController get _panel => Get.find<PanelController>();

/// Chooses between an open subscription and its last day.
class TermField extends StatelessWidget {
  const TermField({super.key, required this.open, required this.day, required this.onChanged});
  final bool open;
  final DateTime day;
  final void Function(bool open, DateTime day) onChanged;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 14,
        children: [
          ChoiceField('الاشتراك', const {'date': 'لتاريخ محدد', 'open': 'مفتوح بدون نهاية'},
              open ? 'open' : 'date', (value) => onChanged(value == 'open', day)),
          if (!open)
            OutlinedButton.icon(
              icon: const Icon(Icons.event),
              label: Text('آخر يوم بالاشتراك: ${isoDay(day)}'),
              onPressed: () async {
                final today = jordanTime(DateTime.now().millisecondsSinceEpoch);
                final first = DateTime(today.year, today.month, today.day);
                final picked = await showDatePicker(
                  context: context,
                  initialDate: day.isBefore(first) ? first : day,
                  firstDate: first,
                  lastDate: DateTime(today.year + 20),
                );
                if (picked != null) onChanged(false, picked);
              },
            ),
        ],
      );
}

Future<void> showSubscription(BuildContext context, Store store) {
  final current = store.subscription;
  final validTo = current?.validTo;
  var active = current?.state != SubscriptionState.suspended;
  var open = validTo == openEnded;
  final dated = validTo != null && validTo != openEnded;
  // A year from today is only a starting point; it is shown before saving.
  final from = jordanTime(dated ? validTo : DateTime.now().millisecondsSinceEpoch);
  var day = DateTime(dated ? from.year : from.year + 1, from.month, from.day);
  return showDialog(
    context: context,
    builder: (_) => StatefulBuilder(
      builder: (_, setState) => FormDialog(
        title: store.name,
        onSubmit: () => _panel.setSubscription(store,
            active: active, validTo: active && !open ? isoDay(day) : null),
        children: [
          ChoiceField('حالة المتجر', const {'1': 'فعّال', '0': 'موقوف'}, active ? '1' : '0',
              (value) => setState(() => active = value == '1')),
          if (active)
            TermField(
              open: open,
              day: day,
              onChanged: (newOpen, newDay) => setState(() {
                open = newOpen;
                day = newDay;
              }),
            ),
          const Muted('بيوصل لتطبيق الكاشير لما يكون متصل بالإنترنت، وبيتطبق عند تسجيل '
              'الدخول التالي. ما بيقطع كاشير شغّال.'),
        ],
      ),
    ),
  );
}

Future<void> showCreateStore(BuildContext context) async {
  final name = TextEditingController(), branch = TextEditingController();
  final phone = TextEditingController(), email = TextEditingController();
  final username = TextEditingController(text: 'admin'), password = TextEditingController();
  final today = jordanTime(DateTime.now().millisecondsSinceEpoch);
  var day = DateTime(today.year + 1, today.month, today.day);
  var type = '1', open = false, admin = false;
  ({String login, String username})? created;
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => StatefulBuilder(
      builder: (_, setState) => FormDialog(
        title: 'متجر جديد',
        submitLabel: 'إنشاء المتجر',
        onSubmit: () async => created = await _panel.createStore({
          'name': name.text, 'branch': branch.text, 'type': type, 'phone': phone.text,
          'email': email.text, 'username': username.text, 'password': password.text,
          'admin': admin, 'valid_to': open ? null : isoDay(day),
        }),
        children: [
          PanelField('اسم المتجر', name),
          PanelField('اسم الفرع الأول', branch),
          ChoiceField('نوع المتجر', storeTypes, type, (value) => setState(() => type = value)),
          PanelField('الهاتف (اختياري)', phone, optional: true, maxLength: 40, latin: true),
          PanelField('اسم المستخدم الأول', username, maxLength: 60, latin: true),
          PanelField('كلمة المرور', password, minLength: 6, maxLength: 60, latin: true),
          PanelField('إيميل أو معرّف للدخول (اختياري)', email, optional: true, latin: true),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: admin,
            onChanged: (value) => setState(() => admin = value!),
            title: const Text('المستخدم الأول مدير'),
            subtitle: const Text('بيفتح لوحة الإدارة بدل الكاشير'),
          ),
          TermField(
            open: open,
            day: day,
            onChanged: (newOpen, newDay) => setState(() {
              open = newOpen;
              day = newDay;
            }),
          ),
        ],
      ),
    ),
  );
  final store = created;
  if (store == null || !context.mounted) return;
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (dialog) => AlertDialog(
      title: const Text('تم إنشاء المتجر'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 12,
          children: [
            SelectableText('معرّف المدير: ${store.login}\nاسم المستخدم: ${store.username}\n'
                'كلمة المرور: ${password.text}'),
            const Muted('على جهاز المتجر الرئيسي: اختار الإعداد من الأونلاين، ادخل معرّف المدير، '
                'وبعدها اسم المستخدم وكلمة المرور.'),
          ],
        ),
      ),
      actions: [
        FilledButton(onPressed: () => Navigator.pop(dialog), child: const Text('تم')),
      ],
    ),
  );
}

Future<void> showActions(BuildContext context) {
  final actions = _panel.actions();
  return showDialog(
    context: context,
    builder: (dialog) => AlertDialog(
      title: const Text('سجل العمليات'),
      content: SizedBox(
        width: 520,
        height: 460,
        child: FutureBuilder(
          future: actions,
          builder: (_, result) {
            if (result.hasError) return Text('${result.error}');
            if (!result.hasData) return const Center(child: CircularProgressIndicator());
            final rows = result.data!;
            if (rows.isEmpty) return const Muted('ما في عمليات بعد.');
            return ListView.separated(
              itemCount: rows.length,
              separatorBuilder: (_, _) => const Divider(),
              itemBuilder: (_, index) => Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(rows[index].store, style: const TextStyle(fontWeight: FontWeight.w600)),
                  Text(rows[index].text),
                  Muted(formatMoment(rows[index].at)),
                ],
              ),
            );
          },
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('إغلاق'))],
    ),
  );
}
