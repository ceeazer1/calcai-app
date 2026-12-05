import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';

import '../models/calcai_device.dart';
import '../models/pairing_v2.dart';
import '../services/auth_service.dart';
import '../services/ble_service.dart';
import '../services/cloud_service.dart';
import '../theme/app_colors.dart';
import '../utils/app_settings.dart';
import '../widgets/scanning_animation.dart';
import '../widgets/silver_shimmer_name.dart';
import 'pair_device_screen.dart';
import 'wifi_setup_screen.dart';

/// Shown when the user is signed in but has no paired CalcAI device.
///
/// The scan runs here rather than on a page of its own: pushing a second
/// screen to show a spinner made the user watch two layouts to do one thing.
enum _Phase { idle, checkingBluetooth, scanning, connecting, pairing }

class LinkDeviceScreen extends StatefulWidget {
  const LinkDeviceScreen({super.key});

  @override
  State<LinkDeviceScreen> createState() => _LinkDeviceScreenState();
}

class _LinkDeviceScreenState extends State<LinkDeviceScreen> {
  late final BleService _ble;
  _Phase _phase = _Phase.idle;
  String? _error;
  String? _recoveryError;
  String? _recoveryMac;

  /// Set when the only fix is the iOS Settings app, so the error can carry a
  /// button instead of asking the user to go find it.
  bool _needsSettings = false;

  @override
  void initState() {
    super.initState();
    _ble = context.read<BleService>();
    _ble.addListener(_onBleChanged);
  }

  @override
  void dispose() {
    _ble.removeListener(_onBleChanged);
    super.dispose();
  }

  void _onBleChanged() {
    if (!mounted) return;
    final ble = context.read<BleService>();

    if (_phase == _Phase.scanning && ble.devices.isNotEmpty) {
      setState(() => _phase = _Phase.connecting);
      ble.connectToDevice(ble.devices.first);
      return;
    }

    if (_phase == _Phase.connecting &&
        (ble.connectionState == DeviceConnectionState.error ||
            ble.connectionState == DeviceConnectionState.disconnected)) {
      final error = ble.error?.trim();
      setState(() {
        _phase = _Phase.idle;
        _error = error == null || error.isEmpty
            ? 'The Bluetooth connection ended. Open Settings > Bluetooth on your calculator, then scan again.'
            : error;
      });
      return;
    }

    if (_phase == _Phase.connecting &&
        ble.connectionState == DeviceConnectionState.ready) {
      setState(() => _phase = _Phase.pairing);
      _afterConnect();
    }
  }

