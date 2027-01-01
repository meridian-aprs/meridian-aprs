import 'package:material_ui/material_ui.dart';

import '../../core/callsign.dart';

/// A validated text form field for amateur radio callsign entry.
///
/// Validates against [isValidCallsign].
///
/// Validation fires on user interaction via
/// [AutovalidateMode.onUserInteraction] — no submit required to see errors.
class CallsignField extends StatelessWidget {
  const CallsignField({
    super.key,
    required this.controller,
    this.focusNode,
    this.onChanged,
    this.label = 'Callsign',
    this.validator,
  });

  final TextEditingController controller;
  final FocusNode? focusNode;
  final ValueChanged<String>? onChanged;
  final String label;

  /// Checks a callsign that is otherwise valid.
  final FormFieldValidator<String>? validator;

  String? _validate(String? value) {
    if (value == null || value.trim().isEmpty) {
      return 'Callsign is required';
    }
    if (!isValidCallsign(value.trim())) {
      return 'Invalid callsign format';
    }
    return validator?.call(value);
  }

  @override
  Widget build(BuildContext context) {
    return TextFormField(
      controller: controller,
      focusNode: focusNode,
      autovalidateMode: AutovalidateMode.onUserInteraction,
      validator: _validate,
      onChanged: onChanged,
      textCapitalization: TextCapitalization.characters,
      decoration: InputDecoration(
        labelText: label,
        hintText: 'e.g. W1ABC-9',
        prefixIcon: const Icon(Icons.radio),
        border: const OutlineInputBorder(),
      ),
    );
  }
}
