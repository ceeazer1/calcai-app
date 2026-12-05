import 'dart:async';
import 'usage_tracker.dart';
import 'auth_service.dart';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'resilient_http_client.dart';
import 'session_http_client.dart';
import '../utils/log.dart';
import '../models/ai_model.dart';
import '../models/initial_release_ai.dart';
import '../models/ai_funding.dart';
import '../models/pairing_v2.dart';

/// A verified edit base. Keep its content and validators together for the
/// lifetime of a draft, even if another screen refreshes the shared cache.
typedef EditSnapshot = ({String text, int revision, String etag});

/// Returns true only for the Worker's explicit ownership-revocation response.
///
/// A 403 can also mean a failed device proof, a disabled feature, or another
/// security check. Treating every 403 as an unpair wipes a perfectly valid
/// local pairing and sends the user back through setup.
@visibleForTesting
bool isDeviceOwnershipRevocation(http.Response response) {
  if (response.statusCode != 403) return false;
  try {
    final body = jsonDecode(response.body);
    return body is Map && body['error'] == 'device_not_owned';
  } catch (_) {
    return false;
  }
}

class AiConsentException implements Exception {
  const AiConsentException(this.message);
  final String message;
  @override
  String toString() => message;
}

class PairingReleaseException implements Exception {
  const PairingReleaseException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Cloud service for the CalcAI REST API at [_baseUrl].
///
/// Uses [ChangeNotifier] so the UI can reactively rebuild via [Provider].
/// Every network call requires a Bearer [token] obtained from AuthService.
///
/// State properties are populated by the individual fetch methods and by the
/// convenience [loadDashboard] aggregator. The UI simply reads the getters
/// and calls [notifyListeners] is handled internally.
class CloudService extends ChangeNotifier {
  // ── Constants ───────────────────────────────────────────────────────

  /// Base URL for all CalcAI cloud endpoints.
  static const String _baseUrl = 'https://ai.calcai.cc';

  /// Session-guarded platform HTTP transport.
  final SessionHttpClient _client;

  CloudService({http.Client? client, AuthService? auth})
    : _client = SessionHttpClient(client ?? createResilientClient()) {
    usageTracker = UsageTracker(fetch: _fetchAccountUsage);
    usageTracker.addListener(notifyListeners);
    if (auth != null) {
      _auth = auth;
      _syncAuthUsage();
      auth.addListener(_syncAuthUsage);
    }
  }

  AuthService? _auth;
  String? _usageSession;
  late final UsageTracker usageTracker;
  void _syncAuthUsage() => bindUsageSession(_auth?.token);

  void bindUsageSession(String? token) {
    if (_usageSession == token) return;
    reset();
    _usageSession = token;
    usageTracker.bind(token);
    if (token != null) {
      unawaited(usageTracker.refresh());
      unawaited(listApiKeys(token));
    }
  }

  static const aiConsentVersion = '2026-09-13';

  Future<Map<String, dynamic>> readAiConsent(String token) async {
    try {
      final response = await _client
          .get(
            Uri.parse('$_baseUrl/ai/user/ai-consent'),
            headers: {'Authorization': 'Bearer $token'},
          )
          .timeout(const Duration(seconds: 20));
      return _decodeConsentResponse(response);
    } on TimeoutException {
      throw const AiConsentException(
        'Loading AI sharing timed out. Please try again.',
      );
    } on http.ClientException catch (error) {
      throw AiConsentException(connectionFailureMessage(error));
    }
  }

  Future<void> saveAiConsent(String token, bool allowed) async {
    try {
      final response = await _client
          .put(
            Uri.parse('$_baseUrl/ai/user/ai-consent'),
            headers: {
              'Authorization': 'Bearer $token',
              'Content-Type': 'application/json',
            },
            body: jsonEncode({'version': aiConsentVersion, 'allowed': allowed}),
          )
          .timeout(const Duration(seconds: 20));
      final data = _decodeConsentResponse(response);
      if (data['reviewed'] != true || data['allowed'] != allowed) {
        throw const AiConsentException(
          'Your choice was not confirmed. Please try again.',
        );
      }
    } on TimeoutException {
      throw const AiConsentException(
        'Saving AI sharing timed out. Please try again.',
      );
    } on http.ClientException catch (error) {
      throw AiConsentException(connectionFailureMessage(error));
    }
  }

  Map<String, dynamic> _decodeConsentResponse(http.Response response) {
    _checkConsentResponse(response);
    dynamic data;
    try {
      data = jsonDecode(response.body);
    } on FormatException {
      // Never surface raw response bodies, URLs or session credentials.
    }
    if (data is! Map<String, dynamic> ||
        data['ok'] != true ||
        data['reviewed'] is! bool ||
        data['allowed'] is! bool) {
      throw const AiConsentException(
        'CalcAI returned an unexpected AI sharing response. Please try again.',
      );
    }
    if (data['version'] != aiConsentVersion) {
      throw const AiConsentException(
        'Update CalcAI to review the latest AI sharing information.',
      );
    }
    return data;
  }

  void _checkConsentResponse(http.Response response) {
    _client.ensureCurrent(response);
    if (response.statusCode == 404 || response.statusCode == 405) {
      throw const AiConsentException(
        'AI sharing is not available on the server yet. Your choice has not been saved.',
      );
    }
    if (response.statusCode == 401) {
      throw const AiConsentException(
        'Your session expired. Please sign out and sign in again.',
      );
    }
    if (response.statusCode == 403) {
      throw const AiConsentException(
        'CalcAI could not authorize AI sharing. Please sign out and sign in again.',
      );
    }
    if (response.statusCode == 429) {
      throw const AiConsentException(
        'Too many requests. Wait a minute, then try again.',
      );
    }
    if (response.statusCode >= 500) {
      throw AiConsentException(
        'AI sharing is temporarily unavailable (server error ${response.statusCode}). Please try again.',
      );
    }
    _assertSuccess(response);
  }

  int _keyGeneration = 0;
  int _sessionGeneration = 0;
  bool _disposed = false;

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  // ── State ───────────────────────────────────────────────────────────

  /// MAC address of the currently selected device.
  String? _currentMac;
  String? get currentMac => _currentMac;

  /// List of MAC addresses owned by the user.
  List<String> _devices = [];
  List<String> get devices => List.unmodifiable(_devices);

  /// Detailed info for the currently selected device.
  Map<String, dynamic>? _deviceInfo;
  Map<String, dynamic>? get deviceInfo => _deviceInfo;

  /// AI model configuration for the current device ({model, style}).
  Map<String, dynamic>? _modelInfo;
  Map<String, dynamic>? get modelInfo => _modelInfo;
  int _modelGeneration = 0;
  String? _modelMac;
  bool _modelReady = false;
  bool _modelLoading = false;
  bool _modelSaving = false;
  bool _modelUnavailableFromServer = false;
  int _modelSaveRevision = 0;
  int get modelSaveRevision => _modelSaveRevision;
  bool get modelSettingsLoading => _modelLoading || apiKeysLoading;
  String? _modelError;
  String? get modelError => _modelError;

  /// User notes for the current device.
  String? _notes;
  String? get notes => _notes;

  /// Recent conversation history entries.
  List<Map<String, dynamic>> _history = [];
  List<Map<String, dynamic>> get history => List.unmodifiable(_history);
  bool _historyLoading = false;
  bool get isHistoryLoading => _historyLoading;
  bool _historyLoaded = false;
  bool get historyLoaded => _historyLoaded;
  ({String mac, int limit, Future<List<Map<String, dynamic>>> result})?
  _historyRefresh;
  int _historyGeneration = 0;
  String? _historyMac;
  int _historyLimit = 0;
  bool _historyClearing = false;
  bool get isHistoryClearing => _historyClearing;
  int _historyClearGeneration = 0;

  /// Authoritative account usage; independent of calculator pairing.
  Map<String, dynamic>? get usage => usageTracker.data?.json;

  /// Whether a network request is in progress.
  bool _isLoading = false;
  bool get isLoading => _isLoading;

  /// Human-readable error message (null when there is no error).
  String? _error;
  String? get error => _error;

