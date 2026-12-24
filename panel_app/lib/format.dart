String _two(int value) => value.toString().padLeft(2, '0');

/// Jordan's clock, whatever zone this computer uses.
DateTime jordanTime(int ms) =>
    DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).add(const Duration(hours: 3));

String isoDay(DateTime day) => '${day.year}-${_two(day.month)}-${_two(day.day)}';
String formatDay(int ms) => isoDay(jordanTime(ms));

String formatMoment(int ms) {
  final time = jordanTime(ms);
  return '${isoDay(time)} ${_two(time.hour)}:${_two(time.minute)}';
}

String formatAgo(int? ms, int now) {
  if (ms == null) return 'لا يوجد';
  final minutes = (now - ms) ~/ 60000;
  if (minutes < 2) return 'الآن';
  if (minutes < 60) return 'قبل $minutes دقيقة';
  if (minutes < 48 * 60) return 'قبل ${minutes ~/ 60} ساعة';
  return formatDay(ms);
}
