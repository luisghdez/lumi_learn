import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:lumi_learn_app/application/controllers/auth_controller.dart';
import 'package:lumi_learn_app/data/assets_data.dart';
import 'package:lumi_learn_app/application/models/question.dart';
import 'package:lumi_learn_app/screens/courses/lessons/lesson_result_screen.dart';
import 'package:lumi_learn_app/application/services/api_service.dart';
import 'package:lumi_learn_app/utils/latex_text.dart';
import 'package:lumi_learn_app/widgets/upgrade_popup.dart';
import 'package:lumi_learn_app/screens/streak/streakScreen.dart';
import 'package:lumi_learn_app/application/services/podcast_service.dart';
import 'package:lumi_learn_app/application/services/analytics_service.dart';
import 'package:uuid/uuid.dart';

class CourseController extends GetxController {
  CourseController({ApiService? apiService})
      : _apiService = apiService ?? ApiService();
  final ApiService _apiService;
  final AuthController authController = Get.find();
  RxBool isInitialized = false.obs;

  // Reactive variable to store the active planet
  var activePlanet = Rxn<Planet>();
  final activeLessonIndex = 0.obs; // example lesson index
  final activeQuestionIndex = 0.obs;
  var isLoading = false.obs;
  var isPaginating = false.obs; // Separate loading state for pagination
  var courses = [].obs;
  var featuredCourses = [].obs;

  // Pagination state for saved courses
  var currentPage = 1.obs;
  var totalPages = 1.obs;
  var hasNextPage = false.obs;
  var hasPreviousPage = false.obs;
  var totalCount = 0.obs;
  var currentSubject = ''.obs; // Track current subject filter
  var onboardingSelectedSubjects =
      <String>[].obs; // Subjects selected during onboarding
  var selectedCourseId = ''.obs;
  var selectedCourseTitle = ''.obs;
  var selectedCourseHasEmbeddings = false.obs;
  var selectedCourseSummary = ''.obs;
  final questionsCount = 0.obs;
  var lessons = <Map<String, dynamic>>[].obs;
  var flashcards = <Map<String, dynamic>>[].obs;
  final RxList<Question> computedQuestions = <Question>[].obs;
  RxBool showGreenGlow = false.obs;
  final AudioPlayer _audioPlayer = AudioPlayer();
  int totalXP = 15; // 50 default
  String lessonAttemptId = const Uuid().v4();
  Stopwatch _lessonClock = Stopwatch()..start();
  int? _frozenXp;
  int? _frozenDurationMs;
  String? _reportedCompletionAttempt;
  bool _completingLesson = false;

  // Add a reactive search string.
  var searchQuery = ''.obs;

  @override
  void onInit() {
    super.onInit();
    // Fetch courses when the controller is initialized
    fetchCoursesForHome(); // Limit to 5 for home screen
    fetchFeaturedCourses();
  }

  void setSearchQuery(String query) {
    searchQuery.value = query;
  }

  // Method to set the active planet
  void setActivePlanet(Planet planet) {
    activePlanet.value = planet;
  }

  void setActiveLessonIndex(int lessonIndex) {
    _completingLesson = false;
    isLoading.value = false;
    activeLessonIndex.value = lessonIndex;
    activeQuestionIndex.value = 0;
    lessonAttemptId = const Uuid().v4();
    totalXP = 15;
    _lessonClock = Stopwatch()..start();
    _frozenXp = null;
    _frozenDurationMs = null;
    _reportedCompletionAttempt = null;
    final lessonId = lessonIndex < lessons.length
        ? lessons[lessonIndex]['id']?.toString()
        : null;
    unawaited(AnalyticsService.instance.log('lesson_started', {
      'course_id': selectedCourseId.value,
      'lesson_id': lessonId,
      'lesson_attempt_id': lessonAttemptId,
      'lesson_ordinal': lessonIndex + 1,
    }));
  }

  void loadQuestions({bool quickStart = false}) {
    final allQuestions = getQuestions(includeSpeaking: !quickStart);

    if (quickStart) {
      // The onboarding lesson is deliberately short and never asks for
      // microphone access. Prefer quick tap-based questions, then fill any
      // remaining spots with other non-speaking activities.
      final quickQuestions = allQuestions
          .where((question) =>
              question.lessonType == LessonType.multipleChoice ||
              question.lessonType == LessonType.fillInTheBlank)
          .take(5)
          .toList();

      if (quickQuestions.length < 5) {
        final alreadyIncluded = quickQuestions.toSet();
        quickQuestions.addAll(
          allQuestions
              .where((question) =>
                  question.lessonType != LessonType.speakAll &&
                  question.lessonType != LessonType.writeAll &&
                  !alreadyIncluded.contains(question))
              .take(5 - quickQuestions.length),
        );
      }

      computedQuestions.value = quickQuestions;
    } else {
      computedQuestions.value = allQuestions;
    }
    questionsCount.value = computedQuestions.length;
    if (computedQuestions.isNotEmpty) _trackQuestionViewed();
  }