  /// Per-feature errors. [error] is shared by every call, so without these a
  /// failing notes fetch made the History tab report "Couldn't load history".
  /// Screens should prefer the specific one.
  String? _historyError;
  String? get historyError => _historyError;

  String? _notesError;
  String? get notesError => _notesError;
  int _notesGeneration = 0;
  bool _notesSaving = false;
  bool _notesConflict = false;
  bool get notesConflict => _notesConflict;
  bool _notesRequiresRefresh = false;
  bool get notesRequiresRefresh => _notesRequiresRefresh;

  // ── Convenience Getters ─────────────────────────────────────────────

  /// The display name for the device (e.g. "TI-84 Plus").
  String? get deviceName =>
      _deviceInfo?['model']?.toString() ?? _deviceInfo?['name']?.toString();

  /// Current AI model name (e.g. "gpt-5.4-mini").
  String? get currentModel {
    final model = _modelInfo?['model']?.toString();
    return !modelUnavailable && model != null ? model : null;
  }

  /// Keep the server's persisted selection for diagnosis without presenting it
  /// as an active choice or replacing it with a different billable model.
  bool get modelUnavailable {
    final model = _modelInfo?['model'];
    return _modelUnavailableFromServer ||
        _modelInfo?['modelAvailability'] is Map &&
            _modelInfo!['modelAvailability']['available'] == false ||
        model is String && !InitialReleaseAi.allowsModel(model);
  }

  /// Current response style ("answer", "small", or "detailed").
  String get responseStyle => _modelInfo?['style']?.toString() ?? 'small';

  /// How hard the model may think before answering ("fast", "balanced" or
  /// "thorough"). The worker translates it per provider.
  bool get fastMode => !modelUnavailable && modelInfo?['fastMode'] == true;

  AiFunding? get fastModeFunding =>
      AiFunding.parse(modelInfo?['fastModeFunding']);

  AiFunding? get currentModelFunding {
    if (!_modelReady || modelSettingsLoading) return null;
    final info = modelInfo;
    if (info?.containsKey('fastModeCapability') == true) {
      return FastModeCapability.parse(info!['fastModeCapability'])?.funding;
    }
    final provider = modelProvider(currentModel ?? '');
    return provider == null ? null : providerFunding(provider);
  }

  FastModeCapability? get fastModeCapability {
    if (!_modelReady || modelSettingsLoading) return null;
    final info = modelInfo;
    if (info == null) return null;
    if (info.containsKey('fastModeCapability')) {
      return FastModeCapability.parse(info['fastModeCapability']);
    }
    // Older servers only support personal-key Fast. Never infer allowance
    // access from the public model catalog or from an absent API key.
    final provider = modelFastModeProvider(currentModel ?? '');
    if (provider == null ||
        providerFunding(provider) != AiFunding.personalKey) {
      return null;
    }
    return const FastModeCapability(
      supported: true,
      available: true,
      funding: AiFunding.personalKey,
    );
  }

  String? modelProvider(String model) {
    for (final entry in modelCatalog) {
      if (entry.id == model) return entry.provider;
    }
    // Custom BYOK IDs follow the same release policy as catalog models.
    return InitialReleaseAi.providerForModel(model);
  }

  String get thinkingEffort => _modelInfo?['effort']?.toString() ?? 'fast';

  /// The user's own standing instructions, appended to every prompt.
  String _customContext = '';
  String get customContext => _customContext;
  String? _contextMac;
  int _contextGeneration = 0;
  bool _contextSaving = false;
  String? _contextError;
  String? get contextError => _contextError;
  EditSnapshot? _contextSnapshot;
  EditSnapshot? get contextSnapshot => _contextSnapshot;
  bool _contextConflict = false;
  bool get contextConflict => _contextConflict;

  /// The server's effective plan; the welcome allowance is finite, not paid Pro.
  String? get planType {
    if (usageTracker.expired) return 'Updating';
    if (usageTracker.data?.welcomeActive == true) return 'Welcome';
    final plan = usage?['plan']?.toString() ?? usage?['planType']?.toString();
    return switch (plan?.toLowerCase()) {
      'pro' => 'Pro',
      'free' => 'Free',
      _ => plan,
    };
  }

  DateTime? get welcomeEndsAt => usageTracker.data?.welcomeActive == true
      ? usageTracker.data?.welcomeExpiresAt
      : null;

  // ── Device Management ─────────────────────────────────────────────

  /// Fetches the list of MAC addresses associated with the authenticated user.
  ///
  /// GET /ai/user/devices
  Future<List<String>> getDevices(String token) async {
    try {
      _setLoading(true);
      _clearError();

      final response = await _client.get(
        Uri.parse('$_baseUrl/ai/user/devices'),
        headers: _authHeaders(token),
      );

      _assertSuccess(response);

      final data = jsonDecode(response.body);
      final List<dynamic> raw = data is List ? data : (data['devices'] ?? []);
      // Worker returns [{mac, pairedAt}] objects or plain strings.
      _devices = raw
          .map((e) {
            if (e is Map) return (e['mac'] ?? '').toString();
            return e.toString();
          })
          .where((m) => m.isNotEmpty)
          .toList();

      notifyListeners();
      return _devices;
    } catch (e) {
      _setError('Failed to load devices: ${_friendlyError(e)}');
      return [];
    } finally {
      _setLoading(false);
    }
  }

  /// Re-checks ownership of this exact device without changing any cached UI
  /// state. The existing context read enforces device ownership directly;
  /// account device lists can be partial and cannot establish ownership loss.
  /// Null means unknown, so callers must preserve the local pairing.
  Future<bool?> confirmDeviceOwnership(String token, String mac) async {
    try {
      final response = await _client
          .get(
            Uri.parse(
              '$_baseUrl/ai/context/get?mac=${Uri.encodeQueryComponent(mac)}',
            ),
            headers: _authHeaders(token),
          )
          .timeout(const Duration(seconds: 15));
      _client.ensureCurrent(response);
      final data = jsonDecode(response.body);
      if (data is! Map<String, dynamic>) return null;
      if (response.statusCode == 200 &&
          data['ok'] == true &&
          data['context'] is String) {
        return true;
      }
      if (response.statusCode == 403 &&
          data['ok'] == false &&
          data['error'] == 'device_not_owned') {
        return false;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Asks the backend whether a BLE peripheral is a genuine CalcAI device.
  ///
  /// POST /ai/device/verify  body: {mac, nonce, response}
  ///
  /// Only the backend holds PAIR_MASTER_SECRET, so only it can judge the
  /// device's answer. Returns false on any error, including no network —
  /// callers treat a failure as "do not trust this device", so an attacker
  /// cannot get past the check by making the request fail.
  Future<bool> verifyDevice(
    String token,
    String mac,
    String nonce,
    String response,
  ) async {
    try {
      final resp = await _client
          .post(
            Uri.parse('$_baseUrl/ai/device/verify'),
            headers: _jsonAuthHeaders(token),
            body: jsonEncode({
              'mac': mac,
              'nonce': nonce,
              'response': response,
            }),
          )
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        logDebug('verifyDevice rejected: ${resp.statusCode}');
        return false;
      }
      final data = jsonDecode(resp.body);
      return data is Map && data['ok'] == true;
    } catch (e) {
      logDebug('verifyDevice error: $e');
      return false;
    }
  }

  /// These calls never retry or downgrade a V2 failure. The code screen owns
  /// retries so it can preserve the exact offer, approval and live BLE link.
  Future<PairingOffer> requestPairingOffer(String token, String mac) async {
    final data = await _pairingV2Post(token, '/ai/pair/challenge', {
      'mac': mac,
    });
    return PairingOffer.fromJson(data, mac);
  }

  Future<PairingCompletion> claimApprovedDevice(
    String token,
    PairingOffer offer,
    PairingApproval approval,
  ) async {
    final data = await _pairingV2Post(
      token,
      '/ai/pair/claim',
      approval.claimBody(offer),
    );
    return PairingCompletion.fromJson(data, offer);
  }

  Future<Map<String, dynamic>> _pairingV2Post(
    String token,
    String path,
    Map<String, dynamic> body,
  ) async {
    final response = await _client.post(
      Uri.parse('$_baseUrl$path'),
      headers: _jsonAuthHeaders(token),
      body: jsonEncode(body),
    );
    _client.ensureCurrent(response);
    Map<String, dynamic>? data;
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic>) data = decoded;
    } on FormatException {
      // A proxy's HTML error is not an approval or a legacy response.
    }
    if (response.statusCode != 200) {
      final code = data?['error'];
      if (response.statusCode == 401) {
        throw const PairingV2Exception(
          'Sign in again before pairing.',
          restartRequired: true,
        );
      }
      if (code == 'pairing_v2_disabled' ||
          code == 'pairing_identity_upgrade_required') {
        throw const PairingV2Exception(
          'Secure pairing is not available for this calculator yet. Contact CalcAI support.',
          restartRequired: true,
        );
      }
      if (response.statusCode == 409 && code == 'device_already_paired') {
        throw const PairingV2Exception(
          'This CalcAI is already linked to another account. '
          'Sign in with that account, or contact CalcAI support for help.',
          restartRequired: true,
        );
      }
      if ([400, 403, 404, 409, 410, 413].contains(response.statusCode)) {
        throw const PairingV2Exception(
          'This pairing attempt is no longer valid. Leave setup and reconnect.',
          restartRequired: true,
        );
      }
      throw const PairingV2Exception(
        'Could not finish pairing. Keep the calculator connected and tap Retry.',
      );
    }
    if (data == null) invalidPairingReply();
    return data;
  }

