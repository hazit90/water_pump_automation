import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../pump/home_wifi.dart';
import '../pump/pump_controller.dart';

const _green = Color(0xFF34C759);
const _buttonHeight = 50.0;
const _rowHeight = 48.0;
const _cardRadius = 14.0;

/// Brings up the sheet that puts the pump on the home Wi-Fi.
///
/// With [offered] the app is asking by itself, the first time it is
/// connected to a pump that has no network yet; the sheet then reads as a
/// question that "Not Now" answers. Opened from the menu it is the pump's
/// Wi-Fi setting.
///
/// Once the sheet has been up, the app does not bring it up by itself again
/// for this pump, however it was closed.
Future<void> showWifiSetup(
  BuildContext context,
  PumpController pump, {
  bool offered = false,
  WifiNameLookup lookup = currentWifiName,
}) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    constraints: const BoxConstraints(maxWidth: 440),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    builder: (context) => Padding(
      // Stays clear of the keyboard while the password is typed.
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: WifiSetupSheet(pump: pump, offered: offered, lookup: lookup),
    ),
  );
  await pump.wifiAnswered();
}

/// The colour of a group of rows or a field: a step lighter than the sheet
/// it sits on, in light and in dark.
Color _raised(ThemeData theme) => theme.brightness == Brightness.light
    ? theme.colorScheme.surfaceContainerLowest
    : theme.colorScheme.surfaceContainerHigh;

/// What this device is called in a sentence.
String get _thisDevice => switch (defaultTargetPlatform) {
  TargetPlatform.macOS => 'Mac',
  TargetPlatform.iOS => 'iPhone',
  _ => 'phone',
};

class WifiSetupSheet extends StatefulWidget {
  const WifiSetupSheet({
    super.key,
    required this.pump,
    required this.lookup,
    this.offered = false,
  });

  final PumpController pump;
  final WifiNameLookup lookup;
  final bool offered;

  @override
  State<WifiSetupSheet> createState() => _WifiSetupSheetState();
}

class _WifiSetupSheetState extends State<WifiSetupSheet> {
  final _password = TextEditingController();
  final _otherName = TextEditingController();
  final _passwordFocus = FocusNode();

  /// The networks the pump can hear. Null while it is still listening.
  List<WifiNetwork>? _networks;
  var _scanFailed = false;

  /// The network this device is on, when the system says.
  List<int>? _here;

  /// The network picked to join, by the person or on their behalf.
  WifiNetwork? _chosen;

  /// True once the person has looked at the list, after which the app stops
  /// picking for them.
  var _browsing = false;

  /// True while a network that is not in the list is being typed in.
  var _other = false;
  var _showPassword = false;
  var _joining = false;
  var _forgetting = false;
  var _done = false;
  String? _error;

  PumpController get _pump => widget.pump;

  @override
  void initState() {
    super.initState();
    _password.addListener(_changed);
    _otherName.addListener(_changed);
    unawaited(_look());
    unawaited(_findHere());
  }

  @override
  void dispose() {
    _password.dispose();
    _otherName.dispose();
    _passwordFocus.dispose();
    super.dispose();
  }

  /// What was typed last time the fields were looked at. Moving the cursor
  /// or the selection also counts as a change to a field, and must not wipe
  /// the message about what went wrong.
  var _typed = '';

  void _changed() {
    final typed = '${_otherName.text}\n${_password.text}';
    if (typed == _typed || !mounted) return;
    _typed = typed;
    setState(() => _error = null);
  }

  Future<void> _look({bool fresh = false}) async {
    setState(() {
      _networks = null;
      _scanFailed = false;
    });
    try {
      final networks = await _pump.wifiNetworks(fresh: fresh);
      if (!mounted) return;
      setState(() => _networks = networks);
    } catch (_) {
      if (!mounted) return;
      setState(() => _scanFailed = true);
    }
    _suggest();
  }

  Future<void> _findHere() async {
    final here = await widget.lookup();
    if (!mounted || here == null) return;
    setState(() => _here = here);
    _suggest();
  }

  /// Picks the network this device is on, if the pump can hear it too and
  /// the person has not started choosing for themselves.
  void _suggest() {
    final here = _here;
    final networks = _networks;
    if (!mounted ||
        here == null ||
        networks == null ||
        _browsing ||
        _other ||
        _joining ||
        _done ||
        _chosen != null) {
      return;
    }
    // Already where it should be: nothing to suggest.
    final wifi = _pump.wifi;
    if (wifi != null && wifi.configured && listEquals(wifi.ssid, here)) return;
    for (final network in networks) {
      if (network.isNamed(here)) return _choose(network);
    }
  }

