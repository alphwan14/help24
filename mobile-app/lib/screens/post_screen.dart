import 'dart:typed_data';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import '../utils/one_at_a_time.dart';
import 'package:provider/provider.dart';
import '../theme/app_icons.dart';
import 'package:image_picker/image_picker.dart';
import '../models/category_schema.dart';
import '../models/job_flow.dart';
import '../models/offer_flow.dart';
import '../models/place.dart';
import '../models/post_model.dart';
import '../models/request_flow.dart';
import '../providers/app_provider.dart';
import '../providers/auth_provider.dart';
import '../providers/location_provider.dart';
import '../services/auth_service.dart';
import '../services/category_schema_service.dart';
import '../services/location_registry.dart';
import '../services/profession_registry.dart';
import '../services/profile_snapshot_cache.dart';
import '../services/user_profile_service.dart';
import '../services/verification_service.dart';
import '../theme/app_theme.dart';
import '../theme/tokens.dart';
import '../utils/error_mapper.dart';
import '../utils/format_utils.dart';
import '../utils/post_intent.dart';
import '../widgets/primitives.dart';
import '../widgets/finding_help_view.dart';
import '../widgets/location_experience.dart';
import '../widgets/location_picker.dart';
import '../widgets/post_preview_card.dart';
import '../widgets/schema_question_flow.dart';
import 'place_picker_screen.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart' show LatLng;
import '../widgets/vetting_gate.dart';

/// Represents a selected image with cross-platform support
class SelectedImage {
  final XFile file;
  final Uint8List? bytes; // For web preview
  final String name;

  SelectedImage({required this.file, this.bytes, required this.name});
}

/// THE COMPOSER. A route, not a body swap.
///
/// ── What it used to be ──────────────────────────────────────────────────
/// `HomeScreen` held a `bool _showPostScreen` and rendered this instead of the
/// tab stack. It worked, but it was the only screen in the app that was not a
/// route, and it cost three things:
///
///   * **Back meant "abandon".** The shell wrapped it in a `PopScope` that
///     dropped the whole composer on the first back press — from any step. The
///     header shows a back ARROW on every step after the first, so the visible
///     control went back one step and the system control threw the form away.
///     A half-finished post with photos attached, gone, no confirmation.
///   * **No back stack of its own**, so nothing inside could push and return.
///   * Every piece of shell chrome — the FAB, the bottom bar, the outer
///     `PopScope`'s `canPop` — carried a `_showPostScreen` term, because the
///     shell had to keep pretending this screen was not on top of it.
///
/// ── What it is now ──────────────────────────────────────────────────────
/// A pushed route that owns its own back behaviour:
///
///   * **System back mirrors the visible back arrow** — one step at a time,
///     leaving only from the first step, where nothing has been filled in yet.
///     No confirmation dialog is needed because nothing is discarded.
///   * **The ✕ still closes**, immediately and deliberately. `Navigator.pop`
///     is imperative and is not intercepted by [PopScope], which is exactly the
///     distinction wanted: ✕ means "I am done here", back means "back".
///
/// ── The result it pops with ─────────────────────────────────────────────
/// `true` when a listing was actually created, nothing when the person left
/// without posting. The caller uses that to decide where they land: after a
/// successful post they go to Discover to watch it arrive; after a cancel they
/// return to whatever they were doing, which the body swap could not do because
/// it had no idea what that was.
class PostScreen extends StatefulWidget {
  const PostScreen({super.key});

  @override
  State<PostScreen> createState() => _PostScreenState();
}

class _PostScreenState extends State<PostScreen> {
  /// The step on screen. EVERY move between steps (Continue, back, the
  /// one-tap auto-advance, the nudge's switch) goes through the setter, and the
  /// setter puts the keyboard away.
  ///
  /// A text step's keyboard used to outlive it: seen on the S20+ after "Post as
  /// an offer", which jumps from the title to the next question with the title
  /// field still focused, so the keyboard covered the new step until a tap
  /// elsewhere. A step that wants the keyboard (an empty title) still gets it:
  /// its autofocus runs as the new step builds, after this.
  int _step = 0;
  int get _currentStep => _step;
  set _currentStep(int value) {
    if (value != _step) FocusManager.instance.primaryFocus?.unfocus();
    _step = value;
  }

  PostType? _selectedType;

  /// The person chose (or switched) the kind themselves. Until then the
  /// role-based default may still be corrected by a late profile read.
  bool _typeTouched = false;

  /// The kind the person said to keep when the nudge suggested the other one.
  /// The nudge stays quiet for the rest of the post until they switch kind
  /// themselves. See [showPostIntentNudge].
  PostType? _nudgeKeptFor;

  // Form controllers
  final _titleController = TextEditingController();
  final _descriptionController = TextEditingController();
  final _priceController = TextEditingController();
  final _locationController = TextEditingController();

  Category? _selectedCategory;
  Urgency _selectedUrgency = Urgency.flexible;
  PricingType _selectedPricingType = PricingType.task;
  EmploymentType? _selectedEmploymentType;

  /// The chosen location — one value instead of the old city/area string pair.
  /// It carries the label that goes to `posts.location` (identical in shape to
  /// what the app has always written), the city component the filters use, and
  /// the coordinates when the choice came from GPS.
  LocationSelection? _location;
  // Exact job spot pinned on the map (Location Experience, Scenario C):
  // posting must never depend on GPS permission — the map pin is the manual
  // path, and it wins over the silent device position when both exist.
  double? _pinnedLat;
  double? _pinnedLng;
  List<SelectedImage> _selectedImages = [];
  final ImagePicker _picker = ImagePicker();

  /// A REQUEST is published under the finding-help card, from the tap on
  /// "Post Now" until the card closes: true lays the card over the form,
  /// which stays where it was under a light dim.
  /// Offers and jobs keep the button's spinner and the toast.
  ///
  /// The card only shows what the work reports: [_upload] from the real photo
  /// upload, [_postedRequest] when the server confirms. A failure takes the
  /// card away; the form is underneath, exactly as it was, with the error
  /// and Retry.
  bool _findingHelp = false;
  String _findingLine = '';
  ({int done, int total})? _upload;
  PostModel? _postedRequest;

  // Submission state
  bool _isSubmitting = false;
  int _uploadedImages = 0;
  int _totalImages = 0;

  // Smart Posting: category question answers + whether the current run of the
  // wizard includes the guided-questions step. The flag is SNAPSHOTTED when
  // leaving the form step so a late schema fetch can never reshuffle steps
  // mid-flow.
  Map<String, dynamic> _attributes = {};

  // Posting Redesign R-1: request-journey state. Offers and jobs still use the
  // legacy form until R-2/R-3.
  RequestWhen? _when;
  bool? _budgetOpen; // null = not chosen, true = open to offers, false = amount
  bool _includeQuestions = false; // request-path snapshot (set on the When step)
  int _reqAdvanceToken = 0;
  final _categorySearchController = TextEditingController();

  bool get _isRequestFlow => _selectedType == PostType.request;

  List<RequestStepId> get _reqSteps => requestSteps(includeQuestions: _includeQuestions);

  RequestStepId? get _currentReqStep =>
      (_isRequestFlow && _currentStep > 0 && _currentStep <= _reqSteps.length)
          ? _reqSteps[_currentStep - 1]
          : null;

  // Posting Redesign R-2: offer-journey state.
  OfferAvailability? _availability;

  bool get _isOfferFlow => _selectedType == PostType.offer;

  List<OfferStepId> get _offerSteps => offerSteps(includeQuestions: _includeQuestions);

  OfferStepId? get _currentOfferStep =>
      (_isOfferFlow && _currentStep > 0 && _currentStep <= _offerSteps.length)
          ? _offerSteps[_currentStep - 1]
          : null;

  // Posting Redesign R-3: job-journey state.
  JobStart? _start;

  bool get _isJobFlow => _selectedType == PostType.job;

  List<JobStepId> get _jobSteps => jobSteps(includeQuestions: _includeQuestions);

  JobStepId? get _currentJobStep =>
      (_isJobFlow && _currentStep > 0 && _currentStep <= _jobSteps.length)
          ? _jobSteps[_currentStep - 1]
          : null;

  /// Price actually submitted/previewed. Requests honor Budget semantics
  /// ("Open to offers" → 0); offers/jobs read the plain field as before.
  double get _effectivePrice => _isRequestFlow
      ? requestPrice(openToOffers: _budgetOpen != false, budgetText: _priceController.text)
      : (double.tryParse(_priceController.text) ?? 0);

  /// Switch intent — per-intent state must never leak across intents (e.g. a
  /// request's "Right now" urgency leaking into an offer post).
  void _selectType(PostType type) {
    setState(() {
      if (type != _selectedType) {
        _when = null;
        _budgetOpen = null;
        _availability = null;
        _start = null;
        _includeQuestions = false;
        _selectedUrgency = Urgency.flexible;
        _attributes = {};
        // Sensible money default per intent: salary is monthly, services per task.
        _selectedPricingType =
            type == PostType.job ? PricingType.month : PricingType.task;
      }
      _selectedType = type;
    });
  }

  /// The provider's verification status, read once when the screen opens so
  /// picking a vetted category can ask for verification without a wait.
  /// Re-read after the sheet is shown, in case they verified in between.
  Future<VerificationStatus?> _vettingStatus = _readVettingStatus();

  static Future<VerificationStatus?> _readVettingStatus() =>
      VerificationService.myStatus().then<VerificationStatus?>((s) => s).catchError((_) => null);

