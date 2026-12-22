import 'package:flutter_test/flutter_test.dart';
import 'package:lumi_learn_app/screens/onboarding/ap_onboarding_selection.dart';

void main() {
  test('zero through three available courses never strand onboarding', () {
    for (var n = 0; n <= 3; n++) {
      final courses = List.generate(n, (i) => 'ap-$i');
      expect(ApOnboardingSelection.minimum(n), n);
      expect(ApOnboardingSelection.canContinue(courses, courses), true);
      if (n > 0) expect(ApOnboardingSelection.canContinue([], courses), false);
    }
  });
  test('21 selections cap at backend maximum and remove stale or repeated IDs',
      () {
    final courses = List.generate(21, (i) => 'ap-$i');
    final selected = ApOnboardingSelection.validIds(
        ['removed', ...courses, courses.first], courses);
    expect(selected.length, 20);
    expect(selected.first, courses.first);
    expect(selected.contains('removed'), false);
  });
}
