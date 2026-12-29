import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/features/auth/email_validator.dart';

void main() {
  group('validateEmail', () {
    test('accepts long and modern TLDs', () {
      expect(validateEmail('mix-qa@openmusicplayer.local'), isNull);
      expect(validateEmail('curator@anthropology.museum'), isNull);
      expect(validateEmail('traveler@booking.travel'), isNull);
      expect(validateEmail('tech@openmusicplayer.technology'), isNull);
    });

    test('accepts ordinary addresses', () {
      expect(validateEmail('listener@example.com'), isNull);
      expect(validateEmail('first.last+tag@sub.domain.io'), isNull);
      expect(validateEmail("o'brien@xn--mnchen-3ya.example"), isNull);
    });

    test('trims surrounding whitespace before validating', () {
      expect(validateEmail('  listener@example.com  '), isNull);
      expect(validateEmail('\tmix-qa@openmusicplayer.local\n'), isNull);
    });

    test('rejects clearly malformed input', () {
      expect(validateEmail(null), 'Please enter your email');
      expect(validateEmail(''), 'Please enter your email');
      expect(validateEmail('   '), 'Please enter your email');
      expect(validateEmail('listener'), 'Please enter a valid email');
      expect(validateEmail('@example.com'), 'Please enter a valid email');
      expect(validateEmail('listener@'), 'Please enter a valid email');
      expect(validateEmail('listener@example'), 'Please enter a valid email');
      expect(validateEmail('listener@.com'), 'Please enter a valid email');
      expect(validateEmail('listener@example.'), 'Please enter a valid email');
      expect(validateEmail('listener@a..com'), 'Please enter a valid email');
      expect(
          validateEmail('listener@exa@mple.com'), 'Please enter a valid email');
      expect(
          validateEmail('listener example.com'), 'Please enter a valid email');
    });
  });
}