  void _trackQuestionViewed() {
    final index = activeQuestionIndex.value;
    if (index >= computedQuestions.length) return;
    unawaited(AnalyticsService.instance.log('question_viewed', {
      'course_id': selectedCourseId.value,
      'lesson_attempt_id': lessonAttemptId,
      'question_ordinal': index + 1,
      'question_count': computedQuestions.length,
      'question_type': computedQuestions[index].lessonType.name,
    }));
  }

  void addPlaceholderCourse(Map<String, dynamic> course) {
    courses.add(course);
  }

  // Update a placeholder course once the backend call finishes
  void updatePlaceholderCourse(
      String tempId, Map<String, dynamic> updatedData) {
    int index = courses.indexWhere((course) => course['id'] == tempId);
    if (index != -1) {
      courses[index] = {...courses[index], ...updatedData};
    }
  }

  void removePlaceholderCourse(String tempId) {
    courses.removeWhere((course) => course['id'] == tempId);
  }

  void nextQuestion() async {
    if (_completingLesson) return;
    if (activeQuestionIndex.value < computedQuestions.length - 1) {
      activeQuestionIndex.value++;
      _trackQuestionViewed();
    } else {
      _completingLesson = true;
      // Last question → complete lesson
      final attempt = lessonAttemptId;
      final courseId = selectedCourseId.value;
      final uid = authController.firebaseUser.value?.uid;
      final completion = await completeCurrentLesson();
      if (lessonAttemptId != attempt ||
          selectedCourseId.value != courseId ||
          authController.firebaseUser.value?.uid != uid) return;
      if (completion == null) {
        _completingLesson = false;
        Get.dialog(
            Builder(
                builder: (dialogContext) => AlertDialog(
                      title: const Text('Progress not saved'),
                      content: const Text(
                          'Your lesson is finished, but we could not save it yet. Please retry.'),
                      actions: [
                        TextButton(
                            onPressed: () {
                              Navigator.of(dialogContext).pop();
                              nextQuestion();
                            },
                            child: const Text('Retry'))
                      ],
                    )),
            barrierDismissible: false);
        return;
      }
      final streakInfo = completion['streakInfo'];

      // Show LessonResultScreen first (stars)
      playLessonCompleteSound();
      await Get.offAll(() => LessonResultScreen(
            backgroundImage: activePlanet.value!.backgroundPaths.first,
            xp: (completion['xpAwarded'] as num?)?.toInt() ?? 0,
          ));

      // 🔥 Always update local streak, even if not extended
      if (streakInfo != null) {
        final int newStreak = streakInfo['newStreak'];
        authController.streakCount.value = newStreak;

        // 🎬 Show cutscene only if streakExtended
        if (streakInfo['streakExtended'] == true) {
          await Get.to(() => StreakCelebrationScreen(newStreak: newStreak));
        }
      }
    }
  }

  // test questions
  // List<Question> getQuestions() {
  //   // return questions based on activeCourseId and activeLessonIndex
  //   return [
  //     Question(
  //       questionText: 'Explain what you just learned in your own words.',
  //       options: [],
  //       flashcards: [
  //         Flashcard(
  //             term: 'Black Holes',
  //             definition:
  //                 'A region in space where gravity is so intense that nothing, not even light, can escape.'),
  // Flashcard(
  //     term: 'Event Horizon',
  //     definition:
  //         'The boundary around a black hole beyond which nothing can return.'),
  // Flashcard(
  //     term: 'Gravitational Waves',
  //     definition:
  //         'Ripples in the fabric of space-time generated by violent cosmic events.'),
  //       ],
  //       lessonType: LessonType.speakAll,
  //     ),
  // Question(
  //   questionText:
  //       'Q1 What is the answer to this question if this was a long question of the question and a question?',
  //   options: ['Paris', 'London', 'Berlin', 'Madrid'],
  //   correctAnswer: 'Paris',
  //   lessonType: LessonType.multipleChoice,
  // ),
  // Question(
  //   questionText:
  //       'Q2 What is the 3333 to this question if this was a long question of the question and a question?',
  //   options: ['Paris', 'London', 'Berlin', 'Madrid'],
  //   correctAnswer: 'Paris',
  //   lessonType: LessonType.multipleChoice,
  // ),
  // Question(
  //   questionText:
  //       'The capital of _____ is Rome and tmore questions an ksdfkasdfkad dfhasd fhsa d dfh  .',
  //   options: [
  //     'Italy',
  //     'Paris',
  //     'Berlin',
  //     'Madrid',
  //     'London',
  //     'Tokyo',
  //     'New York City'
  //   ],
  //   correctAnswer: 'Italy',
  //   lessonType: LessonType.fillInTheBlank,
  // ),
  // // Type in everything you learned
  // Question(
  //   questionText:
  //       'Type in everything you learned up to this point in one minute!',
  //   options: [],
  //   lessonType: LessonType.writeAll,
  // ),
  // Question(
  //   questionText: 'Match the Terms',
  //   options: [],
  //   flashcards: [
  //     Flashcard(
  //         term: 'Term 1',
  //         definition: 'Definition of term 1 which shuld be long like this'),
  //     Flashcard(
  //         term: 'Term 2',
  //         definition: 'Definition of term 2 which shuld be long like this'),
  //     Flashcard(
  //         term: 'Term 3',
  //         definition: 'Definition of term 3 which shuld be long like this'),
  //     Flashcard(
  //         term: 'Term 4',
  //         definition: 'Definition of term 4 which shuld be long like this'),
  //   ],
  //   lessonType: LessonType.matchTheTerms,
  // ),
  // Question(
  //   questionText: 'Flashcards',
  //   options: [],
  //   flashcards: [
  //     Flashcard(term: 'Term 1', definition: 'Definition of term 1'),
  //     Flashcard(term: 'Term 2', definition: 'Definition of term 2'),
  //     Flashcard(term: 'Term 3', definition: 'Definition of term 3'),
  //     Flashcard(term: 'Term 4', definition: 'Definition of term 4'),
  //   ],
  //   lessonType: LessonType.flashcards,
  // ),
  //   ];
  // }