  void _choose(WifiNetwork network) {
    setState(() {
      _chosen = network;
      _other = false;
      _error = null;
      _password.clear();
    });
    if (!network.open) _passwordFocus.requestFocus();
  }

  void _browse() {
    setState(() {
      _browsing = true;
      _chosen = null;
      _other = false;
      _error = null;
      _password.clear();
    });
  }

  bool get _suggested {
    final here = _here;
    final chosen = _chosen;
    return here != null && chosen != null && chosen.isNamed(here);
  }

  /// Whether what has been typed could be joined. A Wi-Fi password is at
  /// least eight characters, so nothing shorter is worth sending.
  bool get _canJoin {
    if (_joining) return false;
    final length = _password.text.length;
    if (_other) {
      return _otherName.text.trim().isNotEmpty && (length == 0 || length >= 8);
    }
    final chosen = _chosen;
    return chosen != null && (chosen.open || length >= 8);
  }

  Future<void> _join() async {
    if (!_canJoin) return;
    final ssid = _other
        ? Uint8List.fromList(utf8.encode(_otherName.text.trim()))
        : _chosen!.ssid;
    final name = wifiName(ssid);
    if (ssid.length > 32) {
      setState(() => _error = 'That network name is too long.');
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _joining = true;
      _error = null;
    });
    final outcome = await _pump.joinWifi(ssid, _password.text);
    if (!mounted) return;
    if (outcome == WifiJoin.joined) {
      setState(() {
        _joining = false;
        _done = true;
      });
      // Long enough to be read, short enough not to be waited for.
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      if (mounted) Navigator.of(context).maybePop();
      return;
    }
    setState(() {
      _joining = false;
      _error = switch (outcome) {
        WifiJoin.wrongPassword => "That password didn't work for “$name”.",
        WifiJoin.notFound =>
          'The pump can’t find “$name” from where it is. '
              'It can only join 2.4 GHz Wi-Fi.',
        WifiJoin.lostContact =>
          'Lost the Bluetooth connection to the pump. '
              'Stay near it and try again.',
        _ => 'The pump couldn’t join “$name”. Try again.',
      };
    });
    if (outcome == WifiJoin.wrongPassword) {
      _password.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _password.text.length,
      );
      _passwordFocus.requestFocus();
    }
  }

  Future<void> _forget() async {
    setState(() {
      _forgetting = true;
      _error = null;
    });
    final forgotten = await _pump.forgetWifi();
    if (!mounted) return;
    setState(() {
      _forgetting = false;
      if (!forgotten) {
        _error = 'Couldn’t reach the pump. Stay near it and try again.';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AnimatedSize(
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 20),
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 200),
          child: KeyedSubtree(
            key: ValueKey(_view),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: switch (_view) {
                _View.done => _doneView(theme),
                _View.join => _joinView(theme),
                _View.list => _listView(theme),
              },
            ),
          ),
        ),
      ),
    );
  }

  _View get _view => _done
      ? _View.done
      : _chosen != null || _other
      ? _View.join
      : _View.list;

  // What every view starts with: what this is, and why one would want it.

  List<Widget> _header(ThemeData theme, {IconData icon = Icons.wifi}) {
    final wifi = _pump.wifi;
    final String title;
    final String detail;
    if (widget.offered || wifi == null || !wifi.configured) {
      title = 'Add your pump to Wi-Fi';
      detail =
          'On your home network the pump works from anywhere your Wi-Fi '
          'reaches. Bluetooth keeps working without it.';
    } else {
      title = 'Pump Wi-Fi';
      detail = wifi.online
          ? 'Your pump is on “${wifi.name}”.'
          : 'Your pump is set up for “${wifi.name}” but is not on it right '
                'now.';
    }
    return [
      Center(
        child: Container(
          width: 56,
          height: 56,
          decoration: BoxDecoration(
            color: theme.colorScheme.primary.withValues(alpha: 0.12),
            shape: BoxShape.circle,
          ),
          child: Icon(icon, size: 30, color: theme.colorScheme.primary),
        ),
      ),
      const SizedBox(height: 14),
      Text(
        title,
        textAlign: TextAlign.center,
        style: theme.textTheme.titleLarge?.copyWith(
          fontWeight: FontWeight.w600,
        ),
      ),
      const SizedBox(height: 6),
      Text(
        detail,
        textAlign: TextAlign.center,
        style: theme.textTheme.bodyMedium?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
      const SizedBox(height: 20),
    ];
  }

  // The list: every network the pump can hear, to pick one from.

  List<Widget> _listView(ThemeData theme) {
    final networks = _networks;
    final wifi = _pump.wifi;
    final here = _here;
    final quiet = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final unheard =
        here != null &&
        networks != null &&
        networks.isNotEmpty &&
        !networks.any((network) => network.isNamed(here));
    return [
      ..._header(theme),
      if (_scanFailed) ...[
        Text(
          'Couldn’t reach the pump. Stay near it and try again.',
          textAlign: TextAlign.center,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.error,
          ),
        ),
        const SizedBox(height: 4),
        TextButton(
          onPressed: () => _look(fresh: true),
          child: const Text('Try Again'),
        ),
      ] else if (networks == null)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 18),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              SizedBox.square(
                dimension: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: theme.colorScheme.outline,
                ),
              ),
              const SizedBox(width: 10),
              Text('Looking for networks…', style: quiet),
            ],
          ),
        )
      else ...[
        if (unheard) ...[
          Text(
            'The pump can’t see “${wifiName(here)}”, the network this '
            '$_thisDevice is on. It can only join 2.4 GHz Wi-Fi.',
            textAlign: TextAlign.center,
            style: quiet,
          ),
          const SizedBox(height: 12),
        ],
        if (networks.isEmpty) ...[
          Text(
            'The pump can’t see any Wi-Fi networks from where it is.',
            textAlign: TextAlign.center,
            style: quiet,
          ),
          const SizedBox(height: 8),
        ],
        _Card(
          children: [
            for (final network in networks)
              _NetworkRow(
                network: network,
                current:
                    wifi != null &&
                    wifi.configured &&
                    network.isNamed(wifi.ssid),
                onTap: _forgetting ? null : () => _choose(network),
              ),
            _Row(
              onTap: _forgetting
                  ? null
                  : () => setState(() {
                      _browsing = true;
                      _other = true;
                      _error = null;
                    }),
              child: Text('Other…', style: theme.textTheme.bodyLarge),
            ),
          ],
        ),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            onPressed: _forgetting ? null : () => _look(fresh: true),
            icon: const Icon(Icons.refresh, size: 18),
            label: const Text('Look Again'),
          ),
        ),
      ],
      if (_error case final error?) ...[
        const SizedBox(height: 4),
        _ErrorText(error),
      ],
      if (wifi != null && wifi.configured && !widget.offered)
        TextButton(
          onPressed: _forgetting ? null : _forget,
          style: TextButton.styleFrom(foregroundColor: theme.colorScheme.error),
          child: Text(_forgetting ? 'Forgetting…' : 'Forget This Network'),
        ),
      if (widget.offered)
        TextButton(
          onPressed: () => Navigator.of(context).maybePop(),
          child: const Text('Not Now'),
        ),
    ];
  }

  // One network, and what it takes to join it.

  List<Widget> _joinView(ThemeData theme) {
    final chosen = _chosen;
    final open = chosen?.open ?? false;
    return [
      ..._header(theme),
      if (chosen != null)
        _Card(
          children: [
            _NetworkRow(
              network: chosen,
              caption: _suggested ? 'This $_thisDevice’s network' : null,
            ),
          ],
        )
      else
        TextField(
          controller: _otherName,
          enabled: !_joining,
          autofocus: true,
          autocorrect: false,
          enableSuggestions: false,
          textInputAction: TextInputAction.next,
          decoration: _fieldDecoration(theme, 'Network name'),
        ),
      if (!open) ...[
        const SizedBox(height: 10),
        TextField(
          controller: _password,
          focusNode: _passwordFocus,
          enabled: !_joining,
          autofocus: chosen != null,
          obscureText: !_showPassword,
          autocorrect: false,
          enableSuggestions: false,
          textInputAction: TextInputAction.join,
          onSubmitted: (_) => _join(),
          decoration: _fieldDecoration(theme, 'Password').copyWith(
            suffixIcon: IconButton(
              tooltip: _showPassword ? 'Hide password' : 'Show password',
              icon: Icon(
                _showPassword
                    ? Icons.visibility_off_outlined
                    : Icons.visibility_outlined,
                size: 20,
              ),
              onPressed: () => setState(() => _showPassword = !_showPassword),
            ),
          ),
        ),
      ],
      if (_error case final error?) ...[
        const SizedBox(height: 10),
        _ErrorText(error),
      ],
      const SizedBox(height: 16),
      SizedBox(
        height: _buttonHeight,
        child: FilledButton(
          style: FilledButton.styleFrom(
            textStyle: const TextStyle(
              fontSize: 17,
              fontWeight: FontWeight.w600,
            ),
            shape: const StadiumBorder(),
          ),
          onPressed: _canJoin ? _join : null,
          child: _joining
              ? Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: theme.colorScheme.onSurface.withValues(
                          alpha: 0.38,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    const Text('Joining…'),
                  ],
                )
              : const Text('Join'),
        ),
      ),
      const SizedBox(height: 4),
      TextButton(
        onPressed: _joining ? null : _browse,
        child: const Text('Choose Another Network'),
      ),
      if (widget.offered)
        TextButton(
          onPressed: _joining ? null : () => Navigator.of(context).maybePop(),
          child: const Text('Not Now'),
        ),
    ];
  }

  // The moment it worked.

  List<Widget> _doneView(ThemeData theme) {
    final wifi = _pump.wifi;
    return [
      const SizedBox(height: 8),
      Center(
        child: Container(
          width: 56,
          height: 56,
          decoration: BoxDecoration(
            color: _green.withValues(alpha: 0.14),
            shape: BoxShape.circle,
          ),
          child: const Icon(Icons.check_rounded, size: 32, color: _green),
        ),
      ),
      const SizedBox(height: 14),
      Semantics(
        liveRegion: true,
        child: Text(
          'Connected',
          textAlign: TextAlign.center,
          style: theme.textTheme.titleLarge?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      const SizedBox(height: 6),
      Text(
        wifi != null && wifi.configured
            ? 'Your pump is on “${wifi.name}”.'
            : 'Your pump is on your Wi-Fi.',
        textAlign: TextAlign.center,
        style: theme.textTheme.bodyMedium?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
      const SizedBox(height: 28),
    ];
  }

  InputDecoration _fieldDecoration(ThemeData theme, String hint) =>
      InputDecoration(
        hintText: hint,
        filled: true,
        fillColor: _raised(theme),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 14,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(_cardRadius),
          borderSide: BorderSide.none,
        ),
      );
}

enum _View { list, join, done }

class _ErrorText extends StatelessWidget {
  const _ErrorText(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      liveRegion: true,
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: theme.textTheme.bodyMedium?.copyWith(
          color: theme.colorScheme.error,
        ),
      ),
    );
  }
}