  /// A calculator nobody owns has to be claimed with the code on its screen
  /// before it will accept Wi-Fi credentials, so pairing comes first.
  Future<void> _afterConnect() async {
    final ble = context.read<BleService>();
    final auth = context.read<AuthService>();
    final token = auth.token;
    final generation = ble.connectionGeneration;
    final navigator = Navigator.of(context);

    bool sameSession() => mounted && auth.token == token;
    bool currentLink() =>
        sameSession() &&
        ble.connectionGeneration == generation &&
        ble.connectionState.isConnected;

    Future<void> retryWithMessage(String message) async {
      // Leave the calculator's portal running so it can advertise again.
      if (currentLink()) await ble.disconnect();
      if (!sameSession()) return;
      setState(() {
        _phase = _Phase.idle;
        _error = message;
      });
    }

    bool requireLink() {
      if (currentLink()) return true;
      if (sameSession()) {
        setState(() {
          _phase = _Phase.idle;
          _error =
              'The Bluetooth connection changed. Scan again to continue setup.';
        });
      }
      return false;
    }

    late final int pairingVersion;
    try {
      pairingVersion = await ble.negotiatePairing();
    } on PairingV2Exception catch (error) {
      await retryWithMessage(error.message);
      return;
    }
    if (!requireLink()) return;
    final paired = await ble.isDevicePaired();
    if (!requireLink()) return;

    // No answer. Two very different causes with the same null: firmware that
    // predates pairing, or a link that broke before the command landed. Saying
    // "update the firmware" for the second one sends people to reflash a board
    // that was already fine, so separate them.
    if (paired == null) {
      final err = ble.lastCommandError;
      await retryWithMessage(
        err == null
            ? 'This calculator needs a firmware update before it can pair.'
            : "Lost the connection before pairing could start. If you've just "
                  'updated the calculator, forget it in iPhone Settings > '
                  'Bluetooth, then scan again.',
      );
      return;
    }

    if (paired == false) {
      final ok = await navigator.push<bool>(
        MaterialPageRoute(builder: (_) => const PairDeviceScreen()),
      );
      if (!mounted || auth.token != token) return;
      if (ok != true) {
        setState(() => _phase = _Phase.idle);
        return;
      }
      // Register with the backend as soon as the code is accepted, not at the
      // end of Wi-Fi setup. Ownership is settled here; leaving the server claim
      // until later meant a calculator switched off mid-setup ended up claimed
      // on the device but unknown to the account, and the next sign-in dropped
      // the user back into setup with no way to tell why.
      if (pairingVersion != 2 && !await _claimWithBackend()) return;
    } else if (paired == true) {
      // Identify this account. The firmware refuses every provisioning command
      // until it matches the owner it stored, so a failure here has to stop the
      // flow — otherwise the user reaches Wi-Fi setup, types their password,
      // and the calculator silently drops it with nothing on screen to explain.
      final isOwner = await _proveOwnership(currentLink);
      if (!requireLink()) return;
      if (!isOwner) {
        // Not ours — but it may have been released by an admin, in which case
        // the backend will sign an instruction telling it to forget its old
        // owner. Without this the calculator is unusable by anyone forever:
        // unpairing clears the server record and cannot reach the device.
        final released = await _tryRelease(currentLink);
        if (!requireLink()) return;
        if (released) {
          final ok = await navigator.push<bool>(
            MaterialPageRoute(builder: (_) => const PairDeviceScreen()),
          );
          if (!mounted || auth.token != token) return;
          if (ok != true) {
            setState(() => _phase = _Phase.idle);
            return;
          }
          if (pairingVersion != 2 && !await _claimWithBackend()) {
            return;
          }
        } else {
          setState(() {
            _phase = _Phase.idle;
            _error =
                _recoveryError ?? 'This calculator belongs to another account.';
          });
          return;
        }
      } else {
        // Already ours on the device but possibly not yet on the account —
        // exactly what an interrupted setup leaves behind, so repair it rather
        // than walking past it.
        if (auth.primaryMac == null || auth.primaryMac!.isEmpty) {
          if (pairingVersion == 2) {
            final mac = ble.deviceMac;
            if (mac == null || !isValidMacHex(mac)) {
              setState(() {
                _phase = _Phase.idle;
                _error =
                    'Could not read the calculator id. Reconnect and try again.';
              });
              return;
            }
            await auth.addDevice(mac, announce: false);
          } else if (!await _claimWithBackend()) {
            return;
          }
        }
      }
    }

    if (!requireLink()) return;
    navigator.pushReplacement(
      MaterialPageRoute(
        builder: (_) => WifiSetupScreen(securePairing: pairingVersion == 2),
      ),
    );
  }

  /// Proves to an already-claimed calculator that this account owns it.
  ///
  /// The device picks the nonce and the backend signs it only for the account
  /// its own records name as the owner. The calculator used to settle this by
  /// comparing the display name the app sent -- a first name, or the local
  /// part of an email -- which anyone within radio range could guess.
  Future<bool> _proveOwnership(bool Function() currentLink) async {
    final ble = context.read<BleService>();
    final auth = context.read<AuthService>();
    final cloud = context.read<CloudService>();
    final token = auth.token;
    final owner = auth.email;
    if (token == null || owner == null || owner.isEmpty) return false;

    final ask = await ble.requestAuthNonce();
    if (!currentLink() || ask == null) return false;

    final signature = await cloud.requestOwnershipProof(
      token,
      ask.mac,
      ask.nonce,
    );
    if (!currentLink() || signature == null) return false;

    final proved = await ble.proveOwnership(ask.nonce, signature, owner);
    return currentLink() && proved;
  }

