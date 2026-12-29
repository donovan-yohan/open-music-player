/// Shared email validation for the auth forms.
///
/// Deliberately permissive: exactly one `@`, a non-empty local part, a dot in
/// the domain and no whitespace. TLD length is not encoded here; the backend
/// is the authority on whether an address is deliverable.
String? validateEmail(String? value) {
  final email = value?.trim() ?? '';
  if (email.isEmpty) {
    return 'Please enter your email';
  }
  final at = email.indexOf('@');
  final domain = at < 0 ? '' : email.substring(at + 1);
  if (at <= 0 ||
      email.indexOf('@', at + 1) != -1 ||
      !domain.contains('.') ||
      domain.split('.').any((label) => label.isEmpty) ||
      email.contains(RegExp(r'\s'))) {
    return 'Please enter a valid email';
  }
  return null;
}