  List<Question> getQuestions({bool includeSpeaking = true}) {
    // Check if lessons have been loaded
    if (lessons.isEmpty) return [];

    // Get the currently active lesson using activeLessonIndex
    final lesson = lessons[activeLessonIndex.value];
    final List<Question> questions = [];

    // 1) Parse flashcards (if available) as one question type.
    final flashcardsJson = lesson['flashcards'];
    if (flashcardsJson != null && flashcardsJson is List) {
      final flashcards = flashcardsJson.map<Flashcard>((f) {
        return Flashcard(
          term: f['term'] ?? '',
          definition: f['definition'] ?? '',
        );
      }).toList();

      // Using lesson title as a label (or change as needed)
      questions.add(Question(
        questionText: lesson['title'] ?? 'Flashcards',
        options: [],
        lessonType: LessonType.flashcards,
        flashcards: flashcards,
      ));
    }

    // 2) Parse multiple choice questions.
    final multipleChoiceJson = lesson['multipleChoice'];
    if (multipleChoiceJson != null && multipleChoiceJson is List) {
      for (final mcItem in multipleChoiceJson) {
        final correctAnswer = mcItem['correctAnswer']?.toString() ?? '';

        final options = (mcItem['options'] as List<dynamic>?)
                ?.map((opt) => opt.toString())
                .toList() ??
            [];
        // shuffle options
        options.shuffle();
        // Ensure the correct answer is in the options list
        if (options.contains(correctAnswer)) {
          questions.add(Question(
            questionText: mcItem['questionText'] ?? '',
            options: options,
            correctAnswer: correctAnswer,
            lessonType: LessonType.multipleChoice,
          ));
        }
      }
    }

    // 3) Parse fill in the blank questions.
    final fillInTheBlankJson = lesson['fillInTheBlank'];
    if (fillInTheBlankJson != null && fillInTheBlankJson is List) {
      for (final fibItem in fillInTheBlankJson) {
        final correctAnswer = fibItem['correctAnswer']?.toString() ?? '';

        final options = (fibItem['options'] as List<dynamic>?)
                ?.map((opt) => opt.toString())
                .toList() ??
            [];
        // shuffle options
        options.shuffle();
        if (options.contains(correctAnswer)) {
          questions.add(Question(
            questionText: fibItem['questionText'] ?? '',
            options: options,
            correctAnswer: correctAnswer,
            lessonType: LessonType.fillInTheBlank,
          ));
        }
      }
    }

    // ----------------------------------------
    // Additional logic for flashcards / matchTheTerms
    // ----------------------------------------

    // Case 1: Exactly one question that is flashcards.
    if (questions.length == 1 &&
        questions[0].lessonType == LessonType.flashcards) {
      final flashcards = questions[0].flashcards;
      if (flashcards.isNotEmpty) {
        questions.addAll(_buildMatchChunks(flashcards));
      }
    }
    // Case 2: More than one question.
    else if (questions.length > 1) {
      // Look for a flashcards question in the list.
      final int flashcardsIndex =
          questions.indexWhere((q) => q.lessonType == LessonType.flashcards);
      if (flashcardsIndex != -1) {
        final flashcards = questions[flashcardsIndex].flashcards;
        if (flashcards.isNotEmpty) {
          questions.removeAt(flashcardsIndex);
          questions.addAll(_buildMatchChunks(flashcards));
        }
      }
      questions.shuffle();
    }

    // After processing and shuffling the standard questions, optionally add a
    // "speak all" question. Quick-start onboarding lessons skip this step.
    // Use the first 3 flashcards from the lesson (or all if there are fewer).
    final speakFlashcards = (lesson['flashcards'] as List<dynamic>?)
            ?.take(3)
            .map((f) => Flashcard(
                  term: f['term'] ?? '',
                  definition: f['definition'] ?? '',
                ))
            .toList() ??
        [];

    // Check if there's a custom prompt from speakQuestion
    final speakQuestionJson = lesson['speakQuestion'];
    final customPrompt = (speakQuestionJson != null && speakQuestionJson is Map)
        ? speakQuestionJson['prompt']
        : null;

    if (includeSpeaking) {
      questions.add(Question(
        questionText: customPrompt ??
            "Explain everything you remember about this lesson.",
        options: [],
        flashcards: speakFlashcards,
        lessonType: LessonType.speakAll,
      ));
    }

    questionsCount.value = questions.length;
    return questions;
  }

