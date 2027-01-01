/// An amateur radio callsign, with or without an SSID from 0 to 99.
///
/// Prefixes take one of three forms (`W`/`KM`, `S5`, `2E`/`3DA`), then comes a
/// digit, then a suffix that ends in a letter. At most six characters, because
/// AX.25 addresses have no room for more.
final _callsign = RegExp(
  r'^(?=[A-Z0-9]{3,6}(?:-|$))'
  r'(?:[A-Z]{1,2}|[A-Z][0-9]|[0-9][A-Z]{1,2})[0-9][A-Z0-9]{0,3}[A-Z]'
  r'(?:-[0-9]{1,2})?$',
  caseSensitive: false,
);

/// Looks like a callsign, but is the usual placeholder for not having one.
final _placeholder = RegExp(r'^N0CALL(?:-|$)', caseSensitive: false);

/// Whether [value] has the format of an amateur radio callsign. Says nothing
/// about whether it was ever issued.
bool isValidCallsign(String value) =>
    _callsign.hasMatch(value) && !_placeholder.hasMatch(value);
