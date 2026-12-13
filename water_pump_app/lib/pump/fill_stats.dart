import 'models.dart';

/// How long a complete fill usually takes, or null until there is enough
/// history to say.
///
/// Looks at the ten most recent fills the user ended themselves; fills cut
/// short by the safety limit or a power cut say nothing about a full tank,
/// and neither do runs of under a minute.
Duration? typicalFill(List<FillSession> newestFirst) {
  final seconds =
      newestFirst
          .where(
            (session) =>
                session.end == FillEnd.user &&
                session.duration >= const Duration(minutes: 1),
          )
          .take(10)
          .map((session) => session.duration.inSeconds)
          .toList()
        ..sort();
  if (seconds.length < 3) return null;
  final middle = seconds.length ~/ 2;
  final median = seconds.length.isOdd
      ? seconds[middle]
      : (seconds[middle - 1] + seconds[middle]) ~/ 2;
  return Duration(seconds: median);
}