  LessonType parseLessonType(String? lessonTypeString) {
    switch (lessonTypeString) {
      case 'multipleChoice':
        return LessonType.multipleChoice;
      case 'fillInTheBlank':
        return LessonType.fillInTheBlank;
      case 'speakAll':
        return LessonType.speakAll;
      case 'writeAll':
        return LessonType.writeAll;
      case 'matchTheTerms':
        return LessonType.matchTheTerms;
      case 'flashcards':
        return LessonType.flashcards;
      default:
        print('Unknown lesson type: $lessonTypeString');
        // Handle unknown or unimplemented lesson types safely
        return LessonType.multipleChoice;
    }
  }

  /// Splits [flashcards] into match-the-terms chunks of up to 4 cards each.
  /// Any chunk smaller than [minChunkSize] is padded by borrowing cards from
  /// elsewhere in the full list so the match game always has enough pairs.
  List<Question> _buildMatchChunks(
    List<Flashcard> flashcards, {
    int chunkSize = 4,
    int minChunkSize = 3,
  }) {
    final List<Question> matchQuestions = [];

    for (int i = 0; i < flashcards.length; i += chunkSize) {
      List<Flashcard> chunk = List<Flashcard>.from(
          flashcards.sublist(i, min(i + chunkSize, flashcards.length)));

      // Pad short final chunks so the match game always has at least minChunkSize pairs.
      if (chunk.length < minChunkSize && flashcards.length >= minChunkSize) {
        final chunkTerms = chunk.map((c) => c.term).toSet();
        final candidates = flashcards
            .where((c) => !chunkTerms.contains(c.term))
            .toList()
          ..shuffle(Random());
        for (final card in candidates) {
          if (chunk.length >= minChunkSize) break;
          chunk.add(card);
        }
      }

      matchQuestions.add(Question(
        questionText: "Match the Terms",
        options: [],
        lessonType: LessonType.matchTheTerms,
        flashcards: chunk,
      ));
    }

    return matchQuestions;
  }

  Future<Map<String, dynamic>> createCourse({
    required List<File> files,
    required String language,
    required String visibility,
    String content = '',
    String? classId,
    DateTime? dueDate,
  }) async {
    isLoading.value = true;
    final generationStartedAt = DateTime.now();

    try {
      // Check if user has available course slots
      if (!checkCourseSlotAvailable()) {
        isLoading.value = false;
        return {}; // Return empty map to indicate no course was created
      }
      unawaited(AnalyticsService.instance.log('course_generation_submitted', {
        'input_count': files.length,
        'has_plain_input': content.trim().isNotEmpty,
      }));

      final token = await authController.getIdToken();
      if (token == null) {
        isLoading.value = false;
        Get.back();
        throw Exception("No user token found.");
      }

      final apiService = ApiService();
      final response = await apiService.createCourse(
        token: token,
        files: files,
        content: content,
        classId: classId,
        dueDate: dueDate,
        language: language,
        visibility: visibility,
      );

      if (response.statusCode == 201) {
        final responseData = jsonDecode(response.body);
        final courseId = responseData['courseId'] as String;
        final lessonCount = responseData['lessonCount'];
        final hasEmbeddings = responseData['hasEmbeddings'] ?? true;
        final courseTitle = responseData['title'] ?? 'New Course';
        final courseDescription =
            responseData['description'] ?? 'Course description';
        final courseSubject = responseData['subject'] ?? '';
        unawaited(AnalyticsService.instance
            .log('course_generation_completed_client', {
          'course_id': courseId,
          'duration_ms':
              DateTime.now().difference(generationStartedAt).inMilliseconds,
          'lesson_count': lessonCount,
        }));

        // Podcast generation is optional and must not delay the usable course.
        unawaited(() async {
          try {
            await PodcastService().createPodcast(
              token: token,
              courseId: courseId,
              title: courseTitle,
            );
          } catch (error, stack) {
            await AnalyticsService.instance.failure(
                'podcast_generation_failed', 'create_podcast', error, stack);
          }
        }());

        final newCourse = {
          'id': courseId,
          'title': courseTitle,
          'description': courseDescription,
          'createdBy': authController.firebaseUser.value?.uid ?? 'unknown',
          'totalLessons': lessonCount,
          'hasEmbeddings': hasEmbeddings,
          'subject': courseSubject,
          'loading': false,
        };

        courses.insert(0, newCourse);

        authController.courseSlotsUsed.value++;

        return {
          'courseId': courseId,
          'lessonCount': lessonCount,
          'title': courseTitle,
          'hasEmbeddings': hasEmbeddings
        };
      } else {
        unawaited(
            AnalyticsService.instance.log('course_generation_failed_client', {
          'http_status': response.statusCode,
          'duration_ms':
              DateTime.now().difference(generationStartedAt).inMilliseconds,
        }));
        Get.snackbar(
          "Error",
          "Failed to create course.",
          backgroundColor: Colors.red,
          colorText: Colors.white,
        );
        throw Exception('Failed to create course: ${response.body}');
      }
    } catch (e) {
      Get.snackbar(
        "Error",
        "Something went wrong. Please try again.",
        backgroundColor: Colors.red,
        colorText: Colors.white,
      );
      throw Exception(e);
    } finally {
      isLoading.value = false;
    }
  }