  /// Claims / pairs a new device to the authenticated user's account.
  ///
  /// POST /ai/pair/claim  body: {mac, nonce, response}
  ///
  /// [nonce] / [challengeResponse] are the device's answer to the identity
  /// challenge read over BLE, proving the claimer was physically connected to
  /// a real device rather than guessing a MAC.
  /// Returns true only when the device now belongs to this account.
  ///
  /// This **must** be checked. A device already claimed by someone else comes
  /// back 409, and treating that as success leaves the app believing it owns
  /// hardware the backend will refuse to serve — every history/notes/usage
  /// call then 403s with no explanation.
  Future<bool> claimDevice(
    String token,
    String mac, {
    String? nonce,
    String? challengeResponse,
  }) async {
    try {
      _setLoading(true);
      _clearError();

      final response = await _client.post(
        Uri.parse('$_baseUrl/ai/pair/claim'),
        headers: _jsonAuthHeaders(token),
        body: jsonEncode({
          'mac': mac,
          if (nonce != null && nonce.isNotEmpty) 'nonce': nonce,
          if (challengeResponse != null && challengeResponse.isNotEmpty)
            'response': challengeResponse,
        }),
      );

      // 409 is the ownership lock doing its job, and the body is plain text,
      // so spell the message out rather than surfacing "Conflict".
      if (response.statusCode == 409) {
        _setError(
          'This CalcAI is already linked to another account. Sign in with '
          'that account, or remove the device from it first.',
        );
        return false;
      }

      _assertSuccess(response);

      // The successful claim is authoritative; avoid a second network request
      // before opening Wi-Fi setup. Dashboard refresh loads the full list later.
      return true;
    } catch (e) {
      _setError('Failed to claim device: ${_friendlyError(e)}');
      return false;
    } finally {
      _setLoading(false);
    }
  }

  /// Retrieves detailed information for a specific device.
  ///
  /// GET /ai/device/info?mac=
  Future<Map<String, dynamic>> getDeviceInfo(String token, String mac) async {
    try {
      _setLoading(true);
      _clearError();

      final response = await _client.get(
        Uri.parse('$_baseUrl/ai/device/info?mac=$mac'),
        headers: _authHeaders(token),
      );

      _assertSuccess(response);

      _deviceInfo = jsonDecode(response.body) as Map<String, dynamic>;
      notifyListeners();
      return _deviceInfo!;
    } catch (e) {
      _setError('Failed to load device info: ${_friendlyError(e)}');
      return {};
    } finally {
      _setLoading(false);
    }
  }

  // ── AI Model ──────────────────────────────────────────────────────

  List<AiModel> _modelCatalog = fallbackAiModels;
  List<AiModel> get modelCatalog => _modelCatalog;
  DateTime? _catalogLoadedAt;

  String? modelFastModeProvider(String id) {
    for (final model in _modelCatalog) {
      if (model.id == id) return model.fastMode ? model.provider : null;
    }
    return null;
  }

  /// Retain the last usable catalog on timeout/offline/malformed responses.
  Future<void> loadModelCatalog(String token) async {
    if (_catalogLoadedAt != null &&
        DateTime.now().difference(_catalogLoadedAt!) <
            const Duration(minutes: 5)) {
      return;
    }
    try {
      final response = await _client.get(
        Uri.parse('$_baseUrl/ai/models/catalog'),
        headers: _authHeaders(token),
      );
      _assertSuccess(response);
      final models = AiModel.parseCatalog(jsonDecode(response.body));
      _client.ensureCurrent(response);
      _modelCatalog = models;
      _catalogLoadedAt = DateTime.now();
      notifyListeners();
    } catch (_) {
      /* Catalog refresh must not disable model selection offline. */
    }
  }

  /// Gets the current AI model configuration for a device.
  ///
  /// GET /ai/model/get?mac=  → {model, style}
  Future<Map<String, dynamic>> getModel(String token, String mac) async {
    if (_modelSaving || _keysSaving) return {};
    final generation = ++_modelGeneration;
    _modelMac = mac;
    _modelReady = false;
    _modelLoading = true;
    _modelError = null;
    try {
      _setLoading(true);
      _clearError();

      final response = await _client.get(
        Uri.parse('$_baseUrl/ai/model/get?mac=$mac'),
        headers: _authHeaders(token),
      );

      _assertSuccess(response);
      if (generation != _modelGeneration) return {};
      final data = jsonDecode(response.body);
      if (data is! Map<String, dynamic> ||
          data['model'] is! String ||
          (data['model'] as String).isEmpty) {
        throw const FormatException('Invalid model configuration');
      }
      _modelInfo = data;
      _modelUnavailableFromServer = false;
      _modelReady = !modelUnavailable;
      if (modelUnavailable) _modelError = InitialReleaseAi.unavailableMessage;
      notifyListeners();
      return _modelInfo!;
    } catch (e) {
      if (generation == _modelGeneration) {
        if (e is CloudException && e.message == 'provider_unavailable') {
          _modelUnavailableFromServer = true;
        }
        _modelError = 'Failed to load model: ${_friendlyError(e)}';
        _setError(_modelError!);
      }
      return {};
    } finally {
      if (generation == _modelGeneration) {
        _modelLoading = false;
        _setLoading(false);
      }
    }
  }

  /// Asks the backend to sign a proof that this account owns a calculator.
  ///
  /// POST /ai/pair/hello  body: {mac, nonce}
  ///
  /// Returns the signature, or null when the backend says this account is not
  /// the owner (403) or the device is unknown (404). The firmware cannot tell
  /// accounts apart on its own, so the backend is what decides.
  Future<String?> requestOwnershipProof(
    String token,
    String mac,
    String nonce,
  ) async {
    try {
      final response = await _client.post(
        Uri.parse('$_baseUrl/ai/pair/hello'),
        headers: _jsonAuthHeaders(token),
        body: jsonEncode({'mac': mac, 'nonce': nonce}),
      );
      if (response.statusCode != 200) {
        logDebug(
          'ownership proof refused: ${response.statusCode} ${response.body}',
        );
        return null;
      }
      final j = jsonDecode(response.body);
      if (j is! Map || j['ok'] != true) return null;
      final sig = (j['response'] ?? '').toString();
      return RegExp(r'^[0-9a-f]{64}$').hasMatch(sig) ? sig : null;
    } catch (e) {
      logDebug('ownership proof failed: $e');
      return null;
    }
  }