/// A rounded group of rows with hairlines between them. Scrolls by itself
/// when there are more rows than fit, so the sheet stays a sheet.
class _Card extends StatelessWidget {
  const _Card({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      color: _raised(theme),
      borderRadius: BorderRadius.circular(_cardRadius),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        // Six rows show whole. With more, half of the seventh shows that
        // the list goes on.
        constraints: const BoxConstraints(maxHeight: 6.5 * (_rowHeight + 1)),
        child: ListView.separated(
          shrinkWrap: true,
          padding: EdgeInsets.zero,
          itemCount: children.length,
          itemBuilder: (context, index) => children[index],
          separatorBuilder: (context, index) => Divider(
            height: 1,
            indent: 16,
            color: theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
          ),
        ),
      ),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({required this.child, this.onTap});

  final Widget child;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: _rowHeight),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          child: Align(alignment: Alignment.centerLeft, child: child),
        ),
      ),
    );
  }
}

class _NetworkRow extends StatelessWidget {
  const _NetworkRow({
    required this.network,
    this.caption,
    this.current = false,
    this.onTap,
  });

  final WifiNetwork network;

  /// A second line under the name.
  final String? caption;

  /// Whether this is the network the pump is set up for.
  final bool current;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final quiet = theme.colorScheme.onSurfaceVariant;
    return Semantics(
      button: onTap != null,
      selected: current,
      label:
          '${network.name}, '
          '${network.open ? 'open network' : 'secured network'}, '
          'signal ${network.bars} of 3',
      child: ExcludeSemantics(
        child: _Row(
          onTap: onTap,
          child: Row(
            children: [
              if (current) ...[
                Icon(Icons.check, size: 18, color: theme.colorScheme.primary),
                const SizedBox(width: 10),
              ],
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      network.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyLarge,
                    ),
                    if (caption case final caption?)
                      Text(
                        caption,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: quiet,
                        ),
                      ),
                  ],
                ),
              ),
              if (!network.open) ...[
                Icon(Icons.lock, size: 14, color: quiet),
                const SizedBox(width: 10),
              ],
              // The whole fan, faint, with the bars that are there on top.
              Stack(
                children: [
                  Icon(
                    Icons.wifi,
                    size: 20,
                    color: quiet.withValues(alpha: 0.25),
                  ),
                  Icon(
                    switch (network.bars) {
                      3 => Icons.wifi,
                      2 => Icons.wifi_2_bar,
                      _ => Icons.wifi_1_bar,
                    },
                    size: 20,
                    color: quiet,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