  Future<bool> saveSharedCourse(String courseId, String courseTitle) async {
    // Check if the course is already in the saved courses list.
    if (courses.any((course) => course['id'] == courseId)) {
      Get.snackbar(
        "Already Saved",
        "You've already saved this course!",
        backgroundColor: const Color.fromARGB(141, 0, 0, 0),
        colorText: Colors.white,
      );
      return false; // Duplicate found.
    }

    try {
      // Get the user's authentication token.
      final String? token = await authController.getIdToken();
      if (token == null) {
        print("No user token found. Cannot save course.");
        return false;
      }

      // Call the API service to create a saved course.
      final response = await _apiService.createSavedCourse(
        token: token,
        courseId: courseId,
      );

      if (response.statusCode == 201) {
        final responseData = jsonDecode(response.body);
        // Add the saved course at the top of the list.
        final newCourse = {
          'id': courseId,
          'title': courseTitle,
          'totalLessons': responseData['lessonCount'] ?? 0,
          'hasEmbeddings': responseData['hasEmbeddings'] ?? false,
          'subject': responseData['subject'] ?? '',
        };
        courses.insert(0, newCourse);

        return true;
      } else {
        print("Failed to save course: ${response.statusCode} ${response.body}");
        return false;
      }
    } catch (e) {
      print("Error saving course: $e");
      return false;
    }
  }

  // Method to refresh current page after deletion
  Future<void> refreshCurrentPage() async {
    await fetchCourses(
      subject: currentSubject.value.isEmpty ? null : currentSubject.value,
      page: currentPage.value,
      limit: 10,
    );
  }

  // Method to refresh home screen courses (first 5 saved courses)
  Future<void> refreshHomeCourses() async {
    await fetchCoursesForHome();
  }

  Future<bool> deleteSavedCourse(String courseId) async {
    try {
      // Get the user's authentication token.
      final String? token = await authController.getIdToken();
      if (token == null) {
        print("No user token found. Cannot delete course.");
        Get.snackbar(
          "Error",
          "Authentication required to delete course.",
          backgroundColor: Colors.red,
          colorText: Colors.white,
        );
        return false;
      }

      // Call the API service to delete the saved course.
      final apiService = ApiService();
      final response = await apiService.deleteSavedCourse(
        token: token,
        courseId: courseId,
      );

      if (response.statusCode == 200) {
        // Remove the course from the local list
        courses.removeWhere((course) => course['id'] == courseId);
        // Force reactive update
        courses.refresh();
        return true;
      } else if (response.statusCode == 404) {
        Get.snackbar(
          "Course Not Found",
          "This course was not found in your saved courses.",
          backgroundColor: Colors.orange,
          colorText: Colors.white,
        );
        return false;
      } else if (response.statusCode == 401) {
        Get.snackbar(
          "Unauthorized",
          "You are not authorized to delete this course.",
          backgroundColor: Colors.red,
          colorText: Colors.white,
        );
        return false;
      } else {
        print(
            "Failed to delete course: ${response.statusCode} ${response.body}");
        Get.snackbar(
          "Error",
          "Failed to delete course. Please try again.",
          backgroundColor: Colors.red,
          colorText: Colors.white,
        );
        return false;
      }
    } catch (e) {
      print("Error deleting course: $e");
      Get.snackbar(
        "Error",
        "Something went wrong. Please try again.",
        backgroundColor: Colors.red,
        colorText: Colors.white,
      );
      return false;
    }
  }