  /// Asks the backend to sign a release for a calculator an admin has unpaired.
  ///
  /// POST /ai/pair/release  body: {mac, nonce}
  ///
  /// Null means the server explicitly confirmed an existing owner.
  /// Other failures retain their cause instead of pretending another owner exists.
  Future<String?> requestPairingRelease(
    String token,
    String mac,
    String nonce,
  ) async {
    try {
      final response = await _client
          .post(
            Uri.parse('$_baseUrl/ai/pair/release'),
            headers: _jsonAuthHeaders(token),
            body: jsonEncode({'mac': mac, 'nonce': nonce}),
          )
          .timeout(const Duration(seconds: 20));
      Map<String, dynamic>? body;
      try {
        final decoded = jsonDecode(response.body);
        if (decoded is Map<String, dynamic>) body = decoded;
      } catch (_) {}
      if (response.statusCode == 409 && body?['error'] == 'still_owned') {
        return null;
      }
      if (response.statusCode == 401) {
        throw const PairingReleaseException(
          'Sign out and sign in again, then scan your calculator.',
        );
      }
      if (response.statusCode == 503) {
        throw const PairingReleaseException(
          'Pairing recovery is unavailable on the server. Contact CalcAI support.',
        );
      }
      final signature = body?['response'];
      if (response.statusCode != 200 ||
          body?['ok'] != true ||
          signature is! String ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(signature)) {
        throw const PairingReleaseException(
          'The server could not reset this pairing. Try again or contact CalcAI support.',
        );
      }
      return signature;
    } on PairingReleaseException {
      rethrow;
    } catch (_) {
      throw const PairingReleaseException(
        'Could not reach CalcAI to reset the pairing. Check your internet connection and retry.',
      );
    }
  }

  /// Loads the device's custom instructions.
  ///
  /// GET /ai/context/get?mac=…
  /// Null means the read failed or was superseded; only a confirmed empty
  /// string means there are no saved instructions.
  Future<String?> getContext(String token, String mac) async =>
      (await readContextSnapshot(token, mac))?.text;

  Future<EditSnapshot?> readContextSnapshot(String token, String mac) async {
    if (_disposed) return null;
    _bindContext(token, mac);
    if (_contextSaving) return null;
    final generation = ++_contextGeneration;
    final session = _sessionGeneration;
    _contextError = null;
    _contextConflict = false;
    try {
      final response = await _client.get(
        Uri.parse(
          '$_baseUrl/ai/context/get?mac=${Uri.encodeQueryComponent(mac)}',
        ),
        headers: _authHeaders(token),
      );
      if (!_currentContext(generation, session, mac)) return null;
      _assertSuccess(response);
      final data = _decodeJson(response.body);
      if (response.statusCode != 200 ||
          data['ok'] != true ||
          data['context'] is! String) {
        throw const FormatException('Invalid instructions response');
      }
      final snapshot = _decodeContextSnapshot(
        data,
        data['context'] as String,
        response,
      );
      _customContext = snapshot.text;
      _contextSnapshot = snapshot;
      notifyListeners();
      return snapshot;
    } catch (e) {
      if (_currentContext(generation, session, mac)) {
        _contextError = _contextFailure(e, saving: false);
        notifyListeners();
      }
      return null;
    }
  }

  /// Saves the device's custom instructions.
  ///
  /// The legacy bool wrapper never guesses a validator from mutable cache.
  Future<bool> setContext(
    String token,
    String mac,
    String context, {
    EditSnapshot? base,
  }) async {
    if (base == null) {
      if (!_disposed) {
        _contextError = 'Reload instructions before saving.';
        notifyListeners();
      }
      return false;
    }
    return await writeContextSnapshot(token, mac, context, base: base) != null;
  }

  /// POST /ai/context/set with the exact draft's If-Match and expectedRev.
  Future<EditSnapshot?> writeContextSnapshot(
    String token,
    String mac,
    String context, {
    required EditSnapshot base,
  }) async {
    if (_disposed) return null;
    _bindContext(token, mac);
    if (_contextSaving) return null;
    if (base.revision < 0 || !_strongContextEtag(base.etag)) {
      _contextError = 'Reload instructions before saving.';
      notifyListeners();
      return null;
    }
    if (context.length > 2000) {
      _contextError = 'Instructions must contain at most 2,000 characters.';
      notifyListeners();
      return null;
    }
    // A save invalidates all earlier reads. Reads cannot start until the
    // mutation settles, and the mutation is never automatically replayed.
    final generation = ++_contextGeneration;
    final session = _sessionGeneration;
    _contextSaving = true;
    _contextError = null;
    _contextConflict = false;
    try {
      final response = await _client.post(
        Uri.parse('$_baseUrl/ai/context/set'),
        headers: {..._jsonAuthHeaders(token), 'If-Match': base.etag},
        body: jsonEncode({
          'mac': mac,
          'context': context,
          'expectedRev': base.revision,
        }),
      );
      if (!_currentContext(generation, session, mac)) return null;
      _contextConflict =
          response.statusCode == 409 || response.statusCode == 412;
      _assertSuccess(response);
      final accepted = _decodeJson(response.body);
      if (response.statusCode != 200 || accepted['ok'] != true) {
        throw const FormatException('Instructions save was not confirmed');
      }
      final snapshot = _decodeContextSnapshot(accepted, context, response);
      if (snapshot.revision <= base.revision || snapshot.etag == base.etag) {
        throw const FormatException('Instructions save did not advance');
      }
      _customContext = context;
      _contextSnapshot = snapshot;
      notifyListeners();
      return snapshot;
    } catch (e) {
      if (_currentContext(generation, session, mac)) {
        _contextError = _contextFailure(e, saving: true);
        notifyListeners();
      }
      return null;
    } finally {
      if (_currentContext(generation, session, mac)) {
        _contextSaving = false;
      }
    }
  }

  bool _strongContextEtag(String value) =>
      RegExp(r'^"[\x21\x23-\x7E\x80-\xFF]*"$').hasMatch(value);

  EditSnapshot _decodeContextSnapshot(
    Map<String, dynamic> data,
    String text,
    http.Response response,
  ) {
    final revision = data['rev'];
    final etag = data['etag'];
    final header = response.headers['etag'];
    // Edge compression can weaken the HTTP representation validator. The
    // strong JSON record validator stays authoritative for conditional writes.
    if (revision is! int ||
        revision < 0 ||
        etag is! String ||
        !_strongContextEtag(etag) ||
        (header != null && header != etag && header != 'W/$etag')) {
      throw const FormatException('Unconfirmed instructions revision');
    }
    return (text: text, revision: revision, etag: etag);
  }

  void _bindContext(String token, String mac) {
    if (_usageSession != token) bindUsageSession(token);
    if (_contextMac == mac) return;
    _contextGeneration++;
    _contextMac = mac;
    _customContext = '';
    _contextError = null;
    _contextSaving = false;
    _contextSnapshot = null;
    _contextConflict = false;
  }

  bool _currentContext(int generation, int session, String mac) =>
      !_disposed &&
      generation == _contextGeneration &&
      session == _sessionGeneration &&
      mac == _contextMac;

  String _contextFailure(Object error, {required bool saving}) {
    final action = saving ? 'save' : 'load';
    return switch (error) {
      CloudException(statusCode: 401) =>
        'Your session expired. Sign in again to $action instructions.',
      CloudException(statusCode: 403) =>
        'CalcAI could not authorize this instructions request. Try again.',
      CloudException(statusCode: 429) =>
        'Too many requests. Wait a moment, then try again.',
      CloudException() => 'Could not $action instructions. Please try again.',
      FormatException() =>
        'CalcAI returned an unexpected instructions response. Try again.',
      _ =>
        'Could not $action instructions. Check your connection and try again.',
    };
  }

  /// Updates the AI model, response style and thinking effort for a device.
  ///
  /// POST /ai/model/set  body: {mac, model, style, effort}
  Future<void> setModel(
    String token,
    String mac,
    String model,
    String style, {
    String? effort,
    bool? fastMode,
    String? fastModeFunding,
  }) async {
    if (_modelSaving || _keysSaving) return;
    if (!InitialReleaseAi.allowsModel(model)) {
      _modelError = InitialReleaseAi.unavailableMessage;
      _setError(_modelError!);
      return;
    }
    await _writeModelSettings(
      token,
      mac,
      model: model,
      style: style,
      effort: effort,
      fastMode: fastMode,
      fastModeFunding: fastModeFunding,
    );
  }

