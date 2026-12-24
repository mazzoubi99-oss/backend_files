import 'format.dart';

/// The value the applications read as a subscription without an end.
const openEnded = 111;

const storeTypes = {'1': 'مطعم', '2': 'متجر', 'apparel': 'ملابس وأحذية'};

const invoiceTypes = {
  '1': 'مكتملة', '2': 'معلّقة', '3': 'ملغاة', '4': 'ذمم', '5': 'توصيل', '6': 'كريم',
  '7': 'طلبات', '8': 'فيزا', '9': 'كليك', '10': 'سفري معلّق', '11': 'مرتجع',
};

/// What each repair does, in the words shown before it runs.
const repairs = {
  'settings': ('إنشاء الإعدادات', 'بننشئ إعدادات الفرع من آخر أرقام فواتيره، وبنبعثها لجهازه.'),
  'invoice_counter': (
    'تصحيح العدّاد',
    'بنرفع عدّاد الفواتير لبعد آخر رقم مستخدم، وبنبعثه لجهاز الفرع.'
  ),
  'permissions': (
    'إعطاء صلاحية كاشير',
    'بنعطي هالموظفين صلاحية الكاشير الأساسية، وبتقدر توسّعها من التطبيق.'
  ),
  'resend': (
    'إعادة إرسال البيانات',
    'بنبعث بيانات الفرع والموظفين والصلاحيات من الكلاود لجهاز الفرع. أي تعديل عليها عمله الجهاز '
        'ولسا ما وصل الكلاود بينكتب فوقه. الفواتير والمخزون ما بتتأثر.'
  ),
};

enum Tone { ok, warn, bad, idle }

enum BranchState {
  problem('حركات عالقة', Tone.bad),
  late('متأخر', Tone.warn),
  offline('غير متصل', Tone.warn),
  ok('المزامنة سليمة', Tone.ok),
  unknown('ما وصل منه شي بعد', Tone.idle);

  const BranchState(this.label, this.tone);
  final String label;
  final Tone tone;
}

enum SubscriptionState {
  active('فعّال', Tone.ok),
  suspended('موقوف', Tone.bad),
  expired('منتهي', Tone.bad);

  const SubscriptionState(this.label, this.tone);
  final String label;
  final Tone tone;
}

List<T> _list<T>(dynamic rows, T Function(Map<String, dynamic>) read) =>
    [for (final row in rows as List? ?? const []) read(row as Map<String, dynamic>)];

class Subscription {
  const Subscription(this.state, this.validTo);
  final SubscriptionState state;
  final int? validTo;

  String get term => validTo == null || validTo == openEnded
      ? 'مفتوح'
      : 'لغاية ${formatDay(validTo!)}';
}

class Branch {
  Branch.fromJson(Map<String, dynamic> json)
      : id = json['id'],
        name = (json['name'] ?? '') == '' ? json['id'] : json['name'],
        type = json['type'],
        state = BranchState.values.asNameMap()[json['state']] ?? BranchState.unknown,
        problems = _list(json['problems'], (row) => (at: row['at'] as int?, text: '${row['text']}')),
        waitingUpload = json['waiting_upload'] ?? 0,
        waitingDownload = json['waiting_download'] ?? 0,
        lastSeen = json['last_seen'],
        lastInvoice = json['last_invoice'],
        invoicesToday = json['invoices_today'] ?? 0,
        device = json['device'] == null
            ? null
            : Subscription(SubscriptionState.values.byName(json['device']['state']),
                json['device']['valid_to']),
        appliedAt = json['device']?['applied_at'] ?? 0;

  final String id, name;
  final String? type;
  final BranchState state;
  final List<({int? at, String text})> problems;
  final int waitingUpload, waitingDownload, invoicesToday, appliedAt;
  final int? lastSeen, lastInvoice;

  /// The subscription as the branch's own device holds it, once it reports.
  final Subscription? device;
}

