/// Fingerly for Flutter.
///
/// # This package collects nothing
///
/// That is the design, not a limitation. Every signal worth having on a phone
/// is unreachable from Dart: the native integrity checks, the DeviceCheck
/// token Apple signs, the TLS chain the app was actually served. A method
/// channel can reach none of them.
///
/// So a plugin that collected what it *could* reach from Dart would report a
/// jailbroken, instrumented device as clean — which is worse than reporting
/// nothing, because a customer would believe it. This package calls the native
/// SDK and hands back what it produced.
///
/// The consequence worth stating: the collection logic lives in one place per
/// platform, in Swift and in Kotlin, and improving it improves Flutter, React
/// Native and native apps at the same time rather than three times over. What
/// the signals mean is decided on the server, and nothing here reaches a
/// conclusion of its own.
///
/// ```dart
/// import 'package:fingerly_flutter/fingerly_flutter.dart';
///
/// final fingerly = await Fingerly.load(apiKey: 'fly_pk_production_…');
/// // From the consent tool, once the user has agreed (or you know none is
/// // required).
/// await fingerly.setConsent(ConsentState.granted);
/// final result = await fingerly.identify(tag: 'checkout');
///
/// // Send result.requestId to your backend and make the decision there.
/// ```
library fingerly;

import 'dart:convert';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart';

import 'src/types.dart';

export 'src/constants.dart';
export 'src/types.dart';

/// The channel name. Matches `FingerlyPlugin.swift` and the Kotlin equivalent;
/// a mismatch is a call that never arrives rather than a compile error, which
/// is why it is a constant in one place rather than a literal in three.
const _channelName = 'io.fingerly.sdk/flutter';

const _channel = MethodChannel(_channelName);

/// Which platform this SDK reports as.
///
/// The host is named as well as the toolkit — `flutter-ios`, not `flutter` —
/// because the server maps an SDK platform onto one of three scoring profiles
/// by looking for `ios` or `android` in the string. A Flutter app that does not
/// say which one it is running on is scored against browser weights, where
/// `jailbreak` is not a signal at all and everything the native SDK went to the
/// trouble of collecting is worth nothing.
///
/// See `models.RiskPlatformFor` on the server.
/// `defaultTargetPlatform` rather than `dart:io`'s `Platform`, because importing
/// `dart:io` makes this library fail to compile for web — and a package that
/// cannot be *imported* on a platform it does not support is worse than one
/// that simply does nothing there.
String _platformName() => defaultTargetPlatform == TargetPlatform.android
    ? 'flutter-android'
    : 'flutter-ios';

/// The message shown when the plugin is not registered.
///
/// Worth being specific about, because this is the failure every Flutter
/// integration hits first and `MissingPluginException` tells nobody what to do
/// about it.
const _missingPlugin =
    'The fingerly plugin is not registered on this platform. Run `flutter clean` '
    'and rebuild — this package cannot collect anything without the native SDK, '
    'and collecting a subset from Dart would report a compromised device as clean.';

/// The consent this package last handed to the native SDK.
///
/// Library state rather than a field, because the native bridge keeps one
/// client per process: every [Fingerly] talks to it, and a second
/// [Fingerly.load] changes the state for all of them.
ConsentState _consent = ConsentState.pending;

/// A configured client.
class Fingerly {
  const Fingerly._();

  /// The Flutter plugin package version (`pubspec.yaml`).
  static const String pluginVersion = '1.0.0';

  /// Configure the SDK from a [FingerlyConfig] and return a client.
  ///
  /// Equivalent to [load], accepting a typed configuration object.
  static Future<Fingerly> configure(FingerlyConfig config) async {
    final projectNumber = config.playIntegrityCloudProjectNumber;
    if (projectNumber != null && projectNumber <= 0) {
      throw ArgumentError.value(
        projectNumber,
        'playIntegrityCloudProjectNumber',
        'must be a positive number',
      );
    }

    await _invokeVoid('configure', {
      'apiKey': config.apiKey,
      // Empty means "use the native default". Not null: the native signature
      // takes a non-null string, and a null across the channel fails the
      // argument check rather than falling back.
      'endpoint': config.endpoint,
      'platform': _platformName(),
      'consent': config.consent.name,
      // Sent only when set. Safely ignored on iOS.
      if (projectNumber != null)
        'playIntegrityCloudProjectNumber': projectNumber,
    });

    _consent = config.consent;
    return const Fingerly._();
  }

