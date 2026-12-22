import 'dart:math' as math;

/// Backend accepts at most 20 distinct AP course IDs.
class ApOnboardingSelection {
  static const int maximum = 20;
  static int minimum(int available) => math.min(3, math.max(0, available));

  static List<String> validIds(
      Iterable<String> selected, Iterable<String> available) {
    final catalog = available.toSet();
    return selected
        .toSet()
        .where((id) => catalog.contains(id))
        .take(maximum)
        .toList();
  }

  static bool canContinue(
      Iterable<String> selected, Iterable<String> available) {
    final catalog = available.toSet();
    return validIds(selected, catalog).length >= minimum(catalog.length);
  }
}