  // New method to fetch courses from the backend with pagination
  Future<void> fetchCourses(
      {int page = 1,
      int limit = 10,
      bool isPagination = false,
      String? subject}) async {
    print(
        'Fetching courses... page: $page, limit: $limit${subject != null ? ', subject: $subject' : ''}');

    // Store current subject filter
    if (!isPagination) {
      currentSubject.value = subject ?? '';
    }

    // Use appropriate loading state based on operation type
    if (isPagination) {
      isPaginating.value = true;
    } else {
      isLoading.value = true;
    }

    try {
      final token = await authController.getIdToken();
      if (token == null) {
        print('No user token found.');
        if (isPagination) {
          isPaginating.value = false;
        } else {
          isLoading.value = false;
        }
        return;
      }

      final apiService = ApiService();
      final response = await apiService.getCourses(
          token: token,
          page: page,
          limit: limit,
          subject: isPagination
              ? (currentSubject.value.isEmpty ? null : currentSubject.value)
              : subject);

      if (response.statusCode == 200) {
        // Parse the JSON response and store the courses in our RxList
        final data = jsonDecode(response.body);
        courses.value = data['courses'];

        // Update pagination state
        final pagination = data['pagination'];
        if (pagination != null) {
          currentPage.value = pagination['page'] ?? 1;
          totalPages.value = pagination['totalPages'] ?? 1;
          hasNextPage.value = pagination['hasNextPage'] ?? false;
          hasPreviousPage.value = pagination['hasPreviousPage'] ?? false;
          totalCount.value = pagination['totalCount'] ?? 0;
        }
      } else {
        print('Failed to fetch courses: ${response.statusCode}');
        Get.snackbar("Error", "Failed to fetch courses.",
            backgroundColor: Colors.red, colorText: Colors.white);
      }
    } catch (e) {
      print('Error fetching courses: $e');
      Get.snackbar("Error", "Something went wrong. Please try again.",
          backgroundColor: Colors.red, colorText: Colors.white);
    } finally {
      // Reset appropriate loading state
      if (isPagination) {
        isPaginating.value = false;
      } else {
        isLoading.value = false;
        isInitialized.value = true;
      }
    }
  }

  // Convenience methods for pagination
  Future<void> fetchNextPage() async {
    if (hasNextPage.value && !isPaginating.value) {
      await fetchCourses(
          page: currentPage.value + 1, limit: 10, isPagination: true);
    }
  }

  Future<void> fetchPreviousPage() async {
    if (hasPreviousPage.value && !isPaginating.value) {
      await fetchCourses(
          page: currentPage.value - 1, limit: 10, isPagination: true);
    }
  }

  // Method to fetch saved courses with subject filtering
  Future<void> fetchSavedCoursesForSubject(
      {String? subject, int page = 1, int limit = 10}) async {
    await fetchCourses(page: page, limit: limit, subject: subject);
  }

