import 'dart:async';

import 'package:get/get.dart';

import 'api.dart';
import 'models.dart';

enum StoreFilter {
  all('الكل'),
  problem('حركات عالقة'),
  late('متأخر'),
  offline('غير متصل'),
  stopped('موقوف أو منتهي');

  const StoreFilter(this.label);
  final String label;

  bool accepts(Store store) => switch (this) {
        all => true,
        stopped => store.isStopped,
        _ => store.branches.any((branch) => branch.state.name == name),
      };
}

class PanelController extends GetxController {
  PanelController(this.api);
  final PanelApi api;

  /// Null until the first answer says whether the login is still valid.
  bool? signedIn;
  List<Store> stores = [];
  int now = DateTime.now().millisecondsSinceEpoch;
  StoreFilter filter = StoreFilter.all;
  String search = '';
  String? error;
  Timer? _timer;

  List<Store> get visible {
    final words = search.trim().toLowerCase();
    return stores.where((store) => filter.accepts(store) && store.matches(words)).toList();
  }

  @override
  void onInit() {
    super.onInit();
    api.onSignedOut = _signedOut;
    refreshStores();
    _timer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (signedIn != false) refreshStores();
    });
  }

  @override
  void onClose() {
    _timer?.cancel();
    super.onClose();
  }

  void _signedOut() {
    signedIn = false;
    stores = [];
    // Dialogs and pages above the first one still show the store's data.
    // The first answer can arrive before the page is built.
    Get.key.currentState?.popUntil((route) => route.isFirst);
    update();
  }

  Future<void> signIn(String password) async {
    await api.post(['login'], {'password': password});
    await refreshStores();
  }

  Future<void> signOut() async {
    try {
      await api.post(['logout'], {});
    } on ApiError {
      // The page closes either way, and the login ends on its own.
    }
    _signedOut();
  }

  Future<void> refreshStores() async {
    try {
      final data = await api.get(['stores']);
      stores = [for (final row in data['stores']) Store.fromJson(row)];
      now = data['now'];
      error = null;
      signedIn = true;
    } on ApiError catch (failure) {
      if (failure.status == 401) return;
      error = failure.message;
      signedIn ??= true;
    }
    update();
  }

  void show(StoreFilter value) {
    filter = value;
    update();
  }

  void searchFor(String value) {
    search = value;
    update();
  }

  Future<void> setSubscription(Store store, {required bool active, String? validTo}) async {
    await api.post(['stores', store.id, 'subscription'], {'active': active, 'valid_to': validTo});
    await refreshStores();
  }

  /// Returns what the store needs for its first login.
  Future<({String login, String username})> createStore(Map<String, dynamic> values) async {
    final result = await api.post(['stores'], values);
    await refreshStores();
    return (login: '${result['login']}', username: '${result['username']}');
  }

  Future<StoreDetails> details(String storeId) async =>
      StoreDetails.fromJson(await api.get(['stores', storeId]));

  Future<List<PanelAction>> actions() async =>
      [for (final row in await api.get(['actions'])) PanelAction.fromJson(row)];

  Future<void> editBranch(String storeId, String branchId, Map<String, dynamic> values) =>
      api.post(['stores', storeId, 'branches', branchId], values);

  Future<void> repair(String storeId, String branchId, String repair) =>
      api.post(['stores', storeId, 'branches', branchId, 'repair'], {'repair': repair});

  Future<void> setPassword(String storeId, String employeeId, String password) =>
      api.post(['stores', storeId, 'employees', employeeId, 'password'], {'password': password});
}
