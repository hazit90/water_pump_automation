import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../pump/fill_store.dart';
import '../pump/home_wifi.dart';
import '../pump/models.dart';
import '../pump/ios_hotspot.dart';
import '../pump/pump_controller.dart';
import 'format.dart';
import 'tank_dial.dart';
import 'wifi_setup.dart';

const _stopRed = Color(0xFFFF453A);

// The measurements of the page. The number of history rows is worked out
// from these, so the layout below must stick to them.
const _maxWidth = 440.0;
const _sidePadding = 24.0;
const _topPadding = 20.0;
const _bottomPadding = 16.0;
const _dialSize = 232.0;
const _gap = 28.0;
const _headlineGap = 6.0;
const _buttonHeight = 54.0;
const _historyGap = 24.0;
const _historyTitleGap = 8.0;
const _historyRowPadding = 11.0;
const _dividerHeight = 1.0;
const _otherPumpButtonHeight = 44.0;
const _limitTopGap = 6.0;
const _limitPadding = 8.0;
const _limitIconSize = 16.0;
const _maxHistoryRows = 4;

/// The whole app: one screen that shows the pump and one button to work it.
class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    required this.controller,
    this.clock,
    this.wifiName = currentWifiName,
  });

  final PumpController controller;

  /// Says which Wi-Fi network this device is on, for offering the pump the
  /// same one.
  final WifiNameLookup wifiName;

  /// The current time, for "Today" and "Yesterday" in the history.
  final DateTime Function()? clock;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  Timer? _seconds;
  Timer? _wifiOffer;
  var _wifiOffering = false;
  var _wifiOpen = false;

  PumpController get _pump => widget.controller;

  @override
  void initState() {
    super.initState();
    _pump.addListener(_refresh);
    _pump.finder.hotspot?.addListener(_refresh);
    // The pump reports once a second; the clock on screen should not wait.
    _seconds = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (_pump.phase == PumpPhase.filling) _refresh();
    });
  }

  @override
  void dispose() {
    _seconds?.cancel();
    _wifiOffer?.cancel();
    _pump.removeListener(_refresh);
    _pump.finder.hotspot?.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    setState(() {});
    _offerWifi();
  }

  /// Asks, once for a pump, whether it should join the home Wi-Fi.
  ///
  /// The question waits a moment after the pump is first seen ready, so that
  /// it arrives after the screen has settled and not on top of the news that
  /// the pump is connected. It also waits for the pump's list of networks,
  /// which takes a few seconds to gather: asked for now, the list is there
  /// when the sheet comes up, and nobody watches a spinner.
  void _offerWifi() {
    if (!_pump.wifiOffer || _wifiOpen || _wifiOffering) return;
    _wifiOffering = true;
    final networks = _pump.wifiNetworks().then<void>(
      (_) {},
      onError: (Object _) {}, // The sheet asks again, and says so if it fails.
    );
    _wifiOffer = Timer(const Duration(milliseconds: 900), () async {
      await networks;
      _wifiOffering = false;
      // Not over a menu or a question that is already up.
      if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
      if (_pump.wifiOffer) unawaited(_openWifi(offered: true));
    });
  }

  Future<void> _openWifi({bool offered = false}) async {
    if (_wifiOpen) return;
    _wifiOpen = true;
    try {
      await showWifiSetup(
        context,
        _pump,
        offered: offered,
        lookup: widget.wifiName,
      );
    } finally {
      _wifiOpen = false;
    }
  }

  Future<void> _menuAction(_MenuAction action) async {
    switch (action) {
      case _MenuAction.wifi:
        await _openWifi();
      case _MenuAction.disconnect:
        await _pump.disconnect();
      case _MenuAction.unpair:
        await _confirmUnpair();
    }
  }

  Future<void> _confirmUnpair() async {
    final forget = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Unpair this phone?'),
        content: const Text(
          'The controller will forget this phone, and this phone will forget '
          'the controller. To use it again, pair it like a new phone with the '
          'phone held close.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Unpair'),
          ),
        ],
      ),
    );
    if (forget != true || !mounted) return;
    try {
      await _pump.unpair();
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text("This phone couldn't forget the pump. Try again."),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final filling = _pump.phase == PumpPhase.filling;
    final onMac = defaultTargetPlatform == TargetPlatform.macOS;
    final words = _Words.of(_pump, onMac: onMac);
    // On macOS the content runs under the title bar; keep clear of it.
    final hotspot = _pump.finder.hotspot;
    final titleBar = onMac
        ? 28.0
        : hotspot == null
        ? 0.0
        : 48.0;
    if (hotspot != null && hotspot.choices.isNotEmpty) {
      return Scaffold(
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.bluetooth,
                    size: 52,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(height: 20),
                  Text(
                    'Choose your pump',
                    style: theme.textTheme.headlineSmall,
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    'Select the pump you want to use. This iPhone will remember your choice.',
                    textAlign: TextAlign.center,
                  ),
                  if (hotspot.stalePairing case final stale?) ...[
                    const SizedBox(height: 16),
                    Text(
                      _forgetPairing(stale),
                      textAlign: TextAlign.center,
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                  ] else if (hotspot.lastError case final error?) ...[
                    const SizedBox(height: 16),
                    Text(
                      "That didn't connect: $error",
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                  const SizedBox(height: 24),
                  for (final name in hotspot.choices)
                    ListTile(
                      title: Text(name),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => hotspot.select(name),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    }
    final headlineStyle = theme.textTheme.headlineSmall?.copyWith(
      fontWeight: FontWeight.w600,
    );
    final detailStyle = theme.textTheme.bodyLarge?.copyWith(
      color: words.isProblem
          ? theme.colorScheme.error
          : theme.colorScheme.onSurfaceVariant,
    );

    return Scaffold(
      body: SafeArea(
        child: Stack(
          children: [
            LayoutBuilder(
              builder: (context, box) {
                final rows = _historyRows(
                  context,
                  height: box.maxHeight - titleBar,
                  width: math.min(box.maxWidth, _maxWidth) - 2 * _sidePadding,
                  words: words,
                  headlineStyle: headlineStyle,
                  detailStyle: detailStyle,
                );
                // The page is as tall as the window when everything fits, and
                // scrolls when it does not. The width is capped outside the
                // height measurement so that text is measured at the width it
                // is then laid out at.
                return SingleChildScrollView(
                  child: Center(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: _maxWidth,
                        minHeight: box.maxHeight,
                      ),
                      child: IntrinsicHeight(
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(
                            _sidePadding,
                            (onMac ? titleBar : 0) + _topPadding,
                            _sidePadding,
                            _bottomPadding,
                          ),
                          child: Column(
                            children: [
                              if (hotspot != null)
                                SizedBox(
                                  height: titleBar,
                                  child: Center(
                                    child: _Connection(
                                      pump: _pump,
                                      hotspot: hotspot,
                                    ),
                                  ),
                                ),
                              const Spacer(),
                              TankDial(
                                size: _dialSize,
                                level: _level(),
                                flowing: filling && !_pump.contactLost,
                                enabled:
                                    _pump.phase != PumpPhase.searching &&
                                    !_pump.contactLost,
                                child: _dialContent(theme),
                              ),
                              const SizedBox(height: _gap),
                              // Read out when it changes: this is where a
                              // safety stop or lost contact is reported.
                              Semantics(
                                container: true,
                                liveRegion: true,
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      words.headline,
                                      textAlign: TextAlign.center,
                                      style: headlineStyle,
                                    ),
                                    const SizedBox(height: _headlineGap),
                                    Text(
                                      words.detail,
                                      textAlign: TextAlign.center,
                                      style: detailStyle,
                                    ),
                                  ],
                                ),
                              ),
                              if (words.offerOtherPump)
                                SizedBox(
                                  height: _otherPumpButtonHeight,
                                  child: Center(
                                    child: TextButton(
                                      onPressed: _pump.useOtherPump,
                                      child: const Text('Use that one'),
                                    ),
                                  ),
                                ),
                              if (words.offerConnect)
                                SizedBox(
                                  height: _otherPumpButtonHeight,
                                  child: Center(
                                    child: TextButton.icon(
                                      onPressed: _pump.forgetting
                                          ? null
                                          : _pump.connect,
                                      icon: Icon(
                                        _pump.paired
                                            ? Icons.bluetooth_connected
                                            : Icons.add_link,
                                      ),
                                      label: Text(
                                        _pump.paired
                                            ? 'Connect'
                                            : 'Pair this phone',
                                      ),
                                    ),
                                  ),
                                ),
                              const SizedBox(height: _gap),
                              _ActionButton(pump: _pump),
                              const Spacer(),
                              const SizedBox(height: _historyGap),
                              _RecentFills(
                                fills: _pump.history.take(rows).toList(),
                                now: (widget.clock ?? DateTime.now)(),
                              ),
                              _SafetyLimitButton(pump: _pump),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
            Positioned(
              top: (onMac ? titleBar : 0) + 2,
              right: 4,
              child: _PumpMenu(pump: _pump, onSelected: _menuAction),
            ),
          ],
        ),
      ),
    );
  }

  /// How many recent fills there is room for under everything else, so the
  /// button and the safety limit stay on screen without scrolling.
  ///
  /// The detail line is counted as two lines even when it is shorter, so
  /// the list does not grow and shrink as the pump goes about its business.
  int _historyRows(
    BuildContext context, {
    required double height,
    required double width,
    required _Words words,
    required TextStyle? headlineStyle,
    required TextStyle? detailStyle,
  }) {
    final most = math.min(_pump.history.length, _maxHistoryRows);
    if (most == 0) return 0;
    final text = Theme.of(context).textTheme;
    double line(TextStyle? style) => _textHeight(context, ' ', style);

    final headline = _textHeight(context, words.headline, headlineStyle, width);
    final detail = math.max(
      _textHeight(context, words.detail, detailStyle, width),
      2 * line(detailStyle),
    );
    final limitControl =
        _limitTopGap +
        2 * _limitPadding +
        math.max(line(text.bodySmall), _limitIconSize);
    final taken =
        _topPadding +
        _dialSize +
        _gap +
        headline +
        _headlineGap +
        detail +
        (words.offerOtherPump || words.offerConnect
            ? _otherPumpButtonHeight
            : 0) +
        _gap +
        _buttonHeight +
        _historyGap +
        limitControl +
        _bottomPadding;
    final title = line(text.titleSmall) + _historyTitleGap;
    final row =
        math.max(line(text.bodyMedium), line(text.bodySmall)) +
        2 * _historyRowPadding;
    // n rows and the dividers between them must fit in what is left.
    final room = height - taken - title + _dividerHeight;
    return (room / (row + _dividerHeight)).floor().clamp(0, most);
  }

  /// How tall [text] comes out in [style] when wrapped at [width].
  static double _textHeight(
    BuildContext context,
    String text,
    TextStyle? style, [
    double width = double.infinity,
  ]) {
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: DefaultTextStyle.of(context).style.merge(style),
      ),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout(maxWidth: math.max(0, width));
    final height = painter.height;
    painter.dispose();
    return height;
  }

  /// How full the dial looks. With a usual fill time to go by it tracks real
  /// progress; without one it rises ever more slowly and never claims "full".
  double _level() {
    const empty = 0.14, full = 0.86;
    if (_pump.phase != PumpPhase.filling) return empty;
    final seconds = _pump.elapsed.inMilliseconds / 1000;
    final typical = _pump.typical;
    final progress = typical == null
        ? 1 - math.exp(-seconds / 600)
        : math.min(1.0, seconds / typical.inSeconds);
    return empty + (full - empty) * progress;
  }

  Widget _dialContent(ThemeData theme) {
    switch (_pump.phase) {
      case PumpPhase.searching:
        if (_pump.offline) {
          // Nothing is being searched for: the user left, on purpose.
          return Icon(
            _pump.paired ? Icons.link_off : Icons.bluetooth_disabled,
            size: 52,
            color: theme.colorScheme.outline,
          );
        }
        if (_pump.finder.hotspot?.value == HotspotState.needsPairing) {
          return const Icon(Icons.bluetooth_searching, size: 52);
        }
        return SizedBox.square(
          dimension: 22,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: theme.colorScheme.outline,
            semanticsLabel: 'Looking for the pump',
          ),
        );
      case PumpPhase.ready:
        return Icon(
          Icons.water_drop_rounded,
          size: 56,
          color: theme.colorScheme.primary,
        );
      case PumpPhase.filling:
        // Out of contact the number is only an estimate, and looks it.
        final estimated = _pump.contactLost;
        return Semantics(
          label: estimated ? 'Fill time, estimated' : 'Fill time',
          value: durationText(_pump.elapsed),
          child: ExcludeSemantics(
            child: Text(
              clockText(_pump.elapsed),
              style: theme.textTheme.displayLarge?.copyWith(
                fontWeight: FontWeight.w300,
                fontFeatures: const [FontFeature.tabularFigures()],
                color: estimated
                    ? theme.colorScheme.onSurface.withValues(alpha: 0.38)
                    : null,
              ),
            ),
          ),
        );
    }
  }
}

/// What to do when iOS still holds a Bluetooth pairing that the controller
/// called [name] has lost. Only the person can remove it, in Settings.
String _forgetPairing(String name) =>
    'This iPhone has an old Bluetooth pairing with $name. '
    'Open Settings > Bluetooth, tap the ⓘ beside $name and choose '
    'Forget This Device. Then come back and try again.';

/// The two lines under the dial, for whatever state the pump is in. They
/// only ever say what the app can know.
class _Words {
  const _Words(
    this.headline,
    this.detail, {
    this.isProblem = false,
    this.offerOtherPump = false,
    this.offerConnect = false,
  });

  factory _Words.of(PumpController pump, {required bool onMac}) {
    final words = _Words._forState(pump, onMac: onMac);
    final problem = pump.problem;
    // Searching, lost contact and stopping have more pressing things to say.
    if (problem == null ||
        pump.phase == PumpPhase.searching ||
        pump.contactLost ||
        pump.stopping) {
      return words;
    }
    return _Words(words.headline, problem, isProblem: true);
  }

  factory _Words._forState(PumpController pump, {required bool onMac}) {
    final limit = durationText(pump.limit);
    if (pump.offline) {
      if (pump.phase == PumpPhase.filling) {
        return _Words(
          'Disconnected while filling',
          pump.remaining > Duration.zero
              ? 'If it keeps running, it stops by itself within '
                    '${withinText(pump.remaining)}.'
              : 'The pump should have stopped by itself by now.',
        );
      }
      return pump.paired
          ? const _Words(
              'Disconnected',
              'Tap Connect to use the pump again.',
              offerConnect: true,
            )
          : const _Words(
              'Not paired',
              'Tap Pair this phone, then hold it beside the controller.',
              offerConnect: true,
            );
    }
    switch (pump.phase) {
      case PumpPhase.searching:
        const headline = 'Looking for the pump';
        if (pump.startUnconfirmed) {
          return _Words(
            headline,
            "Can't tell whether the pump started. "
            'If it did, it stops by itself after $limit.',
          );
        }
        if (pump.otherPumpFound) {
          return const _Words(
            headline,
            'A different pump controller answered on this network.',
            offerOtherPump: true,
          );
        }
        if (pump.finder.hotspot case final hotspot?) {
          if (hotspot.stalePairing case final stale?) {
            return _Words(
              'Forget the old pairing',
              _forgetPairing(stale),
              isProblem: true,
            );
          }
          if (hotspot.step == 'locked') {
            return const _Words(
              'Not pairing right now',
              'The controller is not accepting a new phone. Keep your phone close and wait for its next pairing window.',
            );
          }
          if (hotspot.step == 'waiting') {
            return const _Words(
              'Waiting to pair',
              'Keep your phone close to the controller. It offers a pairing window every few seconds.',
            );
          }
          if (hotspot.step == 'near') {
            return const _Words(
              'Bring your phone closer',
              'Hold it beside the controller until the connection is ready.',
            );
          }
          if (hotspot.step == 'hold') {
            return const _Words(
              'Hold still',
              'Your pump is checking the connection.',
            );
          }
          return switch (hotspot.value) {
            HotspotState.joining => const _Words(
              'Joining pump Wi-Fi',
              'Approve the temporary connection if iOS asks.',
            ),
            HotspotState.verifying => const _Words(
              'Checking the pump',
              'Waiting for the controller to answer.',
            ),
            HotspotState.declined || HotspotState.failed => const _Words(
              headline,
              'Move closer for Bluetooth or try pump Wi-Fi again. Allow Local Network access in Settings.',
            ),
            HotspotState.needsPairing => _Words(
              'Connect your pump',
              'Turn on Bluetooth and hold your phone beside the pump controller.',
            ),
            _ => const _Words(
              headline,
              'Keep the controller powered on. Allow Bluetooth access if asked.',
            ),
          };
        }
        if (pump.searchingLong) {
          return _Words(
            headline,
            onMac
                ? 'Turn on Bluetooth and allow Water Pump in System Settings > Privacy & Security > Bluetooth.'
                : 'Turn on Bluetooth and allow nearby devices. You can also join the pump Wi-Fi and open 192.168.4.1.',
          );
        }
        return const _Words(
          headline,
          "Searching nearby over Bluetooth and Wi-Fi.",
        );

      case PumpPhase.filling:
        if (pump.stopping) {
          return _Words(
            'Stopping',
            pump.stopFailing
                ? "Can't reach the pump to stop it. Still trying. "
                      'If it keeps running, it stops by itself within '
                      '${withinText(pump.remaining)}.'
                : 'Telling the pump to stop.',
          );
        }
        if (pump.contactLost) {
          return _Words(
            'Lost contact with the pump',
            'If it is still running, it stops by itself within '
                '${withinText(pump.remaining)}.',
          );
        }
        final typical = pump.typical;
        if (typical == null || typical >= pump.limit) {
          return _Words('Filling', 'Stops by itself after $limit.');
        }
        final left = typical - pump.elapsed;
        if (left > const Duration(seconds: 90)) {
          return _Words(
            'Filling',
            'About ${durationText(left, rounded: true)} left.',
          );
        }
        return _Words(
          'Filling',
          left > Duration.zero ? 'Almost full.' : 'Usually full by now.',
        );

      case PumpPhase.ready:
        final words = _Words._ready(pump);
        return pump.checking
            ? _Words(words.headline, 'Checking with the pump.')
            : words;
    }
  }

  factory _Words._ready(PumpController pump) {
    final finished = pump.justFinished;
    if (finished != null) {
      final ran = durationText(finished.duration);
      return switch (finished.end) {
        FillEnd.user => _Words('Filled for $ran', 'The pump is off.'),
        FillEnd.limit => _Words(
          'Stopped by the safety limit',
          'The pump ran for $ran. Check the tank before starting again.',
        ),
        FillEnd.power => const _Words(
          'The pump lost power',
          'It is off now, and stays off until you start it.',
        ),
      };
    }
    final typical = pump.typical;
    if (typical != null && typical < pump.limit) {
      return _Words(
        'Ready',
        'A fill usually takes about ${durationText(typical, rounded: true)}.',
      );
    }
    return _Words(
      'Ready',
      'It stops by itself after ${durationText(pump.limit)}.',
    );
  }

  final String headline;
  final String detail;

  /// Whether [detail] reports something that went wrong.
  final bool isProblem;

  /// Whether to offer switching to the other pump controller that answered.
  final bool offerOtherPump;

  /// Whether to offer connecting to the pump again after a disconnect.
  final bool offerConnect;
}

enum _MenuAction { wifi, disconnect, unpair }

/// What the app may do to its relationship with the pump: leave it for now,
/// or forget it altogether.
class _PumpMenu extends StatelessWidget {
  const _PumpMenu({required this.pump, required this.onSelected});

  final PumpController pump;
  final ValueChanged<_MenuAction> onSelected;

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<_MenuAction>(
      tooltip: 'Pump settings',
      icon: const Icon(Icons.more_horiz),
      onSelected: onSelected,
      itemBuilder: (context) => [
        // Only a controller that can join a home network has this.
        if (pump.wifi case final wifi?)
          PopupMenuItem(
            value: _MenuAction.wifi,
            enabled: pump.canSetUpWifi && !pump.forgetting,
            child: Row(
              children: [
                const Icon(Icons.wifi, size: 20),
                const SizedBox(width: 12),
                Flexible(
                  child: Text(
                    wifi.configured ? 'Wi-Fi: ${wifi.name}' : 'Add to Wi-Fi…',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        PopupMenuItem(
          value: _MenuAction.disconnect,
          enabled: pump.connected && !pump.forgetting,
          child: const Row(
            children: [
              Icon(Icons.link_off, size: 20),
              SizedBox(width: 12),
              Text('Disconnect'),
            ],
          ),
        ),
        PopupMenuItem(
          value: _MenuAction.unpair,
          enabled: pump.paired && !pump.forgetting,
          child: const Row(
            children: [
              Icon(Icons.delete_outline, size: 20),
              SizedBox(width: 12),
              Text('Unpair this phone'),
            ],
          ),
        ),
      ],
    );
  }
}

class _ActionButton extends StatelessWidget {
  const _ActionButton({required this.pump});

  final PumpController pump;

  @override
  Widget build(BuildContext context) {
    final filling = pump.phase == PumpPhase.filling;
    final label = pump.stopping
        ? 'Stopping…'
        : pump.starting
        ? 'Starting…'
        : filling
        ? 'Stop'
        : 'Start filling';
    return SizedBox(
      width: 220,
      height: _buttonHeight,
      child: FilledButton(
        style: FilledButton.styleFrom(
          backgroundColor: filling ? _stopRed : null,
          foregroundColor: filling ? Colors.white : null,
          textStyle: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
          shape: const StadiumBorder(),
        ),
        // Dead while a request is under way, and for a moment after the
        // pump has switched, so a second click cannot undo the first.
        onPressed: !pump.canCommand
            ? null
            : filling
            ? pump.stopFill
            : pump.startFill,
        child: Text(label),
      ),
    );
  }
}

class _RecentFills extends StatelessWidget {
  const _RecentFills({required this.fills, required this.now});

  final List<FillSession> fills;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    if (fills.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final quiet = theme.textTheme.bodyMedium?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: _historyTitleGap),
          child: Text(
            'Recent fills',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleSmall,
          ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            children: [
              for (final (index, fill) in fills.indexed) ...[
                if (index > 0)
                  Divider(
                    height: _dividerHeight,
                    indent: 16,
                    color: theme.colorScheme.outlineVariant.withValues(
                      alpha: 0.5,
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: _historyRowPadding,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          // A fill the pump has no time for is listed
                          // without one rather than with a guess.
                          fill.startedAt == null
                              ? 'Time not recorded'
                              : whenText(fill.startedAt!, now),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: quiet,
                        ),
                      ),
                      if (fill.end != FillEnd.user) ...[
                        Text(
                          fill.end == FillEnd.limit
                              ? 'safety stop'
                              : 'power cut',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.error,
                          ),
                        ),
                        const SizedBox(width: 10),
                      ],
                      Text(
                        durationText(fill.duration),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// Shows the safety limit and lets the user change it between fills.
class _SafetyLimitButton extends StatelessWidget {
  const _SafetyLimitButton({required this.pump});

  final PumpController pump;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    // Fixed once a fill has been asked for with it.
    final fixed =
        pump.phase == PumpPhase.filling ||
        pump.starting ||
        pump.startUnconfirmed;

    return Padding(
      padding: const EdgeInsets.only(top: _limitTopGap),
      child: PopupMenuButton<Duration>(
        enabled: !fixed,
        tooltip: 'Change the safety limit',
        initialValue: pump.limit,
        onSelected: pump.setSafetyLimit,
        itemBuilder: (context) => [
          for (final choice in FillStore.safetyLimits)
            PopupMenuItem(value: choice, child: Text(durationText(choice))),
        ],
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: _limitPadding,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.shield_outlined, size: 14, color: style?.color),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  'Safety stop after ${durationText(pump.limit)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: style,
                ),
              ),
              if (!fixed)
                Icon(
                  Icons.expand_more,
                  size: _limitIconSize,
                  color: style?.color,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Connection extends StatelessWidget {
  const _Connection({required this.pump, required this.hotspot});
  final PumpController pump;
  final IosHotspot hotspot;

  @override
  Widget build(BuildContext context) {
    if (pump.offline) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            pump.paired ? Icons.link_off : Icons.bluetooth_disabled,
            size: 18,
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              'Offline',
              style: Theme.of(context).textTheme.labelLarge,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      );
    }
    if (pump.usingHomeWifi) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.wifi, size: 18),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              'Wi-Fi',
              style: Theme.of(context).textTheme.labelLarge,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      );
    }
    if (hotspot.canRetry) {
      return TextButton.icon(
        onPressed: pump.retryWifi,
        icon: const Icon(Icons.wifi),
        label: const Text('Retry pump Wi-Fi'),
      );
    }
    final bluetooth = pump.usingBle;
    final text = bluetooth
        ? (hotspot.value == HotspotState.needsPairing
              ? (hotspot.backupIssue ?? 'Wi-Fi backup unavailable')
              : hotspot.backupId != null
              ? 'Bluetooth · Wi-Fi ready'
              : 'Bluetooth')
        : switch (hotspot.value) {
            HotspotState.connected => 'Pump Wi-Fi',
            HotspotState.joining ||
            HotspotState.verifying => 'Connecting to pump Wi-Fi',
            HotspotState.needsPairing => 'One-time setup',
            _ => 'Looking nearby',
          };
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          bluetooth || hotspot.value == HotspotState.idle
              ? Icons.bluetooth
              : Icons.wifi,
          size: 18,
        ),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            text,
            style: Theme.of(context).textTheme.labelLarge,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}
