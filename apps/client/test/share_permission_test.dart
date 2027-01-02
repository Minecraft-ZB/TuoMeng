import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/share_permission.dart';

void main() {
  test('only peers advertising selective media get screen access', () {
    for (final value in [null, '', 'abc', '[]', '{"screenShare":"true"}']) {
      expect(shareAllowedTracks('old', value, []), isNull);
      final voice = shareAllowedTracks('old', value, ['mic2'])!;
      expect(voice.allTracksAllowed, isFalse);
      expect(voice.allowedTrackSids, ['mic2']);
    }
    const flag = '{"screenShare":true}';
    expect(shareAllowedTracks('new', flag, [])!.allTracksAllowed, isTrue);
    expect(shareAllowedTracks('new', flag, ['mic'])!.allTracksAllowed, isTrue);
  });
}