  /// Clears a calculator whose owner an admin has released.
  ///
  /// The device picks the nonce and the backend signs it, so neither this app
  /// nor a stranger's can wipe a calculator that is still legitimately owned —
  /// the backend refuses to sign for one, and the firmware refuses an unsigned
  /// instruction.
  Future<bool> _tryRelease(bool Function() currentLink) async {
    final ble = context.read<BleService>();
    final auth = context.read<AuthService>();
    final cloud = context.read<CloudService>();
    final token = auth.token;
    if (token == null) return false;

    _recoveryError = null;
    // Recovery runs before PairDeviceScreen. Verify the actual peripheral here
    // as well; capabilities and a well-formed relnonce are not identity proof.
    if (!await ble.ensureDeviceVerified()) {
      if (currentLink()) {
        _recoveryError =
            'Could not verify this calculator for a pairing reset. Check your internet connection and scan again.';
      }
      return false;
    }
    if (!currentLink()) return false;
    final verified = ble.verifiedChallenge;
    if (verified == null || !isValidMacHex(verified.mac)) {
      _recoveryError =
          'Could not verify this calculator for a pairing reset. Scan again.';
      return false;
    }
    final ask = await ble.requestReleaseNonce();
    if (!currentLink()) return false;
    if (ask == null) {
      _recoveryError = ble.lastCommandError == null
          ? 'The calculator did not answer the pairing reset. Reopen BLE on the calculator and scan again. If it repeats, its firmware may need updating.'
          : 'Lost Bluetooth connection while resetting the pairing. Reopen BLE on the calculator and scan again.';
      return false;
    }
    if (ask.mac != verified.mac) {
      _recoveryError =
          'The calculator identity did not match the pairing reset. Disconnect and scan again.';
      return false;
    }
    _recoveryMac = ask.mac;
    try {
      final signature = await cloud.requestPairingRelease(
        token,
        ask.mac,
        ask.nonce,
      );
      if (!currentLink() || signature == null) return false;
      final released = await ble.releaseOwnership(ask.nonce, signature);
      if (!currentLink()) return false;
      if (!released) {
        _recoveryError = ble.lastCommandError == 'bad_signature'
            ? 'The calculator could not verify the pairing reset. Contact CalcAI support to check its firmware.'
            : 'The calculator did not accept the pairing reset. Reopen BLE and scan again.';
      }
      return released;
    } on PairingReleaseException catch (error) {
      if (currentLink()) _recoveryError = error.message;
      return false;
    }
  }

  /// Records the calculator against this account. Returns false when it could
  /// not be done, having already shown why.
  Future<bool> _claimWithBackend() async {
    final ble = context.read<BleService>();
    final auth = context.read<AuthService>();
    final cloud = context.read<CloudService>();

    if (ble.pairingApprovalVersion == 2) return false;
    final challenge =
        ble.verifiedChallenge ?? await ble.requestIdentityChallenge();
    if (!mounted) return false;
    final mac = challenge?.mac ?? ble.deviceMac ?? ble.connectedDevice?.id;
    final token = auth.token;
    if (mac == null || token == null) {
      setState(() {
        _phase = _Phase.idle;
        _error = 'Could not read the calculator id. Try scanning again.';
      });
      return false;
    }

    await ble.setPersistMac(mac);
    final claimed = await cloud.claimDevice(
      token,
      mac,
      nonce: challenge?.nonce,
      challengeResponse: challenge?.response,
    );
    if (!mounted) return false;
    if (!claimed) {
      setState(() {
        _phase = _Phase.idle;
        _error =
            cloud.error ?? 'Could not add this calculator to your account.';
      });
      return false;
    }
    // Persist ownership immediately so an interrupted Wi-Fi step cannot leave
    // the calculator claimed but missing from this account. Do not announce the
    // new primary device until after we have opened Wi-Fi setup: announcing it
    // here makes the app gate replace this screen with Home before the next
    // navigation line can run.
    await auth.addDevice(mac, announce: false);
    return mounted;
  }

  Future<void> _scan() async {
    if (_phase != _Phase.idle) return;
    final ble = _ble;
    context.read<AuthService>().clearUnpairedNotice();
    setState(() {
      _error = null;
      _recoveryError = null;
      _recoveryMac = null;
      _needsSettings = false;
      _phase = _Phase.checkingBluetooth;
    });

    // Refused once, iOS never asks again — Settings is the only way back.
    final granted = await ble.requestPermissions();
    if (!mounted) return;
    if (!granted) {
      setState(() {
        _phase = _Phase.idle;
        _needsSettings = true;
        _error = 'CalcAI needs Bluetooth access to find your calculator.';
      });
      return;
    }
    // The radio being off is handled by the system power alert (it has its own
    // Settings button), so this is only a fallback if the user dismisses it.
    final bluetoothOn = await ble.isBluetoothOn();
    if (!mounted) return;
    if (!bluetoothOn) {
      setState(() {
        _phase = _Phase.idle;
        _error = 'Turn on Bluetooth, then tap Scan again.';
      });
      return;
    }
    // Some failed discovery or ownership checks leave the transport connected.
    // The calculator can only be found again after that connection is released.
    if (ble.connectedDevice != null) await ble.disconnect();
    if (!mounted) return;
    // Accept discovery results only after Bluetooth checks have finished.
    // The listener may advance setup before the scan window closes.
    setState(() => _phase = _Phase.scanning);
    await ble.startScan(timeout: const Duration(seconds: 6));
    if (!mounted) return;
    if (_phase == _Phase.scanning && ble.devices.isEmpty) {
      setState(() {
        _phase = _Phase.idle;
        _error =
            'No calculator found. Open Settings > Bluetooth on your calculator, then try again.';
      });
    }
  }