  /// Preference edits never resubmit a stale model or choose a replacement.
  /// The server retains the actual selection, including unavailable Gemini.
  Future<void> updateModelPreferences(
    String token,
    String mac, {
    String? style,
    String? effort,
  }) async {
    if (style == null && effort == null) return;
    await _writeModelSettings(token, mac, style: style, effort: effort);
  }

  Future<void> _writeModelSettings(
    String token,
    String mac, {
    String? model,
    String? style,
    String? effort,
    bool? fastMode,
    String? fastModeFunding,
  }) async {
    if (_modelSaving || _keysSaving) return;
    // Only an explicit, freshly available payer can authorize higher costs.
    if (fastMode == true) {
      final funding = AiFunding.parse(fastModeFunding);
      final capability = fastModeCapability;
      if (funding == null ||
          capability?.available != true ||
          capability?.funding != funding ||
          model != currentModel) {
        _setError('Refresh Fast mode availability, then try again.');
        return;
      }
    }
    final generation = ++_modelGeneration;
    _modelMac = mac;
    _modelSaving = true;
    _modelLoading = true;
    _modelReady = false;
    _modelError = null;
    try {
      _setLoading(true);
      _clearError();

      final response = await _client.post(
        Uri.parse('$_baseUrl/ai/model/set'),
        headers: _jsonAuthHeaders(token),
        body: jsonEncode({
          'mac': mac,
          if (model != null) 'model': model,
          if (style != null) 'style': style,
          // Omitted rather than guessed: the worker keeps the stored value when
          // the field is absent, so a partial update can't reset it.
          if (effort != null) 'effort': effort,
          if (fastMode != null) 'fastMode': fastMode,
          if (fastMode == true) 'fastModeFunding': fastModeFunding,
        }),
      );

      _assertSuccess(response);
      if (generation != _modelGeneration) return;

      // Use the server's accepted values, including model-switch resets.
      final accepted = jsonDecode(response.body) as Map<String, dynamic>;
      final acceptedModel = accepted['model'];
      if (acceptedModel is! String || acceptedModel.isEmpty) {
        throw const FormatException('Model change was not confirmed');
      }
      if (model != null && !InitialReleaseAi.allowsModel(acceptedModel)) {
        throw const CloudException(409, 'provider_unavailable');
      }
      if (model != null &&
          !InitialReleaseAi.acknowledges(model, acceptedModel)) {
        throw const FormatException('Model change was not confirmed');
      }
      if (fastMode != null && accepted['fastMode'] != fastMode) {
        throw StateError('Fast mode needs the updated CalcAI server.');
      }
      if (fastMode == true) {
        final capability = FastModeCapability.parse(
          accepted['fastModeCapability'],
        );
        final legacyPersonalKey =
            fastModeFunding == 'personal_key' &&
            !accepted.containsKey('fastModeFunding') &&
            !accepted.containsKey('fastModeCapability');
        if (!legacyPersonalKey &&
            (accepted['fastModeFunding'] != fastModeFunding ||
                capability?.available != true ||
                capability?.funding?.apiValue != fastModeFunding)) {
          throw StateError(
            'CalcAI could not confirm who pays for Fast mode. Refresh and try again.',
          );
        }
      }
      _modelInfo = {
        ...accepted,
        'model': acceptedModel,
        'style': accepted['style'] ?? style ?? responseStyle,
        'effort': accepted['effort'] ?? effort ?? thinkingEffort,
        'fastMode': accepted['fastMode'] == true,
        'fastModeRequested': accepted['fastModeRequested'] == true,
        if (accepted.containsKey('fastModeFunding'))
          'fastModeFunding': accepted['fastModeFunding'],
        if (accepted.containsKey('fastModeCapability'))
          'fastModeCapability': accepted['fastModeCapability'],
        if (accepted.containsKey('modelAvailability'))
          'modelAvailability': accepted['modelAvailability'],
      };
      _modelUnavailableFromServer = false;
      _modelReady = !modelUnavailable;
      if (modelUnavailable) _modelError = InitialReleaseAi.unavailableMessage;
      _modelSaveRevision++;
      notifyListeners();
    } catch (e) {
      if (generation == _modelGeneration) {
        _modelError = 'Failed to update model: ${_friendlyError(e)}';
        _setError(_modelError!);
      }
    } finally {
      if (generation == _modelGeneration) {
        _modelSaving = false;
        _modelLoading = false;
        _setLoading(false);
      }
    }
  }

  // ── Notes ─────────────────────────────────────────────────────────

  /// Retrieves user notes for a device.
  ///
  /// GET /ai/notes/raw?mac= — the app-facing JSON endpoint, which returns the
  /// stored `calcai-notes-v1` envelope verbatim.
  ///
  /// Deliberately *not* /ai/notes/get: that one belongs to the firmware. It
  /// answers `text/plain`, replies 204 with an empty body when there are no
  /// notes, and flattens the envelope into " | "-joined bodies for the
  /// calculator LCD — none of which the app can parse.
  /// A failed or superseded read is unknown, rather than an empty note list.
  Future<String?> getNotes(String token, String mac) async =>
      (await readNotesSnapshot(token, mac))?.text;

  EditSnapshot _parseNotesSnapshot(Map<String, dynamic> data, String text) {
    final revision = data['rev'];
    final etag = data['etag'];
    if (revision is! int ||
        revision < 0 ||
        etag is! String ||
        !RegExp(r'^"[\x21\x23-\x7E\x80-\xFF]*"$').hasMatch(etag)) {
      throw const FormatException(
        'Notes edit validators are missing or invalid',
      );
    }
    return (text: text, revision: revision, etag: etag);
  }

  Future<EditSnapshot?> readNotesSnapshot(String token, String mac) async {
    if (_notesSaving) return null;
    final generation = ++_notesGeneration;
    final session = _sessionGeneration;
    try {
      _setLoading(true);
      _clearError();

      final response = await _client.get(
        Uri.parse('$_baseUrl/ai/notes/raw?mac=$mac'),
        headers: _authHeaders(token),
      );

      if (generation != _notesGeneration || session != _sessionGeneration) {
        return null;
      }
      _assertSuccess(response);
      _notesError = null;

      // /notes/raw always returns an explicit JSON text value, including an
      // absent record. The firmware-only /notes/get endpoint uses 204 instead.
      final data = _decodeJson(response.body);
      if (response.statusCode != 200 ||
          data['ok'] != true ||
          data['text'] is! String) {
        throw const FormatException('Invalid notes response');
      }
      final snapshot = _parseNotesSnapshot(data, data['text'] as String);
      _notes = snapshot.text;
      _notesRequiresRefresh = false;
      _notesConflict = false;
      notifyListeners();
      return snapshot;
    } catch (e) {
      if (generation == _notesGeneration &&
          session == _sessionGeneration &&
          !_disposed) {
        _notesError = 'Failed to load notes: ${_friendlyError(e)}';
        _setError(_notesError!);
      }
      return null;
    } finally {
      if (generation == _notesGeneration &&
          session == _sessionGeneration &&
          !_disposed) {
        _setLoading(false);
      }
    }
  }

  /// Decodes a JSON object body, turning a non-JSON payload into a clear
  /// message instead of a bare `FormatException`.
  Map<String, dynamic> _decodeJson(String body) {
    final data = jsonDecode(body);
    if (data is Map<String, dynamic>) return data;
    throw const FormatException('Expected a JSON object');
  }

  /// Saves user notes for a device.
  ///
  /// POST /ai/notes/set with the draft's original If-Match and expectedRev.
  Future<bool> setNotes(
    String token,
    String mac,
    String text, {
    EditSnapshot? base,
  }) async {
    if (base == null) {
      _notesError = 'Reload notes before saving. Edit information is missing.';
      _notesRequiresRefresh = true;
      notifyListeners();
      return false;
    }
    return await writeNotesSnapshot(token, mac, text, base: base) != null;
  }

