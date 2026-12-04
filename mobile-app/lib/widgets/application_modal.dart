import 'package:flutter/material.dart';
import 'primitives.dart';
import '../theme/app_icons.dart';
import '../theme/app_theme.dart';
import '../theme/tokens.dart';
import '../utils/action_feedback.dart';
import '../utils/error_mapper.dart';

/// Compose and send an application / offer.
///
/// CONTRACT — the modal owns the outcome
/// -------------------------------------
/// [onSubmit] does the work and nothing else: it returns normally on success
/// and THROWS on failure. It must not show messages of its own.
///
/// The previous contract was the inverse and unenforceable — this widget
/// swallowed every exception with `catch (_)` and a comment claiming "the
/// caller already showed a message", while the caller handled exactly one
/// exception type. Anything else (a rejected write, an expired session, a
/// dropped connection) reset the spinner and said nothing at all. Ownership now
/// sits in one place, so there is no assumption left to be wrong about.
class ApplicationModal extends StatefulWidget {
  final String title;
  final String type; // 'job', 'request', or 'offer'

  /// Performs the submission. Throws to report failure; must not show UI.
  final Future<void> Function(String message) onSubmit;

  const ApplicationModal({
    super.key,
    required this.title,
    required this.type,
    required this.onSubmit,
  });

  @override
  State<ApplicationModal> createState() => _ApplicationModalState();
}

class _ApplicationModalState extends State<ApplicationModal> {
  final _messageController = TextEditingController();
  bool _isSubmitting = false;

  /// The last failure, rendered in place. Null while the sheet is clean.
  AppFailure? _failure;

  @override
  void dispose() {
    _messageController.dispose();
    super.dispose();
  }

  String get _headerTitle {
    switch (widget.type) {
      case 'job':
        return 'Apply for Job';
      case 'request':
        return 'Send Offer';
      case 'offer':
        return 'Request Service';
      default:
        return 'Send Offer';
    }
  }

  /// Action verb on the submit button — MUST match the header per post type,
  /// so a "job" never shows "Apply for Job" above a "Send Offer" button.
  String get _submitLabel {
    switch (widget.type) {
      case 'job':
        return 'Apply';
      case 'request':
        return 'Send Offer';
      case 'offer':
        return 'Request Service';
      default:
        return 'Send Offer';
    }
  }

  String get _messagePlaceholder {
    switch (widget.type) {
      case 'job':
        return 'Introduce yourself and explain why you\'re a great fit…';
      case 'request':
        return 'Tell them about yourself or ask any questions (optional)';
      case 'offer':
        return 'Add any questions or comments about the offer…';
      default:
        return 'Add a message (optional)';
    }
  }

  /// The success line, matched to what the user thinks they just did.
  String get _successMessage {
    switch (widget.type) {
      case 'job':
        return 'Application sent';
      case 'offer':
        return 'Request sent';
      default:
        return 'Offer sent';
    }
  }

  void _submit() async {
    setState(() {
      _isSubmitting = true;
      _failure = null;
    });
    try {
      await widget.onSubmit(_messageController.text.trim());
      if (!mounted) return;
      // Confirm on the way out: the sheet closing on its own is not, by itself,
      // evidence that anything reached the server.
      Navigator.pop(context);
      ActionFeedback.success(context, _successMessage);
    } catch (e) {
      if (!mounted) return;
      // Reported INSIDE the sheet rather than as a snackbar, so the message the
      // user typed survives and "try again" costs one tap instead of retyping.
      setState(() {
        _isSubmitting = false;
        _failure = ErrorMapper.toFailure(e, context: ErrorContext.apply);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Container(
      decoration: BoxDecoration(
        color: isDark ? AppTheme.darkSurface : AppTheme.lightSurface,
        borderRadius: AppRadius.sheetTop,
      ),
      // The handle and header sit ABOVE the scroll view, never inside it. A
      // scroll view that overflows claims every vertical drag that starts in
      // it, so a handle inside one cannot move the sheet. See [SheetHandle].
      //
      // No keyboard inset here: the caller (post_flows) already lifts the
      // whole sheet above the keyboard. Adding it again inside put a
      // keyboard-sized blank under the Send button.
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SheetHandle(margin: EdgeInsets.zero),
                const SizedBox(height: 24),
                Row(
                  children: [
                    const IconBadge(AppIcons.send, color: AppTheme.primaryAccent),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _headerTitle,
                            style: Theme.of(context).textTheme.headlineSmall,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            widget.title,
                            style: Theme.of(context).textTheme.bodyMedium,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [

                  // Message Field
                  Row(
                    children: [
                      Text('Message', style: Theme.of(context).textTheme.titleMedium),
                      const SizedBox(width: 6),
                      Text(
                        '(optional)',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary,
                            ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _messageController,
                    maxLines: 4,
                    decoration: InputDecoration(
                      hintText: _messagePlaceholder,
                      hintMaxLines: 3,
                    ),
                  ),
                  const SizedBox(height: 24),

                  // Failure, stated in place. The sheet stays open and the typed
                  // message is preserved, so retrying costs a single tap.
                  if (_failure != null) ...[
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: AppTheme.errorRed.withValues(alpha: 0.10),
                        borderRadius: AppRadius.mdAll,
                        border: Border.all(
                          color: AppTheme.errorRed.withValues(alpha: 0.35),
                        ),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Padding(
                            padding: EdgeInsets.only(top: 1),
                            child: Icon(AppIcons.error,
                                color: AppTheme.errorRed, size: 19),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  _failure!.title,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w700,
                                    fontSize: 14,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  _failure!.message,
                                  style: const TextStyle(fontSize: 13, height: 1.35),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                  ],

                  // Submit Button
                  SizedBox(
                    width: double.infinity,
                    height: 52,
                    child: ElevatedButton(
                      onPressed: _isSubmitting ? null : _submit,
                      child: _isSubmitting
                          ? const SizedBox(
                              width: 24,
                              height: 24,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : Text(
                              _failure == null ? _submitLabel : 'Try again',
                              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                            ),
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
