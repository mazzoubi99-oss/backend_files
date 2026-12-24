import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../api.dart';
import '../format.dart';
import '../models.dart';
import '../panel_controller.dart';
import 'widgets.dart';

/// One store: its branches, their latest activity and the available repairs.
class StoreView extends StatefulWidget {
  const StoreView(this.storeId, this.name, {super.key});
  final String storeId, name;

  @override
  State<StoreView> createState() => _StoreViewState();
}

class _StoreViewState extends State<StoreView> {
  final _panel = Get.find<PanelController>();
  StoreDetails? _details;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final details = await _panel.details(widget.storeId);
      if (mounted) {
        setState(() {
          _details = details;
          _error = null;
        });
      }
    } on ApiError catch (error) {
      if (mounted) setState(() => _error = error.message);
    }
  }

  Future<void> _open(Widget dialog) async {
    final changed = await showDialog<bool>(context: context, builder: (_) => dialog);
    if (changed != true) return;
    await Future.wait([_load(), _panel.refreshStores()]);
  }

  void _repair(BranchDetails branch, String repair) {
    final (label, explanation) = repairs[repair]!;
    _open(FormDialog(
      title: '$label: ${branch.name}',
      submitLabel: 'تنفيذ',
      onSubmit: () => _panel.repair(widget.storeId, branch.id, repair),
      children: [Text(explanation)],
    ));
  }

  void _edit(BranchDetails branch) {
    final name = TextEditingController(text: branch.name);
    final phone = TextEditingController(text: branch.phone);
    var type = storeTypes.containsKey(branch.type) ? branch.type! : '2';
    _open(StatefulBuilder(
      builder: (_, setState) => FormDialog(
        title: 'تعديل الفرع',
        onSubmit: () => _panel.editBranch(widget.storeId, branch.id,
            {'name': name.text, 'phone': phone.text, 'type': type}),
        children: [
          PanelField('اسم الفرع', name),
          PanelField('الهاتف (اختياري)', phone, optional: true, maxLength: 40, latin: true),
          ChoiceField('نوع المتجر', storeTypes, type, (value) => setState(() => type = value)),
        ],
      ),
    ));
  }

  void _password(Employee employee) {
    final password = TextEditingController();
    _open(FormDialog(
      title: employee.name,
      onSubmit: () => _panel.setPassword(widget.storeId, employee.id, password.text),
      children: [
        PanelField('كلمة المرور الجديدة', password, minLength: 6, maxLength: 60, latin: true),
      ],
    ));
  }

  @override
  Widget build(BuildContext context) {
    final details = _details;
    return Scaffold(
      appBar: AppBar(title: Text(widget.name), actions: [
        IconButton(tooltip: 'تحديث', onPressed: _load, icon: const Icon(Icons.refresh)),
        const SizedBox(width: 8),
      ]),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 980),
          child: details == null && _error == null
              ? const Center(child: CircularProgressIndicator())
              : ListView(padding: const EdgeInsets.all(16), children: [
                  if (_error != null)
                    Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                  if (details != null) ...[
                    for (final branch in details.branches) ...[
                      _branch(branch),
                      const SizedBox(height: 14),
                    ],
                    _employees(details),
                  ],
                ]),
        ),
      ),
    );
  }

  Widget _section(String title, List<Widget> children) => Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
              Text(title, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
              ...children,
            ],
          ),
        ),
      );

  Widget _line(Widget start, List<Widget> end) => Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 12,
        runSpacing: 8,
        children: [start, Wrap(spacing: 8, runSpacing: 8, children: end)],
      );

  Widget _heading(String text) => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text(text, style: const TextStyle(fontWeight: FontWeight.w600)),
      );

  Widget _branch(BranchDetails branch) => _section(branch.name, [
        _line(
          Muted([
            storeTypes[branch.type] ?? 'النوع غير محدد',
            if (branch.phone.isNotEmpty) branch.phone,
          ].join(' · ')),
          [
            OutlinedButton(onPressed: () => _edit(branch), child: const Text('تعديل الفرع')),
            OutlinedButton(
                onPressed: () => _repair(branch, 'resend'), child: Text(repairs['resend']!.$1)),
          ],
        ),
        for (final check in branch.checks)
          if (repairs[check.repair] case (final label, _)?)
            _line(
              Text(check.text, style: TextStyle(color: Theme.of(context).colorScheme.error)),
              [
                FilledButton.tonal(
                    onPressed: () => _repair(branch, check.repair), child: Text(label)),
              ],
            ),
        _heading('عدد الفواتير بآخر 7 أيام'),
        Row(children: [
          for (final day in branch.days)
            Expanded(
              child: Column(children: [
                Text('${day.count}', style: const TextStyle(fontWeight: FontWeight.w700)),
                Muted(day.day.substring(5)),
              ]),
            ),
        ]),
        _heading('الصناديق المفتوحة'),
        if (branch.sessions.isEmpty) const Muted('ما في صندوق مفتوح.'),
        for (final session in branch.sessions)
          _line(Text(session.employee),
              [if (session.since != null) Muted('من ${formatMoment(session.since!)}')]),
        _heading('آخر الفواتير على الكلاود'),
        if (branch.invoices.isEmpty)
          const Muted('ما وصلت فواتير بعد.')
        else
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: DataTable(
              headingRowHeight: 40,
              dataRowMinHeight: 36,
              dataRowMaxHeight: 40,
              columns: [
                for (final title in ['الرقم', 'الوقت', 'الموظف', 'القيمة', 'الحالة'])
                  DataColumn(label: Muted(title)),
              ],
              rows: [
                for (final invoice in branch.invoices)
                  DataRow(cells: [
                    for (final text in [
                      invoice.billNo,
                      invoice.at == null ? '' : formatMoment(invoice.at!),
                      invoice.employee,
                      invoice.amount.toStringAsFixed(3),
                      invoice.type,
                    ])
                      DataCell(Text(text)),
                  ]),
              ],
            ),
          ),
      ]);

  Widget _employees(StoreDetails details) {
    final names = {for (final branch in details.branches) branch.id: branch.name};
    return _section('الموظفين', [
      if (details.employees.isEmpty) const Muted('ما في موظفين.'),
      for (final employee in details.employees)
        _line(
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(employee.name, style: const TextStyle(fontWeight: FontWeight.w600)),
            Muted([
              employee.username,
              if (names[employee.branchId] case final branch?) branch,
              if (employee.admin) 'مدير',
            ].join(' · ')),
          ]),
          [
            OutlinedButton(
                onPressed: () => _password(employee), child: const Text('كلمة مرور جديدة')),
          ],
        ),
    ]);
  }
}
