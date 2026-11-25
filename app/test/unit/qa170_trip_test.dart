import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/features/trip_planner/trip_planner_screen.dart';

void main() {
  test('R-50: a skipped ride says why, matching the server rules', () {
    expect(
      rejectedTripReason(distanceKm: 12, usedPct: -3),
      contains('không thấp hơn'),
    );
    expect(rejectedTripReason(distanceKm: 0.2, usedPct: 1), contains('0.3 km'));
    expect(
      rejectedTripReason(distanceKm: 320, usedPct: 60),
      contains('300 km'),
    );
    expect(
      rejectedTripReason(distanceKm: 10, usedPct: 60),
      contains('Mức hao'),
    );
  });

  test('R-63: a short ride is "dưới 1%", not 0%', () {
    expect(tripPctText(0.3), 'dưới 1%');
    expect(tripPctText(0.6), '1%');
    expect(tripPctText(12.4), '12%');
  });
}