  /// Configure the SDK and return a client.
  ///
  /// The key is a **publishable** SDK key from the dashboard, and it is safe in
  /// a shipped binary — it is scoped to the app identifiers you list. A secret
  /// key is refused when it arrives from a client, so pasting one in does not
  /// work by design.
  ///
  /// [consent] is the state to start from, [ConsentState.pending] by default:
  /// call [setConsent] once the app's consent tool has an answer, and until
  /// it is [ConsentState.granted], [identify] and [collect] throw
  /// [FingerlyConsentException]. Pass [ConsentState.granted] here only once
  /// collection is permitted for this user: they consented, or the law that
  /// applies to them does not require consent. A GDPR lawful basis such as
  /// legitimate interest is not enough on its own. Loading
  /// collects and sends nothing, whatever the consent, and the state passed
  /// here replaces whatever the native SDK held before.
  ///
  /// [playIntegrityCloudProjectNumber] is Android only: your Google Cloud
  /// project number, the one linked to the app in Play Console, to add Play
  /// Integrity verdicts to events (server ADR 0026). It takes effect only when
  /// the app also links `io.fingerly:fingerly-play-integrity`, or registers a
  /// provider of its own; a number without either throws a [FingerlyException]
  /// and keeps the previous configuration. Ignored on iOS. Null, the default,
  /// leaves Play Integrity off. Anything that is not a
  /// positive number throws an [ArgumentError] before anything is configured.
  static Future<Fingerly> load({
    required String apiKey,
    String endpoint = '',
    ConsentState consent = ConsentState.pending,
    int? playIntegrityCloudProjectNumber,
  }) =>
      configure(
        FingerlyConfig(
          apiKey: apiKey,
          endpoint: endpoint,
          consent: consent,
          playIntegrityCloudProjectNumber: playIntegrityCloudProjectNumber,
        ),
      );

  /// The consent last given to the native SDK, by [load], [configure] or
  /// [setConsent].
  ConsentState get consent => _consent;

  /// Record the user's answer, as the consent tool reports it.
  ///
  /// Safe to repeat. [consent] changes straight away and the native SDK is
  /// told in the order calls were made, so an [identify] started after this
  /// call sees the new state whether or not the returned future was awaited.
  /// It also applies to a call already in flight: withdrawing consent stops a
  /// running [identify] before it starts another source or submits, and that
  /// call throws [FingerlyConsentException].
  Future<void> setConsent(ConsentState state) {
    _consent = state;
    return _invokeVoid('setConsent', {'state': state.name});
  }

  /// Collect and submit a single-pass `v: 3` identification.
  ///
  /// Returns the server's answer, not a receipt for one: the request ID, the
  /// state, the [IdentifyResult.visitor] and the [IdentifyResult.risk]. When
  /// [IdentifyVisitor.identifiable] is `false`, [IdentifyVisitor.id] is null
  /// and [IdentifyVisitor.isNew] is `false`. [IdentifyResult.risk] is null
  /// when the check was not scored or the key hides the score. To inspect
  /// local device signals without submitting to the server, call [collect].
  ///
  /// Pass `automatic: true` for a call the app makes on its own rather than
  /// in answer to the user (on start, on a timer, on returning to the
  /// foreground). An automatic call joins an identification already in
  /// flight instead of starting another, and waits out a transient failure
  /// instead of repeating it at once.
  ///
  /// Throws [FingerlyConsentException] while consent is not granted.
  Future<IdentifyResult> identify({
    String? tag,
    bool automatic = false,
  }) async {
    final raw = await _invoke<String>('identify', {
      'tag': tag,
      'submit': true,
      'automatic': automatic,
    });
    return IdentifyResult.fromJson(_decode(raw));
  }

  /// Run the sources and assemble the report locally, without submitting.
  ///
  /// Useful on its own: a debug screen, or seeing exactly what would be sent
  /// before agreeing to send it. Needs no key, but does need consent: throws
  /// [FingerlyConsentException] without it.
  Future<SignalReport> collect() async {
    final raw = await _invoke<String>('collect');

    return SignalReport.fromJson(_decode(raw));
  }

  /// The native SDK's version, which is the one that did the collecting.
  static Future<String> nativeVersion() => _invoke<String>('sdkVersion');