  Future<EditSnapshot?> writeNotesSnapshot(
    String token,
    String mac,
    String text, {
    required EditSnapshot base,
  }) async {
    if (_notesSaving) return null;
    final generation = ++_notesGeneration;
    final session = _sessionGeneration;
    _notesSaving = true;
    _notesConflict = false;
    _notesRequiresRefresh = false;
    try {
      _parseNotesSnapshot({'rev': base.revision, 'etag': base.etag}, base.text);
      _setLoading(true);
      _clearError();
      final response = await _client.post(
        Uri.parse('$_baseUrl/ai/notes/set'),
        headers: {..._jsonAuthHeaders(token), 'If-Match': base.etag},
        body: jsonEncode({
          'mac': mac,
          'text': text,
          'expectedRev': base.revision,
        }),
      );
      if (generation != _notesGeneration || session != _sessionGeneration) {
        return null;
      }
      _notesConflict = const [403, 404, 409, 412].contains(response.statusCode);
      _assertSuccess(response);
      final accepted = _decodeJson(response.body);
      if (response.statusCode != 200 || accepted['ok'] != true) {
        throw const FormatException('Notes save was not confirmed');
      }
      final snapshot = _parseNotesSnapshot(accepted, text);
      if (snapshot.revision <= base.revision || snapshot.etag == base.etag) {
        throw const FormatException('Notes save validators did not advance');
      }
      _notesError = null;
      _notes = text;
      notifyListeners();
      return snapshot;
    } catch (e) {
      if (generation == _notesGeneration &&
          session == _sessionGeneration &&
          !_disposed) {
        // A failed/lost reply may have committed. Reconcile through a GET;
        // never silently repeat an old full-envelope mutation.
        _notesRequiresRefresh = true;
        _notesError =
            'Could not confirm the notes save. Reload to compare your changes.';
        _setError(_notesError!);
      }
      return null;
    } finally {
      if (generation == _notesGeneration &&
          session == _sessionGeneration &&
          !_disposed) {
        _notesSaving = false;
        _setLoading(false);
      }
    }
  }

  // ── History ───────────────────────────────────────────────────────

  /// Fetches recent conversation history for a device.
  ///
  /// GET /ai/logs/recent?mac=&limit=
  Future<List<Map<String, dynamic>>> getHistory(
    String token,
    String mac, {
    int limit = 50,
  }) async {
    if (_usageSession != token) bindUsageSession(token);
    if (_historyMac != mac) {
      _historyClearGeneration++;
      _historyClearing = false;
      _historyMac = mac;
      _history = [];
      _historyLimit = 0;
      _historyLoaded = false;
      _historyError = null;
    }
    // Home must not shrink the expanded History cache on the next refresh.
    final requestedLimit = limit.clamp(1, 200);
    if (requestedLimit > _historyLimit) _historyLimit = requestedLimit;
    final generation = ++_historyGeneration;
    _historyLoading = true;
    notifyListeners();
    try {
      final response = await _client.get(
        Uri.parse('$_baseUrl/ai/logs/recent?mac=$mac&limit=$_historyLimit'),
        headers: _authHeaders(token),
      );
      if (generation != _historyGeneration || _disposed) return [];
      _assertSuccess(response);

      final data = jsonDecode(response.body);
      // A missing/malformed list is a failed read, not an empty history.
      final raw = data is List
          ? data
          : data is Map && data['ok'] != false
          ? (data['items'] ?? data['logs'])
          : null;
      if (raw is! List || raw.any((entry) => entry is! Map<String, dynamic>)) {
        throw const FormatException('Invalid history response');
      }
      final updated = raw.cast<Map<String, dynamic>>().toList();
      final hasNewSolve =
          updated.isNotEmpty &&
          (_history.isEmpty ||
              jsonEncode(updated.first) != jsonEncode(_history.first));
      _history = updated;
      _historyLoaded = true;
      _historyError = null;
      if (hasNewSolve) unawaited(refreshUsageAfterSolve(token));

      notifyListeners();
      return _history;
    } catch (e) {
      if (generation != _historyGeneration || _disposed) return [];
      _historyError = switch (e) {
        CloudException(statusCode: 401) =>
          'Your session expired. Sign in again to load history.',
        CloudException(statusCode: 403) =>
          'CalcAI could not authorize this history request. Try again.',
        CloudException(statusCode: 429) =>
          'Too many requests. Wait a moment, then try again.',
        CloudException(:final statusCode) =>
          'History is unavailable (server error $statusCode). Try again.',
        FormatException() =>
          'CalcAI returned an unexpected history response. Try again.',
        _ => 'Could not load history. Check your connection and try again.',
      };
      _setError(_historyError!);
      return [];
    } finally {
      if (generation == _historyGeneration && !_disposed) {
        _historyLoading = false;
        notifyListeners();
      }
    }
  }

  /// Reuse an overlapping Home or History refresh that covers this device
  /// and request size. The last successful list remains visible.
  Future<List<Map<String, dynamic>>> refreshHistory(
    String token,
    String mac, {
    int limit = 50,
  }) {
    if (_usageSession != token) bindUsageSession(token);
    final requested = limit.clamp(1, 200);
    final effective = _historyMac == mac && _historyLimit > requested
        ? _historyLimit
        : requested;
    final pending = _historyRefresh;
    if (pending != null && pending.mac == mac && pending.limit >= effective) {
      return pending.result;
    }
    final session = _sessionGeneration;
    late final Future<List<Map<String, dynamic>>> result;
    result =
        Future<List<Map<String, dynamic>>>.microtask(() {
          if (_disposed || session != _sessionGeneration) return [];
          return getHistory(token, mac, limit: effective);
        }).whenComplete(() {
          if (identical(_historyRefresh?.result, result)) {
            _historyRefresh = null;
          }
        });
    _historyRefresh = (mac: mac, limit: effective, result: result);
    return result;
  }

  /// Permanently deletes all activity history for a device.
  ///
  /// DELETE /ai/logs/clear?mac=
  Future<bool> clearHistory(String token, String mac) async {
    if (_disposed ||
        _historyClearing ||
        _usageSession != token ||
        _historyMac != mac) {
      return false;
    }
    final session = _sessionGeneration;
    final generation = ++_historyClearGeneration;
    bool current() =>
        !_disposed &&
        session == _sessionGeneration &&
        generation == _historyClearGeneration &&
        _usageSession == token &&
        _historyMac == mac;
    _historyClearing = true;
    _clearError();
    notifyListeners();
    try {
      final response = await _client.delete(
        Uri.parse('$_baseUrl/ai/logs/clear?mac=$mac'),
        headers: _authHeaders(token),
      );

      if (!current()) return false;
      _assertSuccess(response);
      final body = jsonDecode(response.body);
      if (response.statusCode != 200 || body is! Map || body['ok'] != true) {
        throw const FormatException('Unconfirmed history deletion');
      }

      _historyGeneration++;
      _historyLoading = false;
      _historyLoaded = true;
      _historyRefresh = null;
      _historyError = null;
      _history = [];
      notifyListeners();
      return true;
    } catch (e) {
      if (!current()) return false;
      _setError('Failed to clear history: ${_friendlyError(e)}');
      return false;
    } finally {
      if (current()) {
        _historyClearing = false;
        notifyListeners();
      }
    }
  }

  // ── Usage ─────────────────────────────────────────────────────────

  Future<Map<String, dynamic>> _fetchAccountUsage(String token) async {
    final response = await _client
        .get(
          Uri.parse('$_baseUrl/ai/usage/status'),
          headers: _authHeaders(token),
        )
        .timeout(const Duration(seconds: 20));
    _client.ensureCurrent(response);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      // Preserve the app's explicit ownership-revocation handling.
      try {
        _assertSuccess(response, updateUsage: false);
      } on CloudException {
        /* handled below */
      }
      Map body = {};
      try {
        body = jsonDecode(response.body) as Map;
      } catch (_) {}
      final seconds = int.tryParse(response.headers['retry-after'] ?? '');
      throw UsageRequestException(
        response.statusCode,
        body['error']?.toString() ?? '',
        retryAfter: seconds == null
            ? null
            : Duration(seconds: seconds < 15 ? 15 : seconds),
        resetsAt: DateTime.tryParse(body['resetsAt']?.toString() ?? ''),
      );
    }
    final body = jsonDecode(response.body) as Map<String, dynamic>;
    if (body['ok'] != true) throw const FormatException('Usage not confirmed');
    return body;
  }