  /// Provider accounts start on "I offer a service", everyone else on "I need
  /// help". A default, not a decision: one tap switches it.
  ///
  /// "Provider" is the app's one definition, a confirmed profession on the
  /// profile (the first thing ProviderReadiness checks). There is no stored
  /// role. The profile this phone last saw answers before the first frame;
  /// only a phone that has never opened Profile as this account waits for the
  /// network, and a late answer never overrides a choice already made.
  void _preselectType() {
    final uid = context.read<AuthProvider>().currentUserId ?? '';
    final cached = ProfileSnapshotCache.user(uid);
    _selectedType = _defaultTypeFor(cached?.profession);
    if (cached != null || uid.isEmpty) return;
    UserProfileService.getUser(uid).then((profile) {
      if (!mounted || _typeTouched || _currentStep != 0 || profile == null) return;
      final type = _defaultTypeFor(profile.profession);
      if (type != _selectedType) _selectType(type);
    }).catchError((Object _) {
      // The default stays. Nothing about posting depends on this read.
    });
  }

  static PostType _defaultTypeFor(String? profession) =>
      ProfessionRegistry.instance.isConfirmed(profession)
          ? PostType.offer
          : PostType.request;

  /// A tap on one of the step-0 choices: select it and move on, with the same
  /// short pause the category step uses so the selection registers.
  void _chooseType(PostType type) {
    _typeTouched = true;
    _selectType(type);
    _advanceRequestDelayed();
  }

  /// The nudge's one-tap switch: same post, the other kind.
  ///
  /// What both journeys ask for travels: category, title, description,
  /// location, map pin, photos and a typed amount. What only one asks for
  /// ("When?" and the budget choice for a request, a starting price and
  /// availability for an offer) is asked again. So the person lands on the
  /// step after the title in the new journey and walks forward through answers
  /// already filled in. Category answers are cleared, as on any change of
  /// kind: a schema can ask different questions of a request and an offer.
  Future<void> _switchType(PostType to) async {
    // Offering care or in-home work needs a check (migration 135), asked here
    // exactly as picking the category in the offer journey asks it.
    if (to == PostType.offer && _selectedCategory != null) {
      final uid = context.read<AuthProvider>().currentUserId ?? '';
      final vetted = await ensureVettedFor(
        context,
        uid: uid,
        categoryName: _selectedCategory!.name,
        applying: false,
        known: _vettingStatus,
      );
      if (!mounted) return;
      if (!vetted) {
        _vettingStatus = _readVettingStatus();
        return;
      }
    }
    _typeTouched = true;
    _selectType(to);
    setState(() {
      _nudgeKeptFor = null;
      if (to == PostType.offer) {
        // The offer journey snapshots its questions step on leaving the title
        // step, which this jump skips. Requests snapshot on the When step,
        // which is where this lands them.
        _includeQuestions = _activeSchema != null;
        _currentStep = _offerSteps.indexOf(OfferStepId.title) + 2;
      } else {
        _currentStep = _reqSteps.indexOf(RequestStepId.title) + 2;
      }
    });
  }

  /// The nudge for everything written so far (title AND description), or
  /// null to stay quiet.
  PostIntentSuggestion? get _suggestion {
    final chosen = _selectedType;
    if (chosen == null) return null;
    final suggestion = suggestPostType(
      chosen: chosen,
      title: _titleController.text,
      description: _descriptionController.text,
    );
    final show = showPostIntentNudge(
      suggestion: suggestion,
      chosen: chosen,
      keptType: _nudgeKeptFor,
    );
    return show ? suggestion : null;
  }