  /// Atomically erase the local `install_id` and hardware attestation key state
  /// kept by the native SDK on this device.
  ///
  /// **Strictly for user-initiated GDPR / privacy erasure and account
  /// deletion.** Wipes both the local `install_id` record and local hardware
  /// attestation key state (`Application Support/io.fingerly.sdk/` container
  /// files and App Attest key state on iOS; the `install_id` record and
  /// persistent `AndroidKeyStore` v3 ECDSA signing key on Android). On iOS a
  /// future re-consented session starts unlinked from any prior visitor ID.
  /// On Android, also have your backend call the management API's "Erase a
  /// visitor": until then, on a phone that passes hardware attestation, the
  /// `ANDROID_ID` digest can still lead the next report back to the old
  /// visitor ID.
  ///
  /// Do **not** call this method during routine sign-out, user switching, or
  /// session rotation: unnecessary resets force hardware key re-attestation and
  /// repeated `install_id` rotation (`>= 3` distinct IDs on a hardware key
  /// within 24 hours triggers `tampering` churn detection).
  ///
  /// Needs no [load] and no consent, sends nothing over the network, and
  /// completes once neither the `install_id` record nor local attestation key
  /// state remains (including when nothing was stored). To stop identifying
  /// after erasure as well, set consent to [ConsentState.denied] first so a
  /// call already in flight cannot write a fresh record.
  ///
  /// Throws a [FingerlyException] when the delete fails, or when the native
  /// SDK in the app predates this call.
  static Future<void> deleteStoredIdentity() async {
    try {
      await _invokeVoid('deleteStoredIdentity');
    } on FingerlyException catch (error) {
      // The channel cannot tell a plugin that is not registered from one
      // whose native SDK predates this method, and the second is the likelier
      // cause here, so the message names both.
      if (error.message == _missingPlugin) {
        throw const FingerlyException(
          'deleteStoredIdentity is not available in the native Fingerly SDK '
          'on this platform, or the plugin is not registered',
        );
      }
      rethrow;
    }
  }
}

/// Call the native side and insist on an answer.
///
/// Separate from [_invokeVoid] rather than one generic function with a null
/// check, because "returned null" is a failure for `identify` and the expected
/// outcome for `configure` — and `T == void` is not something Dart's type
/// system lets a single function ask about.
Future<T> _invoke<T>(String method, [Map<String, dynamic>? arguments]) async {
  final result =
      await _guard(() => _channel.invokeMethod<T>(method, arguments));

  if (result == null) {
    throw const FingerlyException('The SDK produced no report');
  }
  return result;
}

/// The native JSON as an object, or a [FingerlyException].
///
/// A `FormatException` or a `TypeError` out of `identify()` would escape an
/// `on FingerlyException` handler, which is the one every caller writes.
Map<String, dynamic> _decode(String raw) {
  final Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } on FormatException {
    throw const FingerlyException('The SDK produced an unreadable report');
  }
  if (decoded is Map<String, dynamic>) return decoded;
  throw const FingerlyException('The SDK produced an unreadable report');
}

/// Call the native side for its effect.
Future<void> _invokeVoid(String method, [Map<String, dynamic>? arguments]) =>
    _guard(() => _channel.invokeMethod<void>(method, arguments));

/// Turn the channel's failures into ones a caller can act on.
Future<R?> _guard<R>(Future<R?> Function() body) async {
  try {
    return await body();
  } on MissingPluginException {
    throw const FingerlyException(_missingPlugin);
  } on PlatformException catch (error) {
    if (error.code == FingerlyConsentException.consentRequired) {
      throw FingerlyConsentException(_refusedConsent(error));
    }

    // The native bridges set the error code to the HTTP status where there was
    // one, so a caller can tell a wrong key from an exhausted account without
    // parsing a message. Negative codes (`-1`, `-3`) are local native sentinels.
    throw FingerlyException(
      error.message ?? 'The submission could not be sent',
      status: _httpStatus(error.code),
      retryAfter: _retryAfter(error),
    );
  }
}

int? _httpStatus(String code) {
  final parsed = int.tryParse(code);
  return parsed != null && parsed > 0 ? parsed : null;
}

/// The wait a native transport failure carried, from `details.retryAfterMs`.
Duration? _retryAfter(PlatformException error) {
  final details = error.details;
  final wait = details is Map ? details['retryAfterMs'] : null;
  return wait is num && wait.isFinite && wait >= 0
      ? Duration(milliseconds: wait.round())
      : null;
}

/// The state behind a native `consent_required` refusal.
///
/// The iOS plugin sends it in `details`. The Android plugin sends a code and a
/// message only, and the message ends with the state in a fixed form. Anything
/// unreadable is [ConsentState.pending], which is what the native SDKs read an
/// unknown state as.
ConsentState _refusedConsent(PlatformException error) {
  final details = error.details;
  final fromDetails =
      details is Map ? ConsentState.tryParse(details['state']) : null;
  if (fromDetails != null) return fromDetails;

  final match = RegExp(r'\(consent is (\w+)\)').firstMatch(error.message ?? '');
  return ConsentState.tryParse(match?.group(1)) ?? ConsentState.pending;
}