  /// The optional MAC is retained for existing callers, never sent to the API.
  Future<Map<String, dynamic>> getUsage(String token, [String? mac]) async {
    if (_usageSession != token) {
      bindUsageSession(token);
    }
    await usageTracker.refresh();
    return usage ?? {};
  }

  /// Called when newly fetched calculator history reveals a completed solve.
  Future<void> refreshUsageAfterSolve(String token) async {
    if (_usageSession == token) await usageTracker.refreshAfterSolve();
  }

  // ── Dashboard Aggregator ──────────────────────────────────────────

  ({String mac, Future<void> result})? _dashboardRefresh;

  /// Loads the dashboard for [mac] by fetching model, usage, and device
  /// info in parallel. Sets [currentMac] so dependent widgets know which
  /// device is selected.
  ///
  /// Errors from individual calls are surfaced through [error]; partial
  /// successes still populate the corresponding state fields.
  Future<void> loadDashboard(String token, String mac) {
    if (_usageSession != token) bindUsageSession(token);
    final pending = _dashboardRefresh;
    if (pending != null && pending.mac == mac) return pending.result;
    final session = _sessionGeneration;
    late final Future<void> result;
    result =
        Future<void>.microtask(() async {
          if (_disposed || session != _sessionGeneration) return;
          await _fetchDashboard(token, mac, session);
        }).whenComplete(() {
          if (identical(_dashboardRefresh?.result, result)) {
            _dashboardRefresh = null;
          }
        });
    _dashboardRefresh = (mac: mac, result: result);
    return result;
  }

  Future<void> _fetchDashboard(String token, String mac, int session) async {
    bool current() =>
        !_disposed && session == _sessionGeneration && _currentMac == mac;
    _currentMac = mac;
    _clearError();
    _setLoading(true);

    try {
      // Fire all requests concurrently. History is included so the home
      // "Recent Activity" card has data without needing the History tab.
      final results = await Future.wait<dynamic>([
        getModel(token, mac),
        getUsage(token, mac),
        getDeviceInfo(token, mac),
        refreshHistory(token, mac, limit: 10),
        getContext(token, mac),
        loadModelCatalog(token),
      ], eagerError: false);

      logDebug(
        'CalcAI Cloud: Dashboard loaded — '
        'model=${(results[0] as Map).length} keys, '
        'usage=${(results[1] as Map).length} keys, '
        'info=${(results[2] as Map).length} keys, '
        'history=${(results[3] as List).length} items',
      );
    } catch (e) {
      if (current()) _setError('Dashboard load error: ${_friendlyError(e)}');
    } finally {
      if (current()) _setLoading(false);
    }
  }

  // ── Helpers ───────────────────────────────────────────────────────

  /// Standard authorization header map.
  Map<String, String> _authHeaders(String token) => {
    'Authorization': 'Bearer $token',
  };

  /// Authorization + JSON content-type header map (for POST requests).
  Map<String, String> _jsonAuthHeaders(String token) => {
    'Authorization': 'Bearer $token',
    'Content-Type': 'application/json',
  };

  /// Throws a [CloudException] when the HTTP status code indicates failure.
  /// True once the backend has told us this account no longer owns its
  /// calculator — an admin unpaired it, or it was claimed elsewhere.
  ///
  /// Every device-scoped call 403s from that point on, and without noticing it
  /// the app keeps showing a dashboard whose controls quietly do nothing.
  bool _deviceRevoked = false;
  bool get deviceRevoked => _deviceRevoked;

  void clearDeviceRevoked() {
    _deviceRevoked = false;
  }

  void _assertSuccess(http.Response response, {bool updateUsage = true}) {
    _client.ensureCurrent(response);
    // Only the Worker's explicit ownership error revokes a device. Other 403s
    // are independent security checks and must not erase a valid pairing.
    if (isDeviceOwnershipRevocation(response) && !_deviceRevoked) {
      _deviceRevoked = true;
      notifyListeners();
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      String message;
      try {
        final body = jsonDecode(response.body);
        message = body['error'] ?? body['message'] ?? response.reasonPhrase;
      } catch (_) {
        message = response.reasonPhrase ?? 'Unknown error';
      }
      if (updateUsage &&
          (message == 'usage_limit_reached' ||
              message == 'usage_syncing' ||
              message == 'usage_unavailable')) {
        final body = jsonDecode(response.body) as Map;
        final retry =
            int.tryParse(response.headers['retry-after'] ?? '15') ?? 15;
        usageTracker.handleError(
          UsageRequestException(
            response.statusCode,
            message,
            resetsAt: DateTime.tryParse(body['resetsAt']?.toString() ?? ''),
            retryAfter: Duration(seconds: retry < 15 ? 15 : retry),
          ),
        );
      }
      throw CloudException(response.statusCode, message.toString());
    }
  }

  // ── API Key Management ───────────────────────────────────────────────

  /// Saved API key info per provider: { 'openai': { active: true, last4: 'xxxx' }, ... }
  Map<String, dynamic> _apiKeys = {};
  Map<String, dynamic> get apiKeys => Map.unmodifiable(_apiKeys);
  bool _keysVerified = false;
  bool _keysLoading = false;
  bool _keysSaving = false;
  String? _apiKeysError;
  bool get apiKeysLoading => _keysLoading || _keysSaving;
  bool get apiKeysSaving => _keysSaving;
  String? get apiKeysError => _apiKeysError;

  AiFunding? providerFunding(String provider) {
    if (!InitialReleaseAi.allowsProvider(provider)) return null;
    if (!_keysVerified || apiKeysLoading) return null;
    return hasApiKey(provider) && apiKeyEnabled(provider)
        ? AiFunding.personalKey
        : AiFunding.allowance;
  }

  String providerFundingLabel(String provider, {bool currentModel = false}) {
    if (!InitialReleaseAi.allowsProvider(provider)) {
      return 'This AI provider is unavailable in this release.';
    }
    final funding = currentModel
        ? currentModelFunding
        : providerFunding(provider);
    if (funding == null) {
      return apiKeysError != null || (currentModel && !modelSettingsLoading)
          ? 'Could not confirm billing'
          : 'Checking billing…';
    }
    if (funding == AiFunding.allowance) return 'Using CalcAI allowance';
    final last4 =
        _keysVerified && providerFunding(provider) == AiFunding.personalKey
        ? apiKeyLast4(provider)
        : null;
    return 'Using your ${aiProviderLabel(provider)} key${last4 == null ? '' : ' ••••$last4'}';
  }

  String? providerFundingDetail(String provider, {bool currentModel = false}) =>
      (currentModel ? currentModelFunding : providerFunding(provider)) ==
          AiFunding.personalKey
      ? 'Billed to your ${aiProviderLabel(provider)} account; does not use your CalcAI allowance.'
      : null;

  Future<void> refreshAiSettings(String token, String mac) async {
    final session = _sessionGeneration;
    await listApiKeys(token);
    // Do not start a request with a previous account's token after sign-out.
    if (_disposed || session != _sessionGeneration) return;
    await getModel(token, mac);
  }

  /// Whether a specific provider has a saved key.
  bool hasApiKey(String provider) {
    final info = _apiKeys[provider.toLowerCase()];
    return info is Map && info['active'] == true;
  }

  /// Get the last 4 chars of a saved key for display.
  String? apiKeyLast4(String provider) {
    final info = _apiKeys[provider.toLowerCase()];
    final last4 = info is Map ? info['last4'] : null;
    return last4 is String && RegExp(r'^[a-zA-Z0-9_-]{4}$').hasMatch(last4)
        ? last4
        : null;
  }