  Widget _buildTypeNudge() {
    final suggestion = _suggestion;
    final chosen = _selectedType;
    if (suggestion == null || chosen == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: AppSpace.lg),
      child: _TypeNudge(
        suggested: suggestion.type,
        chosen: chosen,
        onSwitch: () => _switchType(suggestion.type),
        onKeep: () => setState(() => _nudgeKeptFor = chosen),
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    _preselectType();
    // Add listeners to trigger rebuild when text changes (for button state)
    _titleController.addListener(_onFormChanged);
    _descriptionController.addListener(_onFormChanged);
    _priceController.addListener(_onFormChanged);
    // Warm the category registry (cache-first, fire-and-forget — never blocks).
    CategorySchemaService.instance.warmUp();
    // Pre-fill the location from what the device already knows (non-blocking,
    // never prevents posting). It must wait for the bundled dataset: the
    // registry loads its asset asynchronously, so a bare post-frame callback
    // runs while it is still empty and the prefill silently resolves nothing.
    LocationRegistry.instance
        .ensureBundled()
        .then((_) => _prefillLocationFromCache());
  }

  bool get _isEmergency => _selectedUrgency == Urgency.urgent;

  String get _postTypeName => (_selectedType ?? PostType.request).name;

  /// The schema for the chosen category, or null when the generic form is all
  /// we need (no schema, or every step filtered out for this type/urgency).
  QuestionSchema? get _activeSchema {
    final cat = _selectedCategory;
    if (cat == null) return null;
    final schema = CategorySchemaService.instance.schemaFor(cat.name);
    if (schema == null) return null;
    final visible = schema.visibleSteps(
      answers: _attributes,
      postType: _postTypeName,
      emergency: _isEmergency,
    );
    return visible.isEmpty ? null : schema;
  }

  int get _totalSteps => _isRequestFlow
      ? 1 + _reqSteps.length
      : _isOfferFlow
          ? 1 + _offerSteps.length
          : _isJobFlow
              ? 1 + _jobSteps.length
              : 3; // pre-selection placeholder (step 0 only)

  /// Answers actually submitted: pruned so hidden conditionals (changed parent
  /// answer, emergency mode) never leak into the post.
  Map<String, dynamic> get _submittableAttributes {
    final cat = _selectedCategory;
    if (cat == null || _attributes.isEmpty) return const {};
    final schema = CategorySchemaService.instance.schemaFor(cat.name);
    if (schema == null) return const {};
    return schema.prunedAnswers(
      answers: _attributes,
      postType: _postTypeName,
      emergency: _isEmergency,
    );
  }

  /// The label written to `posts.location`. "" until a location is chosen.
  String get _locationLabel => _location?.label.trim() ?? '';

  bool get _hasLocation => _locationLabel.isNotEmpty;

  /// Best-effort prefill from what the device already knows. Silent by design:
  /// it never prompts for permission and never blocks the form.
  ///
  /// Two sources, in order of confidence:
  ///   1. a stored coordinate → snapped to the nearest known town. Works with
  ///      no network at all, and is accurate even when the cached city string
  ///      is stale or was never resolved.
  ///   2. the cached city name → resolved through the registry.
  /// Anything unresolvable is left alone; a wrong prefill is worse than none.
  void _prefillLocationFromCache() {
    if (!mounted || _hasLocation) return;
    final provider = context.read<LocationProvider>();
    final registry = LocationRegistry.instance;

    // Best of all: the full record the location capture already resolved —
    // accuracy-gated fix, geocoder answer cross-checked against the map,
    // administrative hierarchy intact. Re-deriving a name from bare
    // coordinates would throw all of that away and re-run the guesswork.
    final stored = provider.record;
    if (stored != null && stored.hasCoordinates) {
      setState(() => _location = stored);
      return;
    }

    final lat = provider.latitude;
    final lng = provider.longitude;
    if (lat != null && lng != null) {
      final near = registry.nearest(lat, lng);
      if (near != null) {
        setState(() => _location = LocationSelection.fromPlace(near)
            .copyWith(latitude: lat, longitude: lng));
        return;
      }
    }

    final cachedCity = provider.city;
    if (cachedCity == null || cachedCity.trim().isEmpty) return;
    final match = registry.resolveLabel(cachedCity);
    if (match != null) {
      setState(() => _location = LocationSelection.fromPlace(match));
    }
  }

  Future<void> _chooseLocation() async {
    final provider = context.read<LocationProvider>();
    final picked = await showLocationPicker(
      context,
      current: _location,
      deviceLatitude: provider.latitude,
      deviceLongitude: provider.longitude,
      title: _isOfferFlow ? 'Where do you work?' : 'Where is this?',
      subtitle: _isOfferFlow
          ? 'Clients nearby find you first.'
          : 'Providers nearby see it first.',
    );
    if (picked != null && mounted) {
      setState(() => _location = picked);
    }
  }

  void _onFormChanged() {
    // Trigger rebuild to update button enabled state
    setState(() {});
  }

  @override
  void dispose() {
    _titleController.removeListener(_onFormChanged);
    _descriptionController.removeListener(_onFormChanged);
    _priceController.removeListener(_onFormChanged);
    _titleController.dispose();
    _descriptionController.dispose();
    _priceController.dispose();
    _locationController.dispose();
    _categorySearchController.dispose();
    super.dispose();
  }

  Future<void> _pickImages() async {
    try {
      final List<XFile> images = await _picker.pickMultiImage(
        maxWidth: 1200,
        maxHeight: 1200,
        imageQuality: 85,
      );
      
      if (images.isNotEmpty) {
        final newImages = <SelectedImage>[];
        for (final img in images) {
          // Read bytes for web preview
          final bytes = await img.readAsBytes();
          
          // Validate file size (max 5MB)
          if (bytes.length > 5 * 1024 * 1024) {
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text('${img.name} is too large (max 5MB)'),
                  behavior: SnackBarBehavior.floating,
                ),
              );
            }
            continue;
          }
          
          // Trust image_picker to return valid images
          // Extension detection happens in StorageService during upload
          
          newImages.add(SelectedImage(
            file: img,
            bytes: bytes,
            name: img.name,
          ));
        }
        
        if (newImages.isNotEmpty) {
          setState(() {
            _selectedImages = [..._selectedImages, ...newImages].take(5).toList();
          });
        }
      }
    } catch (e) {
      debugPrint('[PostScreen] pick images failed: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text("We couldn't open your photos. Please try again."),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  Future<void> _takePhoto() async {
    // Camera not available on web
    if (kIsWeb) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Camera not available on web. Please use gallery.'),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }
    
    try {
      final XFile? image = await _picker.pickImage(
        source: ImageSource.camera,
        maxWidth: 1200,
        maxHeight: 1200,
        imageQuality: 85,
      );
      
      if (image != null && _selectedImages.length < 5) {
        final bytes = await image.readAsBytes();
        
        // Validate file size
        if (bytes.length > 5 * 1024 * 1024) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Image is too large (max 5MB)'),
                behavior: SnackBarBehavior.floating,
              ),
            );
          }
          return;
        }
        
        setState(() {
          _selectedImages.add(SelectedImage(
            file: image,
            bytes: bytes,
            name: image.name,
          ));
        });
      }
    } catch (e) {
      debugPrint('[PostScreen] take photo failed: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text("We couldn't take the photo. Check camera permissions and try again."),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  void _removeImage(int index) {
    setState(() {
      _selectedImages.removeAt(index);
    });
  }

  void _showImageSourceDialog() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    
    // On web, skip dialog and go directly to gallery
    if (kIsWeb) {
      _pickImages();
      return;
    }
    
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (context) => Container(
        padding: const EdgeInsets.all(24),
        decoration: BoxDecoration(
          color: isDark ? AppTheme.darkSurface : AppTheme.lightSurface,
          borderRadius: AppRadius.sheetTop,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SheetHandle(margin: EdgeInsets.zero),
            const SizedBox(height: 24),
            Text(
              'Add Images',
              style: Theme.of(context).textTheme.headlineSmall,
            ),
            const SizedBox(height: 24),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                _ImageSourceOption(
                  icon: AppIcons.camera,
                  label: 'Camera',
                  onTap: () {
                    Navigator.pop(context);
                    _takePhoto();
                  },
                ),
                _ImageSourceOption(
                  icon: AppIcons.gallery,
                  label: 'Gallery',
                  onTap: () {
                    Navigator.pop(context);
                    _pickImages();
                  },
                ),
              ],
            ),
            SizedBox(height: MediaQuery.of(context).padding.bottom + 16),
          ],
        ),
      ),
    );
  }

  /// Build cross-platform image preview widget
  Widget _buildImagePreview(SelectedImage image, {BoxFit fit = BoxFit.cover}) {
    // Use bytes for preview (works on all platforms including web)
    if (image.bytes != null) {
      return Image.memory(
        image.bytes!,
        fit: fit,
        errorBuilder: (context, error, stackTrace) {
          return Container(
            color: AppColors.of(context).surfaceSunken,
            child: Icon(AppIcons.imageBroken,
                color: AppColors.of(context).contentTertiary),
          );
        },
      );
    }
    
    // Fallback placeholder
    return Container(
      color: AppColors.of(context).surfaceSunken,
      child: Icon(AppIcons.imageMissing,
          color: AppColors.of(context).contentTertiary),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    // System back walks the steps, exactly as the header's back arrow does, and
    // only leaves from the first one. As a body swap, back abandoned the whole
    // form from any step — see the class doc.
    return PopScope(
      canPop: _currentStep == 0 && !_findingHelp,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_findingHelp) {
          // Nothing to step back to while a request goes up; once it is live,
          // back closes it, as its own timer would.
          if (_postedRequest != null) _closeAfterPosting();
          return;
        }
        if (_currentStep == 0) return;
        setState(() => _currentStep--);
      },
      // The Scaffold and the TOP inset are this screen's own now.
      //
      // As a body swap it had neither and needed neither: it rendered inside
      // HomeScreen's Scaffold, which painted the background, and inside
      // HomeScreen's SafeArea, which had already taken the status bar — hence
      // the `top: false` that used to be here. Pushed as a route it sits on
      // nothing, and both omissions showed instantly on the device: the
      // composer opened on a BLACK page with its title clipped under the
      // status bar.
      child: Scaffold(
        // A request, from the tap on Post: the finding-help card over the
        // form, which stays where it was underneath (see [_findingHelp]).
        body: Stack(
          children: [
            SafeArea(
      child: Column(
        children: [
          // Header
          Padding(
            padding: const EdgeInsets.all(20),
            child: Row(
              children: [
                if (_currentStep > 0)
                  GestureDetector(
                    onTap: () {
                      setState(() {
                        _currentStep--;
                      });
                    },
                    child: Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: isDark ? AppTheme.darkCard : AppTheme.lightCard,
                        borderRadius: AppRadius.mdAll,
                        border: Border.all(
                          color: isDark ? AppTheme.darkBorder : AppTheme.lightBorder,
                        ),
                      ),
                      child: Icon(
                        AppIcons.back,
                        color: isDark ? AppTheme.darkTextPrimary : AppTheme.lightTextPrimary,
                        size: 20,
                      ),
                    ),
                  ),
                if (_currentStep > 0) const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    _getStepTitle(),
                    style: Theme.of(context).textTheme.headlineMedium,
                  ),
                ),
                GestureDetector(
                  // Imperative pop: NOT intercepted by the PopScope above, which
                  // is the distinction wanted — the cross means "I am done
                  // here", the back gesture means "back one step".
                  onTap: () => Navigator.of(context).pop(),
                  child: Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: isDark ? AppTheme.darkCard : AppTheme.lightCard,
                      borderRadius: AppRadius.mdAll,
                      border: Border.all(
                        color: isDark ? AppTheme.darkBorder : AppTheme.lightBorder,
                      ),
                    ),
                    child: Icon(
                      AppIcons.close,
                      color: isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary,
                      size: 20,
                    ),
                  ),
                ),
              ],
            ),
          ),

          // Progress Indicator
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Row(
              children: List.generate(_totalSteps, (index) {
                return Expanded(
                  child: Container(
                    height: 4,
                    margin: EdgeInsets.only(right: index < _totalSteps - 1 ? 8 : 0),
                    decoration: BoxDecoration(
                      color: index <= _currentStep
                          ? AppTheme.primaryAccent
                          : (isDark ? AppTheme.darkBorder : AppTheme.lightBorder),
                      borderRadius: AppRadius.pillAll,
                    ),
                  ),
                );
              }),
            ),
          ),

          const SizedBox(height: 24),

          // Content — one light fade/slide between steps (matches the schema flow).
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 180),
                switchInCurve: Curves.easeOut,
                switchOutCurve: Curves.easeIn,
                transitionBuilder: (child, animation) => FadeTransition(
                  opacity: animation,
                  child: SlideTransition(
                    position: Tween<Offset>(begin: const Offset(0.04, 0), end: Offset.zero)
                        .animate(animation),
                    child: child,
                  ),
                ),
                child: KeyedSubtree(
                  key: ValueKey('step_$_currentStep'),
                  child: _buildStepContent(),
                ),
              ),
            ),
          ),
        ],
      ),
            ),
            if (_findingHelp)
              Positioned.fill(
                child: FindingHelpView(
                  line: _findingLine,
                  upload: _upload,
                  posted: _postedRequest,
                  onClose: _closeAfterPosting,
                ),
              ),
          ],
        ),
      ),
    );
  }

  String _getStepTitle() {
    if (_currentStep == 0) return 'What are you posting?';
    if (_isRequestFlow) {
      switch (_currentReqStep) {
        case RequestStepId.category:
          return 'What do you need?';
        case RequestStepId.title:
          return 'Give it a title';
        case RequestStepId.when:
          return 'When do you need it?';
        case RequestStepId.questions:
          return _selectedCategory?.name ?? 'Quick questions';
        case RequestStepId.budget:
          return 'Your budget';
        case RequestStepId.location:
          return 'Where?';
        case RequestStepId.photos:
          return 'Add photos';
        case RequestStepId.details:
          return 'Anything else?';
        default:
          return 'Preview & Post';
      }
    }
    if (_isOfferFlow) {
      switch (_currentOfferStep) {
        case OfferStepId.category:
          return 'What do you offer?';
        case OfferStepId.title:
          return 'Give it a title';
        case OfferStepId.questions:
          return _selectedCategory?.name ?? 'Quick questions';
        case OfferStepId.price:
          return 'Your starting price';
        case OfferStepId.availability:
          return 'When are you available?';
        case OfferStepId.location:
          return 'Where do you work?';
        case OfferStepId.photos:
          return 'Show your work';
        case OfferStepId.description:
          return 'Describe your service';
        default:
          return 'Preview & Post';
      }
    }
    if (_isJobFlow) {
      switch (_currentJobStep) {
        case JobStepId.category:
          return 'Who are you hiring?';
        case JobStepId.title:
          return 'Job title';
        case JobStepId.employment:
          return 'What kind of job?';
        case JobStepId.salary:
          return 'Salary / Pay';
        case JobStepId.start:
          return 'When do they start?';
        case JobStepId.questions:
          return _selectedCategory?.name ?? 'Quick questions';
        case JobStepId.description:
          return 'Describe the role';
        case JobStepId.location:
          return 'Where is the job?';
        default:
          return 'Preview & Post';
      }
    }
    return 'Preview & Post';
  }

  Widget _buildStepContent() {
    if (_currentStep == 0) return _buildTypeSelection();
    if (_isRequestFlow) {
      switch (_currentReqStep) {
        case RequestStepId.category:
          return _buildCategoryStep();
        case RequestStepId.title:
          return _buildTitleStep();
        case RequestStepId.when:
          return _buildWhenStep();
        case RequestStepId.questions:
          return _buildQuestionsStep();
        case RequestStepId.budget:
          return _buildBudgetStep();
        case RequestStepId.location:
          return _buildRequestLocationStep();
        case RequestStepId.photos:
          return _buildPhotosStep();
        case RequestStepId.details:
          return _buildDetailsStep();
        case RequestStepId.preview:
          return _buildPreviewStep();
        default:
          return const SizedBox();
      }
    }
    if (_isOfferFlow) {
      switch (_currentOfferStep) {
        case OfferStepId.category:
          return _buildCategoryStep();
        case OfferStepId.title:
          return _buildTitleStep();
        case OfferStepId.questions:
          return _buildQuestionsStep();
        case OfferStepId.price:
          return _buildOfferPriceStep();
        case OfferStepId.availability:
          return _buildAvailabilityStep();
        case OfferStepId.location:
          return _buildRequestLocationStep();
        case OfferStepId.photos:
          return _buildPhotosStep();
        case OfferStepId.description:
          return _buildDetailsStep();
        case OfferStepId.preview:
          return _buildPreviewStep();
        default:
          return const SizedBox();
      }
    }
    if (_isJobFlow) {
      switch (_currentJobStep) {
        case JobStepId.category:
          return _buildCategoryStep();
        case JobStepId.title:
          return _buildTitleStep();
        case JobStepId.employment:
          return _buildEmploymentStep();
        case JobStepId.salary:
          return _buildSalaryStep();
        case JobStepId.start:
          return _buildStartStep();
        case JobStepId.questions:
          return _buildQuestionsStep();
        case JobStepId.description:
          return _buildDetailsStep();
        case JobStepId.location:
          return _buildRequestLocationStep();
        case JobStepId.preview:
          return _buildPreviewStep();
        default:
          return const SizedBox();
      }
    }
    return const SizedBox();
  }

  /// Smart Posting: the guided category questions, rendered entirely from the
  /// server schema (no category-specific widgets anywhere). In BOTH paths the
  /// questions screen is immediately followed by its successor, so finishing
  /// (or a vanished schema) simply moves one step forward.
  Widget _buildQuestionsStep() {
    final schema = _activeSchema;
    final stepAtBuild = _currentStep;
    if (schema == null) {
      // Schema vanished (category changed underneath) — skip this screen.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _currentStep == stepAtBuild) {
          setState(() => _currentStep++);
        }
      });
      return const SizedBox.shrink();
    }
    return SchemaQuestionFlow(
      // Reset the flow whenever its inputs change identity.
      key: ValueKey('${_selectedCategory?.name}|$_postTypeName|$_isEmergency'),
      schema: schema,
      postType: _postTypeName,
      emergency: _isEmergency,
      initialAnswers: _attributes,
      onAnswersChanged: (a) => setState(() => _attributes = Map.of(a)),
      onFinished: () => setState(() => _currentStep++),
    );
  }

  /// Step 0: one plain question, answered in the poster's own words.
  ///
  /// It used to be three equal cards named after the database's types
  /// ("Request a Service", "Offer a Service", "Post a Job"), and people
  /// picked the wrong one: a provider advertising ("Edger here anyone in need
  /// of plumber") posted as a Request. The two answers now say who needs what,
  /// the likely one is already chosen from the account (see [_preselectType]),
  /// and a job, which is a different thing (a position with regular pay, its
  /// own form and its own tab), is a quieter third answer with one line that
  /// says what makes it a job.
  Widget _buildTypeSelection() {
    return Column(
      children: [
        _TypeCard(
          icon: AppIcons.postRequest,
          title: 'I need help',
          description: 'Someone to do a task, a repair or a service for you',
          isSelected: _selectedType == PostType.request,
          onTap: () => _chooseType(PostType.request),
        ),
        const SizedBox(height: 12),
        _TypeCard(
          icon: AppIcons.listing,
          title: 'I offer a service',
          description: 'You do this work and want people nearby to hire you',
          isSelected: _selectedType == PostType.offer,
          onTap: () => _chooseType(PostType.offer),
        ),
        const SizedBox(height: AppSpace.xl),
        _TypeCard(
          compact: true,
          icon: AppIcons.jobs,
          title: 'Hiring for a job',
          description: 'A position with regular pay, like a house help or a shop attendant',
          isSelected: _selectedType == PostType.job,
          onTap: () => _chooseType(PostType.job),
        ),
        const SizedBox(height: 32),
        SizedBox(
          width: double.infinity,
          height: 52,
          child: ElevatedButton(
            onPressed: _selectedType != null
                ? () {
                    // Continuing on the default is choosing it.
                    _typeTouched = true;
                    setState(() {
                      _currentStep = 1;
                    });
                  }
                : null,
            child: const Text('Continue'),
          ),
        ),
      ],
    );
  }

  // ───────────────────────── shared field builders ──────────────────────────

  /// The Location step of all three flows: ONE searchable field.
  ///
  /// Was two chained dropdowns (pick a city, then pick an area) over 17 towns.
  /// A dropdown cannot be searched and cannot hold a national dataset, and the
  /// chaining forced every town without neighbourhoods to invent one. Now a
  /// single field opens the picker, where "Use current location", recents,
  /// nearest towns and the full A–Z list all live.
  List<Widget> _buildLocationFields(bool isDark) {
    final selection = _location;
    final hasLocation = _hasLocation;
    return [
      Semantics(
        button: true,
        label: hasLocation ? 'Location: ${selection!.label}. Tap to change.' : 'Choose a location',
        child: InkWell(
          onTap: _chooseLocation,
          borderRadius: AppRadius.mdAll,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            decoration: BoxDecoration(
              color: isDark ? AppTheme.darkCard : AppTheme.lightCard,
              borderRadius: AppRadius.mdAll,
              border: Border.all(
                color: hasLocation
                    ? AppTheme.primaryAccent.withValues(alpha: 0.5)
                    : (isDark ? AppTheme.darkBorder : AppTheme.lightBorder),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  selection?.isFromDevice == true ? AppIcons.currentLocation : AppIcons.location,
                  size: 20,
                  color: hasLocation
                      ? AppTheme.primaryAccent
                      : (isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        hasLocation ? selection!.label : 'Choose a location',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: hasLocation
                              ? (isDark ? AppTheme.darkTextPrimary : AppTheme.lightTextPrimary)
                              : (isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary),
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (selection?.isFromDevice == true) ...[
                        const SizedBox(height: 2),
                        const Text(
                          'From your current location',
                          style: TextStyle(fontSize: 11.5, color: AppTheme.successGreen),
                        ),
                      ],
                    ],
                  ),
                ),
                Icon(
                  hasLocation ? AppIcons.edit : AppIcons.disclosure,
                  size: hasLocation ? 16 : 20,
                  color: isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary,
                ),
              ],
            ),
          ),
        ),
      ),
      // Pin the exact spot (optional). Works with GPS denied — the picker
      // opens on the last-known position or a default region and the user
      // places the pin manually. Never blocks posting. Requests/offers only:
      // jobs don't carry coordinates.
      if (_selectedType != PostType.job) ...[
      const SizedBox(height: 12),
      InkWell(
        onTap: _pickExactSpot,
        borderRadius: AppRadius.mdAll,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          decoration: BoxDecoration(
            color: isDark ? AppTheme.darkCard : AppTheme.lightCard,
            borderRadius: AppRadius.mdAll,
            border: Border.all(
              color: _pinnedLat != null
                  ? AppTheme.successGreen.withValues(alpha: 0.6)
                  : (isDark ? AppTheme.darkBorder : AppTheme.lightBorder),
            ),
          ),
          child: Row(
            children: [
              Icon(
                _pinnedLat != null ? AppIcons.locationConfirmed : AppIcons.location,
                size: 20,
                color: _pinnedLat != null ? AppTheme.successGreen : AppTheme.primaryAccent,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  _pinnedLat != null
                      ? 'Exact spot pinned on the map'
                      : 'Pin the exact spot on the map (optional)',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: isDark ? AppTheme.darkTextPrimary : AppTheme.lightTextPrimary,
                  ),
                ),
              ),
              if (_pinnedLat != null)
                IconButton(
                  onPressed: () => setState(() {
                    _pinnedLat = null;
                    _pinnedLng = null;
                  }),
                  tooltip: 'Remove pin',
                  icon: Icon(
                    AppIcons.close,
                    size: 18,
                    color: isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary,
                  ),
                )
              else
                Icon(
                  AppIcons.disclosure,
                  size: 20,
                  color: isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary,
                ),
            ],
          ),
        ),
      ),
      ],
    ];
  }

  Future<void> _pickExactSpot() async {
    final locationProvider = context.read<LocationProvider>();
    // Open the map where the user already is, conceptually: their own pin
    // first, then the town they chose, then the device position.
    final LatLng? start = (_pinnedLat != null && _pinnedLng != null)
        ? LatLng(_pinnedLat!, _pinnedLng!)
        : (_location?.hasCoordinates == true)
            ? LatLng(_location!.latitude!, _location!.longitude!)
            : (locationProvider.latitude != null && locationProvider.longitude != null)
                ? LatLng(locationProvider.latitude!, locationProvider.longitude!)
                : null;
    final picked = await Navigator.of(context).push<PickedPlace>(
      MaterialPageRoute(
        builder: (_) => PlacePickerScreen(
          initialCenter: start,
          title: 'Pin the job location',
          confirmLabel: 'Use this spot',
        ),
      ),
    );
    if (picked != null && mounted) {
      setState(() {
        _pinnedLat = picked.latitude;
        _pinnedLng = picked.longitude;
      });
      // A PINNED SPOT IS A LOCATION — a more precise one than a town name.
      //
      // The step's Continue button is gated on `_hasLocation`, which reads the
      // LABEL. Pinning wrote only the coordinates, so a user who answered
      // "where?" with the most exact answer available was told nothing and
      // handed a dead button: the pin showed its green tick and Continue stayed
      // disabled with no explanation. Reproduced on the S20+ before this change.
      //
      // Snapping to the nearest known place is the same move `_prefillLocation-
      // FromCache` already makes for a GPS fix, and it keeps `posts.location`
      // a name people recognise and city filters can match — while the post
      // still carries the PINNED coordinates, which are finer than the town's.
      // A pin the registry cannot name leaves the label empty on purpose; the
      // step now says so rather than going quiet (see `_buildRequestLocationStep`).
      if (!_hasLocation) {
        final near = LocationRegistry.instance
            .nearest(picked.latitude, picked.longitude);
        if (near != null) {
          setState(() => _location = LocationSelection.fromPlace(near)
              .copyWith(latitude: picked.latitude, longitude: picked.longitude));
        }
      }
    }
  }

  /// Horizontal add/preview strip — the Photos step of the request and offer
  /// flows (the job journey deliberately has no photos).
  Widget _buildImagePickerStrip(bool isDark) {
    return SizedBox(
      height: 100,
      child: ListView(
        scrollDirection: Axis.horizontal,
        children: [
          if (_selectedImages.length < 5)
            GestureDetector(
              onTap: _showImageSourceDialog,
              child: Container(
                width: 100,
                height: 100,
                margin: const EdgeInsets.only(right: 12),
                decoration: BoxDecoration(
                  color: isDark ? AppTheme.darkCard : AppTheme.lightCard,
                  borderRadius: AppRadius.lgAll,
                  border: Border.all(
                    color: AppTheme.primaryAccent,
                    width: 2,
                    style: BorderStyle.solid,
                  ),
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      AppIcons.addAttachment,
                      color: AppTheme.primaryAccent,
                      size: 28,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      kIsWeb ? 'Browse' : 'Add',
                      style: TextStyle(
                        color: AppTheme.primaryAccent,
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ..._selectedImages.asMap().entries.map((entry) {
            return Stack(
              children: [
                Container(
                  width: 100,
                  height: 100,
                  margin: const EdgeInsets.only(right: 12),
                  decoration: BoxDecoration(
                    borderRadius: AppRadius.lgAll,
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: _buildImagePreview(entry.value),
                ),
                Positioned(
                  top: 4,
                  right: 16,
                  child: GestureDetector(
                    onTap: () => _removeImage(entry.key),
                    child: Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        color: AppTheme.errorRed,
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        AppIcons.close,
                        color: Colors.white,
                        size: 14,
                      ),
                    ),
                  ),
                ),
              ],
            );
          }),
        ],
      ),
    );
  }

  // ─────────────────────── request journey (R-1) steps ──────────────────────

  /// Advance with a brief pause so the selection highlight registers
  /// (same rhythm as the schema question flow).
  void _advanceRequestDelayed() {
    final token = ++_reqAdvanceToken;
    Future.delayed(const Duration(milliseconds: 220), () {
      if (mounted && token == _reqAdvanceToken) {
        setState(() => _currentStep++);
      }
    });
  }

  Widget _flowContinueButton({
    required bool enabled,
    String label = 'Continue',
    VoidCallback? onPressed,
  }) {
    return SizedBox(
      width: double.infinity,
      height: 52,
      child: ElevatedButton(
        onPressed: enabled ? (onPressed ?? () => setState(() => _currentStep++)) : null,
        child: Text(label),
      ),
    );
  }

  /// True when [name] matches a registry category (server list or bundled
  /// fallback) — used to dedupe custom entries against predefined categories.
  bool _isRegistryCategory(String name) => CategorySchemaService.instance.categories
      .any((c) => c.name.toLowerCase() == name.toLowerCase());

  /// Journeys that accept a custom (non-registry) service: providers describe
  /// what they OFFER, requesters describe what they NEED. Jobs stay
  /// registry-only — hiring categories remain curated.
  bool get _supportsCustomCategory => _isOfferFlow || _isRequestFlow;

  /// Select [category] and advance — shared by registry and custom tiles.
  Future<void> _pickCategory(Category category) async {
    // Offering care or in-home work needs a check (migration 135). Ask here,
    // before the form, not after the provider has filled it in.
    if (_isOfferFlow) {
      final uid = context.read<AuthProvider>().currentUserId ?? '';
      final vetted = await ensureVettedFor(
        context,
        uid: uid,
        categoryName: category.name,
        applying: false,
        known: _vettingStatus,
      );
      if (!mounted) return;
      if (!vetted) {
        _vettingStatus = _readVettingStatus();
        return;
      }
    }
    setState(() {
      // Different category → its questions (and old answers) no longer apply.
      if (category.name != _selectedCategory?.name) _attributes = {};
      _selectedCategory = category;
    });
    _advanceRequestDelayed();
  }

  /// Category first — it routes everything else. Searchable tile list,
  /// one tap to select and advance. The OFFER and REQUEST journeys additionally
  /// accept a custom service: typing one that isn't in the registry surfaces an
  /// "add your own" tile (deduped case-insensitively against the registry, so
  /// typing "plumbing" can only ever select the predefined Plumbing). Copy is
  /// journey-aware: providers add the service they offer, requesters the
  /// service they need.
  Widget _buildCategoryStep() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final query = _categorySearchController.text.trim().toLowerCase();
    final categories = CategorySchemaService.instance.categories
        .where((c) => query.isEmpty || c.name.toLowerCase().contains(query))
        .toList();

    // A previously chosen custom service stays visible (and deselectable) even
    // after the search box is cleared — it is not part of the registry list.
    // Hidden in the job flow so a custom pick from another journey can't be
    // carried into a job post.
    final selected = _selectedCategory;
    final selectedCustom = (_supportsCustomCategory &&
            selected != null &&
            !_isRegistryCategory(selected.name))
        ? selected
        : null;

    // Offer/request flows: the typed search text becomes an addable custom
    // service when it is a plausible name and not already a registry category.
    final normalized = Category.normalizeCustomName(_categorySearchController.text);
    final customCandidate = (_supportsCustomCategory &&
            normalized != null &&
            !_isRegistryCategory(normalized) &&
            normalized.toLowerCase() != selectedCustom?.name.toLowerCase())
        ? normalized
        : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: _categorySearchController,
          decoration: const InputDecoration(
            hintText: 'Search: fundi, cleaner, tutor…',
            prefixIcon: Icon(AppIcons.search, size: 20),
          ),
          onChanged: (_) => setState(() {}),
        ),
        if (_supportsCustomCategory) ...[
          const SizedBox(height: 8),
          Text(
            _isOfferFlow
                ? 'Not listed? Type your service above to add your own, e.g. "CCTV Installer".'
                : 'Not listed? Type the service you need above to add it, e.g. "TV Repair".',
            style: TextStyle(
              fontSize: 12.5,
              color: isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary,
            ),
          ),
        ],
        const SizedBox(height: 16),
        if (selectedCustom != null) ...[
          ChoiceTile(
            label: selectedCustom.name,
            subtitle: _isOfferFlow ? 'Your custom service' : 'The service you need',
            icon: selectedCustom.icon,
            selected: true,
            isDark: isDark,
            onTap: () => _pickCategory(selectedCustom),
          ),
          const SizedBox(height: 10),
        ],
        if (customCandidate != null) ...[
          ChoiceTile(
            label: customCandidate,
            subtitle: _isOfferFlow ? 'Add as my service' : 'Request this service',
            icon: AppIcons.add,
            selected: false,
            isDark: isDark,
            onTap: () => _pickCategory(Category.custom(customCandidate)),
          ),
          const SizedBox(height: 10),
        ],
        for (final category in categories) ...[
          ChoiceTile(
            label: category.name,
            icon: category.icon,
            selected: _selectedCategory?.name == category.name,
            isDark: isDark,
            onTap: () => _pickCategory(category),
          ),
          const SizedBox(height: 10),
        ],
        if (categories.isEmpty && customCandidate == null && selectedCustom == null)
          Padding(
            padding: const EdgeInsets.only(top: 24),
            child: Text(
              'Nothing matches. Try another word.',
              style: TextStyle(
                color: isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary,
              ),
            ),
          ),
        const SizedBox(height: 20),
      ],
    );
  }

  /// Title stays manual and natural — English, Kiswahili or Sheng.
  Widget _buildTitleStep() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: _titleController,
          autofocus: _titleController.text.isEmpty,
          textCapitalization: TextCapitalization.sentences,
          // Wraps and grows to four lines so the whole title stays readable,
          // instead of one line that scrolls the start out of view. Still a
          // single-line value: the keyboard shows Done, not a new-line key.
          minLines: 1,
          maxLines: 4,
          keyboardType: TextInputType.text,
          textInputAction: TextInputAction.done,
          decoration: InputDecoration(
            hintText: _isOfferFlow
                ? 'e.g. "Fundi wa magari, engine na brakes"'
                : _isJobFlow
                    ? 'e.g. "Tunatafuta cleaner, Westlands office"'
                    : 'e.g. "Nahitaji fundi wa fridge"',
          ),
        ),
        const SizedBox(height: 10),
        Text(
          'Write it the way you\'d say it: English, Kiswahili or Sheng.',
          style: TextStyle(
            fontSize: 13,
            color: isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary,
          ),
        ),
        // Where the wrong kind is cheapest to fix: only the category and the
        // title have been given, and both carry over.
        _buildTypeNudge(),
        const SizedBox(height: 28),
        _flowContinueButton(
          enabled: _titleController.text.trim().isNotEmpty,
          // Offers and jobs snapshot the questions step HERE (category + type
          // known; no emergency mode to wait for). Requests snapshot on the
          // When step instead.
          onPressed: (_isOfferFlow || _isJobFlow)
              ? () => setState(() {
                    _includeQuestions = _activeSchema != null;
                    _currentStep++;
                  })
              : null,
        ),
      ],
    );
  }

  /// Offer: starting price is REQUIRED — a seller must price their service.
  Widget _buildOfferPriceStep() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final amount = offerStartingPrice(_priceController.text);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: _priceController,
          autofocus: _priceController.text.isEmpty,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(
            hintText: '500',
            prefixIcon: Icon(AppIcons.price),
            prefixText: 'KES ',
          ),
        ),
        const SizedBox(height: 16),
        Text('How do you charge?', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final p in PricingType.values)
              _rateChip(
                label: p.displayLabel,
                selected: _selectedPricingType == p,
                isDark: isDark,
                onTap: () => setState(() => _selectedPricingType = p),
              ),
          ],
        ),
        const SizedBox(height: 12),
        if (amount != null)
          Text(
            'Clients see: From KES ${formatPriceFull(amount)} · ${_selectedPricingType.displayLabel}',
            style: TextStyle(
              fontSize: 13,
              color: isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary,
            ),
          ),
        const SizedBox(height: 24),
        _flowContinueButton(enabled: amount != null),
      ],
    );
  }

  Widget _rateChip({
    required String label,
    required bool selected,
    required bool isDark,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: BoxDecoration(
          color: selected
              ? AppTheme.primaryAccent.withValues(alpha: 0.15)
              : (isDark ? AppTheme.darkCard : AppTheme.lightCard),
          borderRadius: AppRadius.pillAll,
          border: Border.all(
            color: selected
                ? AppTheme.primaryAccent
                : (isDark ? AppTheme.darkBorder : AppTheme.lightBorder),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 14,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            color: selected
                ? AppTheme.primaryAccent
                : (isDark ? AppTheme.darkTextPrimary : AppTheme.lightTextPrimary),
          ),
        ),
      ),
    );
  }

  /// Offer: availability replaces urgency (an offer is never "urgent").
  Widget _buildAvailabilityStep() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Column(
      children: [
        for (final a in OfferAvailability.values) ...[
          ChoiceTile(
            label: a.label,
            subtitle: a.subtitle,
            selected: _availability == a,
            isDark: isDark,
            onTap: () {
              setState(() => _availability = a);
              _advanceRequestDelayed();
            },
          ),
          const SizedBox(height: 10),
        ],
      ],
    );
  }

  /// "When do you need it?" replaces the abstract urgency chips. Right now =
  /// emergency mode (fewer questions, urgent badge + 1h urgent window).
  Widget _buildWhenStep() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Column(
      children: [
        for (final when in RequestWhen.values) ...[
          ChoiceTile(
            label: when.label,
            subtitle: when.subtitle,
            icon: when == RequestWhen.rightNow ? AppIcons.urgent : null,
            selected: _when == when,
            isDark: isDark,
            onTap: () {
              setState(() {
                _when = when;
                _selectedUrgency = when.urgency; // legacy column stays truthful
                // Snapshot: does this run include the questions screen? Decided
                // here (category + emergency are now known) so a late schema
                // fetch can never reshuffle the steps mid-flow.
                _includeQuestions = _activeSchema != null;
              });
              _advanceRequestDelayed();
            },
          ),
          const SizedBox(height: 10),
        ],
      ],
    );
  }

  /// Budget with "Open to offers" as a first-class answer (price = 0).
  Widget _buildBudgetStep() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final amountOk =
        requestPrice(openToOffers: false, budgetText: _priceController.text) > 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ChoiceTile(
          label: 'Open to offers',
          subtitle: 'Providers tell you their price',
          selected: _budgetOpen == true,
          isDark: isDark,
          onTap: () {
            setState(() => _budgetOpen = true);
            _advanceRequestDelayed();
          },
        ),
        const SizedBox(height: 10),
        ChoiceTile(
          label: 'I have a budget',
          subtitle: 'Set what you\'re willing to pay',
          selected: _budgetOpen == false,
          isDark: isDark,
          onTap: () => setState(() => _budgetOpen = false),
        ),
        if (_budgetOpen == false) ...[
          const SizedBox(height: 16),
          TextField(
            controller: _priceController,
            autofocus: true,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(
              hintText: '0',
              prefixIcon: Icon(AppIcons.price),
              prefixText: 'KES ',
            ),
          ),
        ],
        const SizedBox(height: 24),
        Row(
          children: [
            TextButton(
              onPressed: () {
                setState(() {
                  _budgetOpen = true;
                  _currentStep++;
                });
              },
              child: Text(
                'Skip',
                style: TextStyle(
                  color: isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary,
                ),
              ),
            ),
            const Spacer(),
            if (_budgetOpen == false)
              SizedBox(
                height: 46,
                child: ElevatedButton(
                  onPressed: amountOk ? () => setState(() => _currentStep++) : null,
                  child: const Text('Continue'),
                ),
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildRequestLocationStep() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    // A pin that no known place is near cannot fill in the label by itself, so
    // the town is still needed. Saying which answer is missing is the whole
    // difference between a button that is disabled and a button that is broken.
    final pinnedWithoutPlace = !_hasLocation && _pinnedLat != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ..._buildLocationFields(isDark),
        const SizedBox(height: 10),
        if (_hasLocation)
          Text(
            _isOfferFlow
                ? 'Clients nearby find you first.'
                : 'Providers nearby see your request first.',
            style: TextStyle(
              fontSize: 13,
              color: isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary,
            ),
          )
        else
          Text(
            pinnedWithoutPlace
                ? "Your pin is saved, but we couldn't match it to a known town. "
                    'Choose a location above to continue.'
                : 'Choose a location to continue.',
            style: TextStyle(
              fontSize: 13,
              color: isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary,
            ),
          ),
        const SizedBox(height: 28),
        _flowContinueButton(enabled: _hasLocation),
      ],
    );
  }

  Widget _buildPhotosStep() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          _isOfferFlow
              ? 'Show your work. Before and after photos win clients.'
              : 'A photo helps providers understand the problem before they arrive.',
          style: TextStyle(
            fontSize: 13,
            color: isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary,
          ),
        ),
        const SizedBox(height: 12),
        _buildImagePickerStrip(isDark),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerRight,
          child: Text(
            '${_selectedImages.length}/5',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
        const SizedBox(height: 20),
        _flowContinueButton(
          enabled: true,
          label: _selectedImages.isEmpty ? 'Skip for now' : 'Continue',
        ),
      ],
    );
  }

  /// Free-text step. Requests: optional afterthought ("Anything else?").
  /// Offers: the pitch — optional but strongly encouraged.
  /// Jobs: the role definition — REQUIRED.
  Widget _buildDetailsStep() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final empty = _descriptionController.text.trim().isEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: _descriptionController,
          maxLines: _isRequestFlow ? 4 : 5,
          textCapitalization: TextCapitalization.sentences,
          decoration: InputDecoration(
            hintText: _isOfferFlow
                ? 'What you do, your experience, what makes you reliable…'
                : _isJobFlow
                    ? 'Duties, working hours, requirements, how to apply…'
                    : 'Anything providers should know: gate colour, best time to call…',
          ),
        ),
        const SizedBox(height: 10),
        Text(
          _isOfferFlow
              ? 'Optional, but offers with a description win more clients.'
              : _isJobFlow
                  ? 'Required. A clear role attracts serious applicants.'
                  : 'Optional. Your answers already describe the job.',
          style: TextStyle(
            fontSize: 13,
            color: isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary,
          ),
        ),
        const SizedBox(height: 28),
        _flowContinueButton(
          enabled: !_isJobFlow || !empty,
          label: (!_isJobFlow && empty) ? 'Skip for now' : 'Continue',
        ),
      ],
    );
  }

  /// Job: employment type as one-tap tiles (required; the DB trigger enforces
  /// it for type='job').
  Widget _buildEmploymentStep() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    String subtitleFor(EmploymentType e) {
      switch (e) {
        case EmploymentType.fullTime:
          return 'Permanent role, full days';
        case EmploymentType.partTime:
          return 'A few hours or days a week';
        case EmploymentType.contract:
          return 'Fixed period or project';
        case EmploymentType.temporary:
          return 'Short-term cover';
      }
    }

    return Column(
      children: [
        for (final e in EmploymentType.values) ...[
          ChoiceTile(
            label: e.displayLabel,
            subtitle: subtitleFor(e),
            selected: _selectedEmploymentType == e,
            isDark: isDark,
            onTap: () {
              setState(() => _selectedEmploymentType = e);
              _advanceRequestDelayed();
            },
          ),
          const SizedBox(height: 10),
        ],
      ],
    );
  }

  /// Job: salary is REQUIRED — pay transparency attracts serious applicants.
  Widget _buildSalaryStep() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final amount = jobSalary(_priceController.text);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: _priceController,
          autofocus: _priceController.text.isEmpty,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(
            hintText: '25000',
            prefixIcon: Icon(AppIcons.price),
            prefixText: 'KES ',
          ),
        ),
        const SizedBox(height: 16),
        Text('How is it paid?', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final p in PricingType.values)
              _rateChip(
                label: p.displayLabel,
                selected: _selectedPricingType == p,
                isDark: isDark,
                onTap: () => setState(() => _selectedPricingType = p),
              ),
          ],
        ),
        const SizedBox(height: 12),
        if (amount != null)
          Text(
            'Applicants see: KES ${formatPriceFull(amount)} · ${_selectedPricingType.displayLabel}',
            style: TextStyle(
              fontSize: 13,
              color: isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary,
            ),
          ),
        const SizedBox(height: 24),
        _flowContinueButton(enabled: amount != null),
      ],
    );
  }

  /// Job: start date replaces urgency (recruitment has a start, not an
  /// emergency).
  Widget _buildStartStep() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Column(
      children: [
        for (final s in JobStart.values) ...[
          ChoiceTile(
            label: s.label,
            subtitle: s.subtitle,
            selected: _start == s,
            isDark: isDark,
            onTap: () {
              setState(() => _start = s);
              _advanceRequestDelayed();
            },
          ),
          const SizedBox(height: 10),
        ],
      ],
    );
  }

  /// The photo header of the preview card — sized here, clipped to the card's
  /// corners by [PostPreviewCard] itself.
  Widget _buildPreviewMedia() {
    return SizedBox(
      height: 160,
      width: double.infinity,
      child: _selectedImages.length == 1
          ? _buildImagePreview(_selectedImages[0])
          : Row(
              children: [
                Expanded(
                  flex: 2,
                  child: SizedBox(
                    height: double.infinity,
                    child: _buildImagePreview(_selectedImages[0]),
                  ),
                ),
                const SizedBox(width: 2),
                Expanded(
                  child: Column(
                    children: [
                      Expanded(
                        child: SizedBox(
                          width: double.infinity,
                          child: _buildImagePreview(_selectedImages[1]),
                        ),
                      ),
                      if (_selectedImages.length > 2) ...[
                        const SizedBox(height: 2),
                        Expanded(
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              _buildImagePreview(_selectedImages[2]),
                              if (_selectedImages.length > 3)
                                Container(
                                  color: Colors.black54,
                                  child: Center(
                                    child: Text(
                                      '+${_selectedImages.length - 3}',
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontWeight: FontWeight.bold,
                                        fontSize: 18,
                                      ),
                                    ),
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
            ),
    );
  }

  Widget _buildPreviewStep() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final price = _effectivePrice;
    final location = _locationLabel;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Preview your post',
          style: Theme.of(context).textTheme.bodyMedium,
        ),
        const SizedBox(height: 16),

        // The card's geometry and containment live in PostPreviewCard (it was
        // a capsule-radius oval here); this screen only decides what it says.
        PostPreviewCard(
          media: _selectedImages.isEmpty ? null : _buildPreviewMedia(),
          icon: _selectedCategory?.icon ?? AppIcons.category,
          typeLabel: _getTypeDisplayLabel(),
          typeColor: _getTypeBadgeColor(),
          categoryName: _selectedCategory?.name,
          title: _titleController.text,
          description: _descriptionController.text,
          tags: [
            // No place, no tag — never an icon beside nothing.
            if (_hasLocation) PreviewTag(icon: AppIcons.location, text: location),
            PreviewTag(
              icon: AppIcons.price,
              text: _isRequestFlow
                  ? (price <= 0
                      ? 'Budget · Open to offers'
                      : 'Budget · ${formatPriceDisplay(price)}')
                  : _isOfferFlow
                      ? 'From ${formatPriceDisplay(price)} · ${_selectedPricingType.displayLabel}'
                      : '${formatPriceDisplay(price)} · ${_selectedPricingType.displayLabel}',
            ),
            if (_isOfferFlow && _availability != null)
              PreviewTag(icon: AppIcons.pending, text: _availability!.label),
            if (_isJobFlow && _start != null)
              PreviewTag(icon: AppIcons.schedule, text: 'Starts: ${_start!.label}'),
            if (_selectedType == PostType.job && _selectedEmploymentType != null)
              PreviewTag(icon: AppIcons.jobs, text: _selectedEmploymentType!.displayLabel),
            // Urgency is a request concept — offers show availability, jobs
            // show a start date.
            if (_isRequestFlow)
              PreviewTag(text: _getUrgencyText(), accent: _getUrgencyColor()),
          ],
          // Smart Posting: collected answers, labeled from the schema.
          attributes: _attributeSummary(),
        ),

        // The last look before posting reads the description too. A
        // suggestion only: "Post Now" below works whatever is chosen here.
        _buildTypeNudge(),

        const SizedBox(height: 32),

        // Upload progress indicator (only when uploading images). A request
        // shows its upload in the finding-help card instead, and the page
        // under the card does not change.
        if (_isSubmitting && !_findingHelp && _totalImages > 0) ...[
          Column(
            children: [
              Text(
                'Uploading images ($_uploadedImages/$_totalImages)',
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              const SizedBox(height: 8),
              LinearProgressIndicator(
                value: _totalImages > 0 ? _uploadedImages / _totalImages : null,
                backgroundColor: isDark ? AppTheme.darkBorder : AppTheme.lightBorder,
                valueColor: AlwaysStoppedAnimation<Color>(AppTheme.primaryAccent),
              ),
              const SizedBox(height: 16),
            ],
          ),
        ],

        SizedBox(
          width: double.infinity,
          height: 52,
          child: ElevatedButton(
            // Under the finding-help card the button keeps its look: the
            // card's dim holds taps off, and _submitPost ignores a second tap.
            onPressed: _formBusy ? null : _submitPost,
            child: _formBusy
                ? Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Text(_selectedImages.isEmpty ? 'Posting...' : 'Uploading...'),
                    ],
                  )
                : const Text('Post Now'),
          ),
        ),
        const SizedBox(height: 12),
        SizedBox(
          width: double.infinity,
          height: 52,
          child: OutlinedButton(
            onPressed: _formBusy ? null : () {
              if (_isSubmitting) return;
              setState(() {
                // Step back one screen; the header back button walks further.
                _currentStep = _currentStep - 1;
              });
            },
            child: const Text('Edit'),
          ),
        ),
      ],
    );
  }

  /// Human-readable summary of the collected answers for the preview card,
  /// resolved through the schema (option labels, Yes/No for booleans).
  List<String> _attributeSummary() {
    final cat = _selectedCategory;
    final answers = _submittableAttributes;
    if (cat == null || answers.isEmpty) return const [];
    final schema = CategorySchemaService.instance.schemaFor(cat.name);
    if (schema == null) return const [];
    final out = <String>[];
    for (final step in schema.steps) {
      final answer = answers[step.key];
      if (answer == null) continue;
      switch (step.type) {
        case 'select':
          for (final o in step.options) {
            if (o.value == answer.toString()) {
              out.add(o.label);
              break;
            }
          }
          break;
        case 'multiselect':
          final values = (answer as List).map((e) => e.toString()).toSet();
          out.addAll(step.options.where((o) => values.contains(o.value)).map((o) => o.label));
          break;
        case 'boolean':
          out.add('${step.question.replaceAll('?', '')}: ${answer == true ? 'Yes' : 'No'}');
          break;
        default:
          out.add(answer.toString());
      }
    }
    return out;
  }

  Color _getUrgencyColor() {
    switch (_selectedUrgency) {
      case Urgency.urgent:
        return AppTheme.errorRed;
      case Urgency.soon:
        return AppTheme.warningOrange;
      case Urgency.flexible:
        return AppTheme.successGreen;
    }
  }

  String _getUrgencyText() {
    switch (_selectedUrgency) {
      case Urgency.urgent:
        return 'Urgent';
      case Urgency.soon:
        return 'Soon';
      case Urgency.flexible:
        return 'Flexible';
    }
  }

  // The second copy of the type-badge palette. PostModel.typeBadgeColor is
  // the first, and it now routes through the theme — so the composer preview
  // and the card it previews agree again.
  Color _getTypeBadgeColor() {
    switch (_selectedType) {
      case PostType.request:
        return AppTheme.infoBlue;
      case PostType.offer:
        return AppTheme.successGreen;
      case PostType.job:
        return AppTheme.primaryAccent;
      default:
        return AppTheme.primaryAccent;
    }
  }

  // The same words the feed card will use for this post.
  String _getTypeDisplayLabel() => _selectedType?.kindLabel ?? 'Post';

  /// Posting without the finding-help card (offers, jobs): the preview's
  /// buttons show it. A request's card shows it instead, over a page that
  /// does not change.
  bool get _formBusy => _isSubmitting && !_findingHelp;

  /// The finding-help card is done (back, or its own timer): leave with
  /// `true`, a listing was created. Only while this screen is the one on top.
  void _closeAfterPosting() {
    if (!mounted) return;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;
    Navigator.of(context).pop(true);
  }

  /// One submission at a time. `_isSubmitting` is only set after the vetting
  /// check below, which waits on the network, so two quick taps on Post used
  /// to pass it and create the listing twice (audit 2026-12-14). The key is
  /// taken before anything is awaited.
  Future<void> _submitPost() => OneAtATime.run('post:submit', _submitPostOnce);

  Future<void> _submitPostOnce() async {
    if (_isSubmitting) return;

    // Offering care or in-home work needs an ID check or a Care check
    // (migration 135). The database refuses the listing otherwise; asking
    // first means the provider is sent to verify instead of seeing a refusal.
    if (_selectedType == PostType.offer && _selectedCategory != null) {
      final uid = context.read<AuthProvider>().currentUserId ?? '';
      final vetted = await ensureVettedFor(
        context,
        uid: uid,
        categoryName: _selectedCategory!.name,
        applying: false,
      );
      if (!mounted || !vetted) return;
    }

    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _isSubmitting = true;
      _uploadedImages = 0;
      // The job journey has no photos step — never upload images that were
      // picked during an earlier request/offer attempt in this session.
      _totalImages = _isJobFlow ? 0 : _selectedImages.length;
      if (_isRequestFlow) {
        // The mark starts now, not when the server answers.
        _findingHelp = true;
        _findingLine = findingHelpLine(
          category: (_selectedCategory ?? Category.all.last).name,
          location: _locationLabel,
        );
        _upload = null;
        _postedRequest = null;
      }
    });

    final provider = context.read<AppProvider>();
    final currentUserId = context.read<AuthProvider>().currentUserId;
    final price = _effectivePrice;
    // Same string shape this screen has always written ("Area, City" or
    // "City"), so every existing post, filter and card keeps working.
    final location = _locationLabel;

    // Attach schema answers (pruned: hidden conditionals never leak). Each
    // journey adds its reserved keys (_when / _availability / _start) AFTER
    // pruning.
    final attributes = _isRequestFlow
        ? composeRequestAttributes(prunedSchemaAnswers: _submittableAttributes, when: _when)
        : _isOfferFlow
            ? composeOfferAttributes(
                prunedSchemaAnswers: _submittableAttributes, availability: _availability)
            : composeJobAttributes(
                prunedSchemaAnswers: _submittableAttributes, start: _start);
    final schemaVersion = _selectedCategory != null
        ? CategorySchemaService.instance.schemaVersionFor(_selectedCategory!.name)
        : null;

    // The request just published, for the "finding help" moment that follows.
    PostModel? createdRequest;

    try {
      await AuthService.ensureCurrentUserInSupabase();

      if (_selectedType == PostType.job) {
        final job = JobModel(
          id: '',
          title: _titleController.text.trim(),
          company: '',
          location: location,
          pay: 'Kes.${formatPriceFull(price)}',
          description: _descriptionController.text.trim(),
          type: _selectedEmploymentType?.displayLabel ?? 'Full-time',
          categoryName: _selectedCategory?.name ?? 'Other',
          // Jobs never carry urgency — the start date lives in attributes.
          urgency: kJobUrgency,
          pricingType: _selectedPricingType,
          // Same coordinate precedence as requests and offers below: the map
          // pin, else the coordinate of the chosen place.
          //
          // Jobs used to be posted with a location LABEL and nothing else, even
          // though `JobModel` has carried these two columns all along. The Jobs
          // tab runs through the same ranking engine as Discover, where the
          // distance signal is the heaviest in the model — so every job in the
          // country was being scored at "the median distance of everything
          // else" rather than at its own. A job across the road and a job in
          // another county ranked identically on proximity.
          latitude: _pinnedLat ?? _location?.latitude,
          longitude: _pinnedLng ?? _location?.longitude,
          attributes: attributes,
          attributesSchemaVersion: schemaVersion,
        );

        final createdJob = await provider.createJob(
          job,
          currentUserId: currentUserId,
          imageFiles: const [],
          onImageUploadProgress: (completed, total) {
            if (mounted) {
              setState(() {
                _uploadedImages = completed;
                _totalImages = total;
              });
            }
          },
        );

        if (createdJob == null) {
          throw Exception(provider.postingError ?? 'Failed to create job');
        }
      } else {
        final post = PostModel(
          id: '',
          title: _titleController.text.trim(),
          description: _descriptionController.text.trim(),
          category: _selectedCategory ?? Category.all.last,
          location: location,
          price: price,
          // Offers never carry urgency — availability lives in attributes.
          urgency: _isOfferFlow ? kOfferUrgency : _selectedUrgency,
          type: _selectedType ?? PostType.request,
          pricingType: _selectedPricingType,
          employmentType: _selectedType == PostType.job ? _selectedEmploymentType : null,
          isUrgent: !_isOfferFlow && _selectedUrgency == Urgency.urgent,
          urgentExpiresAt: !_isOfferFlow && _selectedUrgency == Urgency.urgent
              ? DateTime.now().add(const Duration(hours: 1))
              : null,
          // Coordinate precedence: the map pin the user placed, else the
          // coordinate of the location they actually chose.
          //
          // The device's own position is deliberately NOT a fallback any more.
          // It used to be, which meant a post labelled "Nakuru" could carry the
          // coordinates of wherever the poster was standing when they wrote it
          // — the label and the pin disagreed, and distance sorting trusted the
          // wrong one. A chosen place now supplies its own coordinate (its own,
          // or its city's), so the two can no longer contradict each other.
          latitude: _pinnedLat ?? _location?.latitude,
          longitude: _pinnedLng ?? _location?.longitude,
          attributes: attributes,
          attributesSchemaVersion: schemaVersion,
        );

        final createdPost = await provider.createPost(
          post,
          currentUserId: currentUserId,
          imageFiles: _selectedImages.map((img) => img.file).toList(),
          onImageUploadProgress: (completed, total) {
            if (mounted) {
              setState(() {
                _uploadedImages = completed;
                _totalImages = total;
                if (_findingHelp) _upload = (done: completed, total: total);
              });
            }
          },
        );

        if (createdPost == null) {
          throw Exception(provider.postingError ?? 'Failed to create post');
        }
        if (createdPost.type == PostType.request) createdRequest = createdPost;
      }

      // A request is someone waiting for help: the finding-help card already
      // on screen turns to "Your request is live." now, with no wait added.
      // It closes the composer with `true` (_closeAfterPosting), so the shell
      // still learns a listing was created and puts Discover underneath.
      final request = createdRequest;
      if (request != null && _findingHelp) {
        if (mounted) setState(() => _postedRequest = request);
        return;
      }

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Row(
              children: [
                Icon(AppIcons.successFilled, color: Colors.white),
                SizedBox(width: 12),
                Text('Posted successfully!'),
              ],
            ),
            behavior: SnackBarBehavior.floating,
            backgroundColor: AppTheme.successGreen,
            shape: RoundedRectangleBorder(
              borderRadius: AppRadius.mdAll,
            ),
          ),
        );

        // true = a listing was created. The caller sends the author to Discover
        // on this result, so they see their post arrive in the feed.
        Navigator.of(context).pop(true);
      }
    } catch (e) {
      if (mounted) {
        // Back to the form, as it was: nothing was published.
        if (_findingHelp) {
          setState(() {
            _findingHelp = false;
            _upload = null;
          });
        }
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                const Icon(AppIcons.error, color: Colors.white),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    // Named for what was being published — "We couldn't post
                    // your offer…" — never "save your changes" for a listing
                    // that did not exist yet.
                    ErrorMapper.toMessage(
                      e,
                      context: (_selectedType ?? PostType.request).newPostErrorContext,
                    ),
                  ),
                ),
              ],
            ),
            behavior: SnackBarBehavior.floating,
            backgroundColor: AppTheme.errorRed,
            shape: RoundedRectangleBorder(
              borderRadius: AppRadius.mdAll,
            ),
            action: SnackBarAction(
              label: 'Retry',
              textColor: Colors.white,
              onPressed: _submitPost,
            ),
            // Flutter defaults `persist` to `action != null`, which would leave
            // this error bar on screen until it was tapped. Offering a retry
            // must not turn a notification into permanent furniture.
            persist: false,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isSubmitting = false;
        });
      }
    }
  }
}

