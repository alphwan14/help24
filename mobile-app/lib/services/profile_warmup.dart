import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/payout_models.dart';
import 'agent_code_service.dart';
import 'payout_service.dart';
import 'profile_snapshot_cache.dart';
import 'reputation_service.dart';
import 'user_profile_service.dart';
import 'verification_service.dart';

/// EVERYTHING PROFILE SHOWS IS ASKED FOR BEFORE PROFILE IS SHOWN.
///
/// Signing in used to land on a Profile that grew in front of the person:
/// the plain profile first, then (the server having said "provider") the
/// Business rows, then "Get ready to work", then "Who helped you join?"
/// (owner report from the S20+, 2026-12-07). Sign-out clears
/// [ProfileSnapshotCache], so a fresh sign-in had nothing to open from.
///
/// [prime] asks for all of it at once while the sign-in screen is still up
/// (its spinner is already showing), and stores the answers where Profile
/// reads its first frame. Profile still refreshes in the background.
class ProfileWarmup {
  ProfileWarmup._();

  /// How long sign-in may wait for this. Past it the sign-in finishes anyway
  /// and Profile holds its sections until the answers land (never a guess).
  static const Duration budget = Duration(seconds: 4);

  /// Reads the profile row, the two setup facts, the agent-code window and
  /// the stats row's reputation for [uid]. Never throws.
  static Future<void> prime(String uid) async {
    if (uid.isEmpty) return;
    try {
      await Future.wait<void>([
        UserProfileService.primeOwnRow(uid),
        readSetupFacts(uid).then((f) => ProfileSnapshotCache.rememberSetup(uid, f)),
        readAgentWindow(uid),
        ReputationService.getResult(uid),
      ]).timeout(budget);
    } catch (e) {
      debugPrint('[ProfileWarmup] incomplete for $uid: $e');
    }
  }

  /// The identity check and the payout number: the two setup facts the
  /// profile row does not carry. A read that fails keeps the last known
  /// answer ([ProfileSnapshotCache.setup]) rather than inventing one.
  static Future<ProfileSetupFacts> readSetupFacts(String uid) async {
    final cached = ProfileSnapshotCache.setup(uid);
    var payoutAvailable = true;

    Future<bool?> idVerified() async {
      try {
        return (await VerificationService.myStatus()).idVerified;
      } catch (_) {
        return cached?.idVerified;
      }
    }

    Future<bool?> hasPayout() async {
      try {
        final destinations = await PayoutService.listDestinations(uid);
        return destinations.any((d) => d.status == PayoutDestinationStatus.active);
      } on PayoutException catch (e) {
        if (e.featureUnavailable) {
          payoutAvailable = false;
          return null;
        }
        return cached?.hasPayout;
      } catch (_) {
        return cached?.hasPayout;
      }
    }

    final results = await Future.wait([idVerified(), hasPayout()]);
    return ProfileSetupFacts(
      idVerified: results[0],
      hasPayout: results[1],
      payoutAvailable: payoutAvailable,
    );
  }

  /// Whether "Who helped you join?" applies (first 3 days). Stored, and
  /// returned; null when the server could not say.
  static Future<bool?> readAgentWindow(String uid) async {
    final credit = await AgentCodeService.myCredit();
    if (credit == null) return null;
    ProfileSnapshotCache.rememberAgentWindow(uid, credit.canChange);
    return credit.canChange;
  }
}
