import 'package:material_symbols_icons/symbols.dart';
import 'package:material_ui/material_ui.dart';

/// APRS-IS passcode input, hidden until the user reveals it.
class PasscodeField extends StatefulWidget {
  const PasscodeField({super.key, required this.controller, this.focusNode});

  final TextEditingController controller;
  final FocusNode? focusNode;

  @override
  State<PasscodeField> createState() => _PasscodeFieldState();
}

class _PasscodeFieldState extends State<PasscodeField> {
  bool _revealed = false;

  @override
  Widget build(BuildContext context) => TextFormField(
    controller: widget.controller,
    focusNode: widget.focusNode,
    keyboardType: TextInputType.number,
    obscureText: !_revealed,
    decoration: InputDecoration(
      labelText: 'APRS-IS Passcode',
      hintText: 'APRS-IS passcode (optional)',
      border: const OutlineInputBorder(),
      prefixIcon: const Icon(Symbols.lock),
      suffixIcon: IconButton(
        icon: Icon(_revealed ? Symbols.visibility_off : Symbols.visibility),
        tooltip: _revealed ? 'Hide passcode' : 'Show passcode',
        onPressed: () => setState(() => _revealed = !_revealed),
      ),
    ),
  );
}