class Store {
  Store.fromJson(Map<String, dynamic> json)
      : id = json['id'],
        name = json['name'] == '' ? json['id'] : json['name'],
        phone = json['phone'],
        email = json['email'],
        setAt = json['set_at'],
        _cloud = Subscription(
            SubscriptionState.values.byName(json['subscription']), json['valid_to']),
        branches = _list(json['branches'], Branch.fromJson);

  final String id, name, phone, email;

  /// When the panel last set the subscription, or null if it never did.
  final int? setAt;
  final Subscription _cloud;
  final List<Branch> branches;

  /// A store the panel never touched follows the date saved on its own devices.
  Subscription? get subscription =>
      setAt != null ? _cloud : branches.map((branch) => branch.device).nonNulls.firstOrNull;

  bool get isStopped =>
      subscription != null && subscription!.state != SubscriptionState.active;

  /// The last subscription change has not reached this branch's device.
  bool isPending(Branch branch) =>
      setAt != null && branch.device != null && branch.appliedAt < setAt!;

  bool matches(String words) => [name, phone, email, id, for (final b in branches) b.name]
      .any((text) => text.toLowerCase().contains(words));
}

class BranchDetails {
  BranchDetails.fromJson(Map<String, dynamic> json)
      : id = json['id'],
        name = json['name'] ?? '',
        phone = json['phone'] ?? '',
        type = json['type'],
        days = _list(json['days'], (row) => (day: row['day'] as String, count: row['count'] as int)),
        sessions = _list(json['sessions'],
            (row) => (employee: '${row['employee'] ?? ''}', since: row['since'] as int?)),
        checks = _list(json['checks'],
            (row) => (repair: row['repair'] as String, text: row['text'] as String)),
        invoices = _list(json['invoices'], (row) => (
              billNo: '${row['bill_no'] ?? ''}',
              at: row['at'] as int?,
              employee: '${row['employee'] ?? ''}',
              amount: num.tryParse('${row['amount']}') ?? 0,
              type: invoiceTypes[row['type']] ?? '',
            ));

  final String id, name, phone;
  final String? type;
  final List<({String day, int count})> days;
  final List<({String employee, int? since})> sessions;
  final List<({String repair, String text})> checks;
  final List<({String billNo, int? at, String employee, num amount, String type})> invoices;
}

class Employee {
  Employee.fromJson(Map<String, dynamic> json)
      : id = json['id'],
        username = json['username'] ?? '',
        name = (json['name'] ?? '') == '' ? json['username'] ?? '' : json['name'],
        branchId = json['branch_id'] ?? '',
        admin = json['admin'] == true;

  final String id, username, name, branchId;
  final bool admin;
}

class StoreDetails {
  StoreDetails.fromJson(Map<String, dynamic> json)
      : branches = _list(json['branches'], BranchDetails.fromJson),
        employees = _list(json['employees'], Employee.fromJson);

  final List<BranchDetails> branches;
  final List<Employee> employees;
}

class PanelAction {
  PanelAction.fromJson(Map<String, dynamic> json)
      : at = json['created_at'],
        store = json['store'] ?? json['details']['name'] ?? '',
        text = _describe(json['action'], json['details']);

  final int at;
  final String store, text;

  static String _describe(String action, Map<String, dynamic> details) {
    String term() => Subscription(SubscriptionState.active, details['valid_to']).term;
    return switch (action) {
      'create' => 'إنشاء المتجر، الفرع ${details['branch']}، الاشتراك ${term()}',
      'repair' => '${repairs[details['repair']]?.$1 ?? 'إصلاح'}: ${details['branch']}',
      'password' => 'كلمة مرور جديدة للموظف ${details['employee']}',
      'branch' => 'تعديل الفرع: ${details['branch']}',
      _ => details['active'] == true ? 'تفعيل، الاشتراك ${term()}' : 'إيقاف المتجر',
    };
  }
}