  // Method to fetch all courses by subject (for onboarding)
  Future<List<Map<String, dynamic>>> fetchAllCoursesBySubject({
    String? subject,
    int page = 1,
    int limit = 3,
  }) async {
    try {
      final token = await authController.getIdToken();
      if (token == null) {
        print('No user token found.');
        return [];
      }

      final apiService = ApiService();
      final response = await apiService.getAllCourses(
        token: token,
        page: page,
        limit: limit,
        subject: subject,
      );

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        final coursesList = data['courses'] as List?;
        if (coursesList != null) {
          return coursesList
              .map((course) => course as Map<String, dynamic>)
              .toList();
        }
      } else {
        print('Failed to fetch all courses: ${response.statusCode}');
      }
    } catch (e) {
      print('Error fetching all courses: $e');
    }
    return [];
  }

  // Method for home screen to fetch limited courses
  Future<void> fetchCoursesForHome() async {
    print('CourseController: fetchCoursesForHome called');
    await fetchCourses(page: 1, limit: 5);
    print('CourseController: fetchCoursesForHome completed');
  }

  Future<void> fetchFeaturedCourses() async {
    print('Fetching featured courses...');
    isLoading.value = true; // Start loading
    try {
      final token = await authController.getIdToken();
      if (token == null) {
        print('No user token found.');
        isLoading.value = false;
        return;
      }

      final apiService = ApiService();
      final response = await apiService.getFeaturedCourses(token: token);

      if (response.statusCode == 200) {
        // Parse the JSON response and store the courses in our RxList
        final data = jsonDecode(response.body);
        featuredCourses.value = data['courses'];
      } else {
        print('Failed to fetch courses: ${response.statusCode}');
        Get.snackbar("Error", "Failed to fetch courses.",
            backgroundColor: Colors.red, colorText: Colors.white);
      }
    } catch (e) {
      print('Error fetching courses: $e');
      Get.snackbar("Error", "Something went wrong. Please try again.",
          backgroundColor: Colors.red, colorText: Colors.white);
    } finally {
      isLoading.value = false; // Stop loading
      isInitialized.value = true;
    }
  }

  Future<bool> setSelectedCourseId(
    String courseId,
    String courseTitle, [
    bool hasEmbeddings = false,
  ]) async {
    lessons.value = []; // Clear the lessons list
    selectedCourseId.value = courseId;
    selectedCourseTitle.value = courseTitle;
    selectedCourseHasEmbeddings.value = hasEmbeddings;
    isLoading.value = true; // Start loading

    try {
      final token = await authController.getIdToken();
      if (token == null) {
        print('No user token found.');
        isLoading.value = false;
        return false;
      }

      final response =
          await _apiService.getLessons(token: token, courseId: courseId);

      final index = courses.indexWhere((course) => course['id'] == courseId);
      if (index != -1) {
        final clickedCourse = courses[index];
        courses.removeAt(index);
        courses.insert(0, clickedCourse);
      }

      lessons.value = []; // Clear the lessons list
      selectedCourseId.value = courseId;
      selectedCourseTitle.value = courseTitle;

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        lessons.value = List<Map<String, dynamic>>.from(data['lessons']);
        flashcards.value =
            List<Map<String, dynamic>>.from(data['mergedFlashcards']);
        selectedCourseSummary.value = data['summary'];

        try {
          final podcastService = PodcastService();
          final exists = await podcastService.podcastExists(
            token: token,
            courseId: courseId,
          );

          if (exists) {
            final metadata = await podcastService.getPodcastMetadata(
              token: token,
              courseId: courseId,
            );
            print(
                "🎧 Podcast metadata loaded for $courseId: ${metadata!.title}");
          } else {
            print(
                "ℹ️ No podcast yet for this course. You can generate it later.");
          }
        } catch (e) {
          print("⚠️ Could not load podcast metadata: $e");
        }
      } else {
        print(
            'Error fetching lessons: ${response.statusCode} - ${response.body}');
      }
      return response.statusCode == 200 && lessons.isNotEmpty;
    } catch (e) {
      print('Exception while fetching lessons: $e');
      lessons.clear();
      return false;
    } finally {
      isLoading.value = false;
    }
  }

  /// Fetch a course by ID and return its data (for deeplink sharing)
  Future<Map<String, dynamic>?> fetchCourseById(String courseId) async {
    try {
      final token = await authController.getIdToken();
      if (token == null) {
        print('No user token found.');
        Get.snackbar("Error", "Please log in to view this course.");
        return null;
      }

      final apiService = ApiService();
      final response = await apiService.getCourseById(
        token: token,
        courseId: courseId,
      );

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        return data['course'] as Map<String, dynamic>;
      } else {
        print(
            'Error fetching course: ${response.statusCode} - ${response.body}');
        Get.snackbar("Error", "Failed to load course details.");
        return null;
      }
    } catch (e) {
      print('Exception while fetching course by ID: $e');
      Get.snackbar("Error", "Could not load course: $e");
      return null;
    }
  }

  Future<Map<String, dynamic>?> completeCurrentLesson() async {
    final index = activeLessonIndex.value;
    if (index < 0 || index >= lessons.length) return null;
    final lessonId = lessons[index]['id']?.toString();
    final courseId = selectedCourseId.value;
    final attempt = lessonAttemptId;
    final uid = authController.firebaseUser.value?.uid;
    if (lessonId == null || courseId.isEmpty) return null;
    bool current() =>
        lessonAttemptId == attempt &&
        selectedCourseId.value == courseId &&
        activeLessonIndex.value == index &&
        index < lessons.length &&
        lessons[index]['id']?.toString() == lessonId &&
        authController.firebaseUser.value?.uid == uid;
    // A retry sends the exact same data even if time passes or the last answer
    // is tapped again. The server decides the actual XP award.
    final xp = _frozenXp ??= totalXP.clamp(0, 1000).toInt();
    final duration = _frozenDurationMs ??=
        _lessonClock.elapsedMilliseconds.clamp(0, 86400000).toInt();
    isLoading.value = true;
    try {
      final token = await authController.getIdToken();
      if (token == null || !current()) return null;
      final response = await _apiService.completeLesson(
        token: token,
        courseId: courseId,
        lessonId: lessonId,
        xp: xp,
        lessonAttemptId: attempt,
        durationMs: duration,
      );
      if (!current()) return null;
      if (response.statusCode != 200) return null;
      final responseData = jsonDecode(response.body) as Map<String, dynamic>;
      if (responseData['wasPreviouslyCompleted'] == true) {
        // A lost response after commit returns zero XP on retry. Refresh actual
        // totals rather than crediting XP twice or leaving stale local balance.
        await authController.fetchUserData();
        if (!current()) return null;
      } else {
        authController.xpCount.value +=
            (responseData['xpAwarded'] as num?)?.toInt() ?? 0;
      }
      lessons[index]['completed'] = true;
      lessons.refresh();
      if (_reportedCompletionAttempt != attempt) {
        _reportedCompletionAttempt = attempt;
        unawaited(AnalyticsService.instance.log('lesson_completed_client', {
          'course_id': courseId,
          'lesson_id': lessonId,
          'lesson_attempt_id': attempt,
        }));
      }
      final streak = responseData['streakInfo'];
      if (streak != null)
        authController.streakCount.value = streak['newStreak'] as int;
      return responseData;
    } catch (_) {
      return null;
    } finally {
      if (current()) isLoading.value = false;
    }
  }

  void submitAnswerForQuestion({
    required Question question,
    required String selectedAnswer,
    required BuildContext context,
  }) {
    unawaited(AnalyticsService.instance.log('question_answered', {
      'course_id': selectedCourseId.value,
      'lesson_attempt_id': lessonAttemptId,
      'question_ordinal': activeQuestionIndex.value + 1,
      'question_type': question.lessonType.name,
      'is_correct': selectedAnswer == question.correctAnswer,
    }));
    if (selectedAnswer == question.correctAnswer) {
      // Trigger the green glow:
      showGreenGlow.value = true;
      playCorrectAnswerSound();
      totalXP = (totalXP + 6).clamp(0, 1000).toInt();

      // Wait 300 milliseconds before moving on (adjust duration as needed)
      Future.delayed(const Duration(milliseconds: 300), () {
        showGreenGlow.value = false;
        nextQuestion();
      });
    } else {
      // Incorrect answer: show dialog and move the question to the end.
      Get.dialog(
        Align(
          alignment: Alignment.bottomCenter,
          child: Container(
            margin: const EdgeInsets.all(12),
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: const Color.fromARGB(255, 26, 26, 26),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.cancel, color: Colors.red.shade900, size: 30),
                    const SizedBox(width: 8),
                    const Text(
                      'Incorrect',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        color: Colors.white,
                        fontSize: 20,
                        decoration: TextDecoration.none,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                const Text(
                  "Correct Answer:",
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    decoration: TextDecoration.none,
                  ),
                ),
                const SizedBox(height: 8),
                SmartText(
                  question.correctAnswer ??
                      'No correct answer provided', // whatever field you store
                  style: const TextStyle(
                      fontSize: 16,
                      color: Colors.white,
                      fontWeight: FontWeight.normal,
                      decoration: TextDecoration.none),
                ),
                const SizedBox(height: 10),
                Align(
                  // widthFactor: double.infinity,
                  child: SizedBox(
                    width: double.infinity,
                    child: TextButton(
                      style: TextButton.styleFrom(
                        backgroundColor: Colors.red.shade900,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(6),
                        ),
                      ),
                      onPressed: () {
                        Get.back(); // Close the dialog

                        int index = computedQuestions.indexOf(question);
                        if (index != -1) {
                          final endSectionIndex =
                              computedQuestions.lastIndexWhere(
                            (q) =>
                                q.lessonType == LessonType.speakAll ||
                                q.lessonType == LessonType.writeAll,
                          );

                          if (endSectionIndex != -1) {
                            computedQuestions.insert(endSectionIndex, question);
                          } else {
                            computedQuestions.add(question);
                          }
                        }

                        nextQuestion();
                      },
                      child: const Text('GOT IT!'),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        barrierDismissible: false,
      );
    }
  }

  Future<void> playCorrectAnswerSound() async {
    await _audioPlayer.play(AssetSource('sounds/correct.wav'));
  }

  void playSmallCorrectSound() async {
    await _audioPlayer.play(AssetSource('sounds/small_correct.wav'));
  }

  void playLessonCompleteSound() async {
    await _audioPlayer.play(AssetSource('sounds/lesson_complete.wav'));
  }

  Future<void> fadeInWriteLessonSound(
      {Duration fadeDuration = const Duration(seconds: 2)}) async {
    // Start the sound with volume 0
    await _audioPlayer.setVolume(0.0);
    // Play the writing lesson music (ensure looping if desired)
    await _audioPlayer.play(AssetSource('sounds/writing_lesson_music.mp3'));

    // Gradually increase the volume to 1.0
    const int steps = 20;
    double stepVolume = 1.0 / steps;
    Duration stepDuration =
        Duration(milliseconds: fadeDuration.inMilliseconds ~/ steps);

    for (int i = 0; i < steps; i++) {
      await Future.delayed(stepDuration);
      double newVolume = stepVolume * (i + 1);
      await _audioPlayer.setVolume(newVolume);
    }
    await _audioPlayer.setVolume(1.0);
  }

  Future<void> fadeOutWriteLessonSound(
      {Duration fadeDuration = const Duration(seconds: 2)}) async {
    // Gradually decrease the volume from the current value (assumed 1.0) to 0
    const int steps = 20;
    double stepVolume = 1.0 / steps;
    Duration stepDuration =
        Duration(milliseconds: fadeDuration.inMilliseconds ~/ steps);

    for (int i = 0; i < steps; i++) {
      await Future.delayed(stepDuration);
      double newVolume = 1.0 - stepVolume * (i + 1);
      if (newVolume < 0) newVolume = 0;
      await _audioPlayer.setVolume(newVolume);
    }
    // Stop the writing lesson sound
    await _audioPlayer.stop();
    // Reset the volume back to full for subsequent sounds
    await _audioPlayer.setVolume(1.0);
  }

  /// Returns true if user has available course slots, false otherwise (and shows popup)
  bool checkCourseSlotAvailable() {
    final isPremium = authController.isPremium.value;
    final used = authController.courseSlotsUsed.value;
    final max = authController.maxCourseSlots.value;

    if (isPremium || used < max) {
      return true; // ✅ Proceed
    }

    // ❌ Show popup and block action
    showUpgradePopup(
      title: "You’ve reached your free course limit!",
      subtitle: "Upgrade to Lumi Premium for unlimited courses.",
    );

    return false;
  }

  void showUpgradePopup({required String title, String? subtitle}) {
    Get.dialog(
      useSafeArea: false,
      UpgradePopup(title: title, subtitle: subtitle),
      barrierDismissible: true,
    );
  }
}
