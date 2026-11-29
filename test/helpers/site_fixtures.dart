import 'dart:math' as math;

import 'package:nfc_attendance/core/api/api_models.dart';
import 'package:nfc_attendance/core/location/gps_fix.dart';

const office = Site(id: 7, name: 'Centrix Office', lat: 29.3759, lng: 47.9774, radiusM: 100);

/// A fix [meters] due north of [office] (haversine distance is exact on a meridian).
GpsFix north(double meters, {double accuracy = 0, Site from = office, DateTime? capturedAt}) => GpsFix(
  lat: from.lat + meters / 6371008.8 * 180 / math.pi,
  lng: from.lng,
  accuracyM: accuracy,
  isMocked: false,
  capturedAt: capturedAt ?? DateTime.utc(2026, 11, 27, 6),
);
