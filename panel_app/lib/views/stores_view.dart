import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../format.dart';
import '../models.dart';
import '../panel_controller.dart';
import 'dialogs.dart';
import 'store_view.dart';
import 'widgets.dart';

class StoresView extends StatelessWidget {
  const StoresView({super.key});

  @override
  Widget build(BuildContext context) => GetBuilder<PanelController>(builder: (panel) {
        final stores = panel.visible;
        return Scaffold(
          appBar: AppBar(
            title: const Text('لوحة تحكم المتاجر'),
            actions: [
              IconButton(
                  tooltip: 'سجل العمليات',
                  onPressed: () => showActions(context),
                  icon: const Icon(Icons.history)),
              IconButton(
                  tooltip: 'خروج', onPressed: panel.signOut, icon: const Icon(Icons.logout)),
              const SizedBox(width: 8),
            ],
          ),
          floatingActionButton: FloatingActionButton.extended(
            onPressed: () => showCreateStore(context),
            icon: const Icon(Icons.add_business),
            label: const Text('متجر جديد'),
          ),
          body: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1160),
              child: ListView.separated(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 96),
                itemCount: stores.isEmpty ? 2 : stores.length + 1,
                separatorBuilder: (_, _) => const SizedBox(height: 14),
                itemBuilder: (_, index) {
                  if (index == 0) return _Filters(panel);
                  if (stores.isEmpty) {
                    return Padding(
                      padding: const EdgeInsets.all(40),
                      child: Center(
                          child: Muted(panel.stores.isEmpty
                              ? 'ما في متاجر بعد. ابدأ من زر «متجر جديد».'
                              : 'ما في متاجر مطابقة.')),
                    );
                  }
                  return _StoreCard(stores[index - 1], panel.now);
                },
              ),
            ),
          ),
        );
      });
}

class _Filters extends StatelessWidget {
  const _Filters(this.panel);
  final PanelController panel;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          if (panel.error != null)
            Text('تعذّر تحديث البيانات: ${panel.error}',
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
          TextField(
            onChanged: panel.searchFor,
            decoration: const InputDecoration(
                prefixIcon: Icon(Icons.search), hintText: 'ابحث باسم المتجر أو الفرع أو الهاتف'),
          ),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final filter in StoreFilter.values)
              ChoiceChip(
                label: Text('${filter.label}  ${panel.stores.where(filter.accepts).length}'),
                selected: panel.filter == filter,
                onSelected: (_) => panel.show(filter),
              ),
          ]),
        ],
      );
}

class _StoreCard extends StatelessWidget {
  const _StoreCard(this.store, this.now);
  final Store store;
  final int now;

  @override
  Widget build(BuildContext context) {
    final subscription = store.subscription;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 14,
            runSpacing: 10,
            children: [
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(store.name,
                    style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
                Muted([
                  if (store.phone.isNotEmpty) store.phone,
                  'المعرّف ${store.email.isEmpty ? store.id : store.email}',
                ].join(' · ')),
              ]),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (subscription == null)
                    const StatusTag('الاشتراك غير مضبوط من اللوحة', Tone.idle)
                  else ...[
                    StatusTag(subscription.state.label, subscription.state.tone),
                    if (subscription.state != SubscriptionState.suspended)
                      Muted(subscription.term),
                  ],
                  OutlinedButton(
                      onPressed: () => Get.to(() => StoreView(store.id, store.name)),
                      child: const Text('التفاصيل والإصلاح')),
                  OutlinedButton(
                      onPressed: () => showSubscription(context, store),
                      child: const Text('الاشتراك والإيقاف')),
                ],
              ),
            ],
          ),
          for (final branch in store.branches) ...[
            const Divider(height: 26),
            _BranchRow(store, branch, now),
          ],
        ]),
      ),
    );
  }
}

class _BranchRow extends StatelessWidget {
  const _BranchRow(this.store, this.branch, this.now);
  final Store store;
  final Branch branch;
  final int now;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final downloads = branch.waitingDownload >= 5000 ? '+5000' : '${branch.waitingDownload}';
    final cells = [
      Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(branch.name, style: const TextStyle(fontWeight: FontWeight.w600)),
        Muted(storeTypes[branch.type] ?? 'النوع غير محدد'),
      ]),
      Align(
          alignment: AlignmentDirectional.centerStart,
          child: StatusTag(branch.state.label, branch.state.tone)),
      _Cell('آخر اتصال', formatAgo(branch.lastSeen, now)),
      _Cell('آخر فاتورة على الكلاود', formatAgo(branch.lastInvoice, now)),
      _Cell('فواتير اليوم', '${branch.invoicesToday}'),
      _Cell('بانتظار الإرسال / التنزيل', '${branch.waitingUpload} / $downloads'),
    ];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 8, children: [
      LayoutBuilder(builder: (_, size) {
        final columns = size.maxWidth > 820 ? 6 : 2;
        return Column(spacing: 8, children: [
          for (var start = 0; start < cells.length; start += columns)
            Row(spacing: 12, children: [
              for (final cell in cells.skip(start).take(columns)) Expanded(child: cell),
            ]),
        ]);
      }),
      if (branch.problems.isNotEmpty)
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
              color: colors.errorContainer, borderRadius: BorderRadius.circular(8)),
          child: SelectableText(
            [
              for (final problem in branch.problems)
                [if (problem.at != null) formatMoment(problem.at!), problem.text].join(' · '),
            ].join('\n'),
            style: TextStyle(color: colors.onErrorContainer, fontSize: 13),
          ),
        ),
      if (store.isPending(branch)) const Muted('آخر تعديل على الاشتراك لسا ما وصل جهاز هالفرع.'),
    ]);
  }
}

class _Cell extends StatelessWidget {
  const _Cell(this.label, this.value);
  final String label, value;

  @override
  Widget build(BuildContext context) => Column(
      crossAxisAlignment: CrossAxisAlignment.start, children: [Muted(label), Text(value)]);
}