  /// Whether the saved key for [provider] is currently enabled (in use).
  /// Defaults to true when a key exists but no flag is present.
  bool apiKeyEnabled(String provider) {
    if (!InitialReleaseAi.allowsProvider(provider)) return false;
    final info = _apiKeys[provider.toLowerCase()];
    if (info is! Map || info['active'] != true) return false;
    return info['enabled'] != false;
  }

  /// Turns usage of a saved key on/off without deleting it.
  Future<bool> toggleApiKey(String token, String provider, bool enabled) async {
    return _changeApiKey(token, 'toggle', {
      'provider': provider.toLowerCase(),
      'enabled': enabled,
    });
  }

  /// List all saved API keys. Returns provider → { active, last4 }.
  Future<Map<String, dynamic>> listApiKeys(String token) async {
    if (_keysSaving) return apiKeys;
    final generation = ++_keyGeneration;
    _keysLoading = true;
    _keysVerified = false;
    _apiKeysError = null;
    notifyListeners();
    try {
      final resp = await _client.get(
        Uri.parse('$_baseUrl/ai/apikey/list'),
        headers: {'Authorization': 'Bearer $token'},
      );
      if (generation != _keyGeneration) return {};
      _assertSuccess(resp);
      final data = jsonDecode(resp.body);
      final keysMap = (data is Map && data['ok'] == true) ? data['keys'] : null;
      if (keysMap is! Map) throw const FormatException('Invalid key metadata');
      final clean = <String, dynamic>{};
      for (final entry in keysMap.entries) {
        // Retain Google metadata solely to let an owner remove a legacy key.
        if (!['openai', 'anthropic', 'google'].contains(entry.key)) continue;
        final value = entry.value;
        if (value is! Map ||
            value['active'] is! bool ||
            (value['enabled'] != null && value['enabled'] is! bool)) {
          throw const FormatException('Invalid key metadata');
        }
        clean[entry.key] = {
          'active': value['active'],
          'enabled': value['enabled'] != false,
          'last4':
              value['last4'] is String &&
                  RegExp(r'^[a-zA-Z0-9_-]{4}$').hasMatch(value['last4'])
              ? value['last4']
              : null,
        };
      }
      _apiKeys = clean;
      _keysVerified = true;
      return apiKeys;
    } catch (_) {
      if (generation == _keyGeneration) {
        _apiKeysError = 'Could not confirm billing. Please try again.';
      }
      return apiKeys;
    } finally {
      if (generation == _keyGeneration) {
        _keysLoading = false;
        notifyListeners();
      }
    }
  }

  /// Save an API key for a provider. Backend validates the key first.
  Future<bool> saveApiKey(String token, String provider, String key) async {
    return _changeApiKey(token, 'save', {
      'provider': provider.toLowerCase(),
      'key': key,
    });
  }

  /// Delete a saved API key for a provider.
  Future<bool> deleteApiKey(String token, String provider) async {
    return _changeApiKey(token, 'delete', {'provider': provider.toLowerCase()});
  }

  Future<bool> _changeApiKey(
    String token,
    String action,
    Map<String, dynamic> body,
  ) async {
    if (_keysSaving || _modelSaving) return false;
    final provider = body['provider'];
    final legacyRemoval =
        provider == 'google' &&
        (action == 'delete' || action == 'toggle' && body['enabled'] == false);
    if (provider is! String ||
        (!InitialReleaseAi.allowsProvider(provider) && !legacyRemoval)) {
      _apiKeysError =
          'This AI provider is unavailable in this release. Use OpenAI or Anthropic.';
      notifyListeners();
      return false;
    }
    final generation = ++_keyGeneration;
    final session = _sessionGeneration;
    _keysSaving = true;
    _keysLoading = false;
    _keysVerified = false;
    _apiKeysError = null;
    // Invalidate any capability read that began with the previous payer.
    _modelGeneration++;
    _modelReady = false;
    _modelLoading = false;
    notifyListeners();
    var succeeded = false;
    try {
      final resp = await _client.post(
        Uri.parse('$_baseUrl/ai/apikey/$action'),
        headers: _jsonAuthHeaders(token),
        body: jsonEncode(body),
      );
      if (generation != _keyGeneration) return false;
      _assertSuccess(resp);
      final data = jsonDecode(resp.body);
      if (data is! Map || data['ok'] != true) {
        throw const FormatException('Key change not confirmed');
      }
      succeeded = true;
    } catch (_) {
      if (generation == _keyGeneration) {
        _apiKeysError = 'Could not confirm the key change. Please try again.';
      }
    } finally {
      if (generation == _keyGeneration) {
        _keysSaving = false;
        notifyListeners();
      }
    }
    if (session != _sessionGeneration || _disposed) return false;
    if (succeeded) {
      await listApiKeys(token);
      final mac = _modelMac ?? currentMac;
      if (session == _sessionGeneration && !_disposed && mac != null) {
        await getModel(token, mac);
      }
    }
    return succeeded;
  }

  void _setLoading(bool value) {
    _isLoading = value;
    notifyListeners();
  }

  void _setError(String message) {
    _error = message;
    logDebug('CalcAI Cloud: $message');
    notifyListeners();
  }

  void _clearError() {
    _error = null;
  }

  /// Converts exceptions to concise, user-friendly messages.
  String _friendlyError(dynamic e) {
    if (e is CloudException) {
      return switch (e.message) {
        'provider_unavailable' => InitialReleaseAi.unavailableMessage,
        'fast_mode_funding_changed' =>
          'Billing changed. Refresh and turn Fast mode on again.',
        'fast_mode_requires_supported_personal_key' =>
          'Fast mode is not available with CalcAI allowance yet.',
        'provider_key_unavailable' =>
          'Could not verify your provider key. Please try again.',
        _ => e.message,
      };
    }
    final msg = e.toString();
    if (msg.contains('SocketException') || msg.contains('HandshakeException')) {
      return 'Network error — check your internet connection.';
    }
    if (msg.contains('TimeoutException')) {
      return 'Request timed out. Please try again.';
    }
    if (msg.contains('FormatException')) {
      return 'Unexpected server response.';
    }
    return msg.replaceAll('Exception: ', '');
  }

  /// Resets all cached state. Useful when switching users or signing out.
  void reset() {
    _client.invalidate();
    _sessionGeneration++;
    _keyGeneration++;
    _apiKeys = {};
    _keysVerified = false;
    _keysLoading = false;
    _keysSaving = false;
    _apiKeysError = null;
    _modelGeneration++;
    _modelMac = null;
    _modelReady = false;
    _modelLoading = false;
    _modelSaving = false;
    _modelError = null;
    _modelUnavailableFromServer = false;
    _currentMac = null;
    _devices = [];
    _deviceInfo = null;
    _modelInfo = null;
    _modelCatalog = fallbackAiModels;
    _catalogLoadedAt = null;
    _customContext = '';
    _contextGeneration++;
    _contextMac = null;
    _contextSaving = false;
    _contextError = null;
    _contextSnapshot = null;
    _contextConflict = false;
    _notesGeneration++;
    _notesSaving = false;
    _notesConflict = false;
    _notesRequiresRefresh = false;
    _notes = null;
    _historyGeneration++;
    _historyClearGeneration++;
    _historyClearing = false;
    _historyLoading = false;
    _historyLoaded = false;
    _historyRefresh = null;
    _dashboardRefresh = null;
    _historyMac = null;
    _historyLimit = 0;
    _history = [];
    usageTracker.clear();
    _usageSession = null;
    _error = null;
    _historyError = null;
    _notesError = null;
    _isLoading = false;
    _deviceRevoked = false;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _auth?.removeListener(_syncAuthUsage);
    usageTracker.removeListener(notifyListeners);
    usageTracker.dispose();
    _keyGeneration++;
    _client.close();
    super.dispose();
  }
}

/// Exception type for non-2xx HTTP responses from the CalcAI API.
class CloudException implements Exception {
  /// The HTTP status code returned by the server.
  final int statusCode;

  /// A human-readable error description.
  final String message;

  const CloudException(this.statusCode, this.message);

  @override
  String toString() => 'CloudException($statusCode): $message';
}