class _TypeCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final String description;
  final bool isSelected;
  final VoidCallback onTap;

  /// The quieter third answer (a job): less padding, a smaller icon.
  final bool compact;

  const _TypeCard({
    required this.icon,
    required this.title,
    required this.description,
    required this.isSelected,
    required this.onTap,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final box = compact ? 40.0 : 52.0;

    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: EdgeInsets.all(compact ? 14 : 20),
        decoration: BoxDecoration(
          color: isSelected
              ? AppTheme.primaryAccent.withValues(alpha: 0.1)
              : (isDark ? AppTheme.darkCard : AppTheme.lightCard),
          borderRadius: AppRadius.lgAll,
          border: Border.all(
            color: isSelected
                ? AppTheme.primaryAccent
                : (isDark ? AppTheme.darkBorder : AppTheme.lightBorder),
            width: isSelected ? 2 : 1,
          ),
        ),
        child: Row(
          children: [
            Container(
              width: box,
              height: box,
              decoration: BoxDecoration(
                color: isSelected
                    ? AppTheme.primaryAccent.withValues(alpha: 0.2)
                    : (isDark ? AppTheme.darkSurface : AppTheme.lightBackground),
                borderRadius: AppRadius.mdAll,
              ),
              child: Icon(
                icon,
                color: isSelected
                    ? AppTheme.primaryAccent
                    : (isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary),
                size: compact ? 20 : 24,
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: (compact
                            ? Theme.of(context).textTheme.titleMedium
                            : Theme.of(context).textTheme.titleLarge)
                        ?.copyWith(
                      color: isSelected ? AppTheme.primaryAccent : null,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    description,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
            if (isSelected)
              Container(
                width: 24,
                height: 24,
                decoration: BoxDecoration(
                  color: AppTheme.primaryAccent,
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  AppIcons.check,
                  color: Colors.white,
                  size: 16,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// "This sounds like you're offering a service. Post as an offer?"
///
/// A suggestion with two answers and no third state: switch, or keep what was
/// chosen. It never blocks posting and never repeats itself for a kind the
/// person already said to keep.
class _TypeNudge extends StatelessWidget {
  const _TypeNudge({
    required this.suggested,
    required this.chosen,
    required this.onSwitch,
    required this.onKeep,
  });

  final PostType suggested;
  final PostType chosen;
  final VoidCallback onSwitch;
  final VoidCallback onKeep;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final keep = chosen == PostType.offer ? 'Keep as an offer' : 'Keep as a request';
    return AppCard(
      padding: const EdgeInsets.fromLTRB(AppSpace.lg, AppSpace.md, AppSpace.sm, AppSpace.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(right: AppSpace.sm),
            child: Text(
              postIntentNudge(suggested),
              style: AppTypeScale.bodyM.copyWith(
                fontFamily: AppTypeScale.family,
                color: c.contentPrimary,
              ),
            ),
          ),
          Wrap(
            spacing: AppSpace.xs,
            children: [
              TextButton(
                onPressed: onSwitch,
                child: Text(postIntentSwitchLabel(suggested)),
              ),
              TextButton(
                onPressed: onKeep,
                style: TextButton.styleFrom(foregroundColor: c.contentSecondary),
                child: Text(keep),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ImageSourceOption extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  const _ImageSourceOption({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Column(
        children: [
          Container(
            width: 64,
            height: 64,
            decoration: BoxDecoration(
              color: AppTheme.primaryAccent.withValues(alpha: 0.12),
              borderRadius: AppRadius.lgAll,
            ),
            child: Icon(
              icon,
              color: AppTheme.primaryAccent,
              size: 28,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            label,
            style: Theme.of(context).textTheme.titleMedium,
          ),
        ],
      ),
    );
  }
}