  String get _status {
    switch (_phase) {
      case _Phase.checkingBluetooth:
      case _Phase.scanning:
        return 'Looking for your calculator';
      case _Phase.connecting:
        return 'Connecting';
      case _Phase.pairing:
        return 'Waiting for Bluetooth pairing';
      case _Phase.idle:
        return '';
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = _phase != _Phase.idle;
    final auth = context.watch<AuthService>();
    final revoked = auth.unpairedNotice;
    final firstName = auth.username?.trim().split(RegExp(r'\s+')).first ?? '';

    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(gradient: AppColors.backgroundGradient),
        child: SafeArea(
          child: LayoutBuilder(
            builder: (context, viewport) => SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 28),
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: viewport.maxHeight),
                child: IntrinsicHeight(
                  child: Column(
                    children: [
                      Align(
                        alignment: Alignment.centerRight,
                        child: IconButton(
                          // Clear cloud state too, or the next account to sign in on
                          // this phone sees the previous user's history and notes.
                          onPressed: () {
                            context.read<AuthService>().signOut();
                            context.read<CloudService>().reset();
                          },
                          icon: const Icon(
                            Icons.logout_rounded,
                            color: AppColors.textTertiary,
                            size: 20,
                          ),
                          tooltip: 'Sign out',
                        ),
                      ),

                      // Everything sits in the middle rather than pinned under
                      // the top bar: idle, there is nothing else on screen, and a
                      // heading floating above a void reads as a broken layout.
                      Expanded(
                        child: Center(
                          child: busy
                              ? const ScanningAnimation(
                                  isScanning: true,
                                  size: 240,
                                  color: AppColors.electricBlue,
                                  child: Icon(
                                    Icons.bluetooth_searching_rounded,
                                    size: 40,
                                    color: AppColors.electricBlue,
                                  ),
                                )
                              : Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (revoked) ...[
                                      const Icon(
                                        Icons.link_off_rounded,
                                        size: 40,
                                        color: AppColors.warning,
                                      ),
                                      const SizedBox(height: 18),
                                    ],
                                    Text(
                                      revoked
                                          ? 'Calculator unpaired'
                                          : firstName.isEmpty
                                          ? 'Welcome'
                                          : 'Welcome,',
                                      textAlign: TextAlign.center,
                                      style: GoogleFonts.outfit(
                                        fontSize: revoked ? 26 : 42,
                                        height: 1.12,
                                        letterSpacing: -0.8,
                                        fontWeight: FontWeight.w600,
                                        color: AppColors.textPrimary,
                                      ),
                                    ),
                                    if (!revoked && firstName.isNotEmpty)
                                      SilverShimmerName(name: firstName),
                                    ...[
                                      const SizedBox(height: 16),
                                      Text(
                                        revoked
                                            ? 'Your calculator was removed from this account.'
                                            : 'Let’s pair your new CalcAI device.',
                                        textAlign: TextAlign.center,
                                        style: GoogleFonts.inter(
                                          fontSize: 15,
                                          height: 1.45,
                                          color: AppColors.textSecondary,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                        ),
                      ),

                      if (busy)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 16),
                          child: Text(
                            _status,
                            style: GoogleFonts.inter(
                              fontSize: 15,
                              fontWeight: FontWeight.w500,
                              color: AppColors.textSecondary,
                            ),
                          ),
                        ),

                      if (_error != null)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 16),
                          child: Column(
                            children: [
                              Text(
                                _error!,
                                textAlign: TextAlign.center,
                                style: GoogleFonts.inter(
                                  fontSize: 13,
                                  height: 1.4,
                                  color: AppColors.error,
                                ),
                              ),
                              if (_recoveryMac != null) ...[
                                const SizedBox(height: 8),
                                SelectableText(
                                  'Calculator ID: $_recoveryMac',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: AppColors.textSecondary,
                                  ),
                                ),
                              ],
                              if (_needsSettings) ...[
                                const SizedBox(height: 6),
                                TextButton(
                                  onPressed: openAppSettings,
                                  child: Text(
                                    'Open Settings',
                                    style: GoogleFonts.inter(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w600,
                                      color: AppColors.electricBlue,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),

                      ConstrainedBox(
                        constraints: const BoxConstraints(minHeight: 54),
                        child: ElevatedButton(
                          onPressed: busy ? null : _scan,
                          style: ElevatedButton.styleFrom(
                            backgroundColor: AppColors.electricBlue,
                            disabledBackgroundColor: AppColors.surfaceLight,
                            foregroundColor: AppColors.textOnAccent,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(14),
                            ),
                            elevation: 0,
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              const Icon(Icons.bluetooth_rounded, size: 20),
                              const SizedBox(width: 8),
                              Text(
                                revoked ? 'Re-pair' : 'Scan',
                                style: GoogleFonts.inter(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),

                      const SizedBox(height: 20),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
