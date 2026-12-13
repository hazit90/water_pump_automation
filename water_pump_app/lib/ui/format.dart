/// A running clock: `7:05`, `12:34`, `1:02:03`.
String clockText(Duration d) {
  final seconds = (d.inSeconds % 60).toString().padLeft(2, '0');
  if (d.inHours == 0) return '${d.inMinutes}:$seconds';
  final minutes = (d.inMinutes % 60).toString().padLeft(2, '0');
  return '${d.inHours}:$minutes:$seconds';
}

/// A length of time in words: `45 s`, `12 min`, `12 min 34 s`, `1 h 5 min`.
///
/// With [rounded], seconds are dropped once there is at least a minute.
String durationText(Duration d, {bool rounded = false}) {
  if (d.inMinutes == 0) return '${d.inSeconds} s';
  if (rounded) d = Duration(minutes: (d.inSeconds / 60).round());
  final hours = d.inHours;
  final minutes = d.inMinutes % 60;
  final seconds = d.inSeconds % 60;
  return [
    if (hours > 0) '$hours h',
    if (minutes > 0) '$minutes min',
    if (hours == 0 && seconds > 0) '$seconds s',
  ].join(' ');
}

/// The length of time to put after "within": `a minute`, `17 min`,
/// `1 h 5 min`. Rounded up to whole minutes, so that the claim holds.
String withinText(Duration d) {
  if (d <= const Duration(minutes: 1)) return 'a minute';
  return durationText(Duration(minutes: (d.inSeconds / 60).ceil()));
}

const _weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _months = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
];

/// When something happened, relative to [now]: `Today, 18:20`,
/// `Yesterday, 07:05`, `Mon 7 Dec, 18:20`.
String whenText(DateTime when, DateTime now) {
  final time =
      '${when.hour.toString().padLeft(2, '0')}:'
      '${when.minute.toString().padLeft(2, '0')}';
  final daysAgo = DateTime(
    now.year,
    now.month,
    now.day,
  ).difference(DateTime(when.year, when.month, when.day)).inDays;
  if (daysAgo == 0) return 'Today, $time';
  if (daysAgo == 1) return 'Yesterday, $time';
  return '${_weekdays[when.weekday - 1]} ${when.day} '
      '${_months[when.month - 1]}, $time';
}
