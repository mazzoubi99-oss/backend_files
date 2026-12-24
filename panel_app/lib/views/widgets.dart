import 'package:flutter/material.dart';

import '../api.dart';
import '../models.dart';

class StatusTag extends StatelessWidget {
  const StatusTag(this.text, this.tone, {super.key});
  final String text;
  final Tone tone;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final (ink, fill) = switch (tone) {
      Tone.ok => dark ? (0xFF74D3A5, 0xFF173326) : (0xFF17734F, 0xFFE2F3EA),
      Tone.warn => dark ? (0xFFEABF67, 0xFF362B12) : (0xFF8A5A00, 0xFFFBF0D6),
      Tone.bad => dark ? (0xFFFF9D94, 0xFF41201D) : (0xFFB3261E, 0xFFFBE6E4),
      Tone.idle => dark ? (0xFFA6B4AE, 0xFF27302D) : (0xFF5D6B65, 0xFFEAEEEC),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 2),
      decoration: BoxDecoration(color: Color(fill), borderRadius: BorderRadius.circular(20)),
      child: Text(text,
          style: TextStyle(color: Color(ink), fontSize: 13, fontWeight: FontWeight.w600)),
    );
  }
}

class Muted extends StatelessWidget {
  const Muted(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Text(text,
      style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant, fontSize: 13));
}

/// A form dialog that stays open, showing the reason, until the server accepts.
/// Closes with true after [onSubmit] finishes.
class FormDialog extends StatefulWidget {
  const FormDialog({
    super.key,
    required this.title,
    required this.children,
    required this.onSubmit,
    this.submitLabel = 'حفظ',
  });

  final String title, submitLabel;
  final List<Widget> children;
  final Future<void> Function() onSubmit;

  @override
  State<FormDialog> createState() => _FormDialogState();
}

class _FormDialogState extends State<FormDialog> {
  final _form = GlobalKey<FormState>();
  bool _busy = false;
  String? _error;

  Future<void> _submit() async {
    if (_busy || !_form.currentState!.validate()) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.onSubmit();
      if (mounted) Navigator.pop(context, true);
    } on ApiError catch (error) {
      if (mounted) setState(() => _error = error.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(widget.title),
        content: SizedBox(
          width: 460,
          child: Form(
            key: _form,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 14,
                children: [
                  const SizedBox(height: 2),
                  ...widget.children,
                  if (_error != null)
                    Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                ],
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
              onPressed: _busy ? null : () => Navigator.pop(context), child: const Text('إلغاء')),
          FilledButton(onPressed: _busy ? null : _submit, child: Text(widget.submitLabel)),
        ],
      );
}

class PanelField extends StatelessWidget {
  const PanelField(this.label, this.controller,
      {super.key, this.optional = false, this.minLength = 1, this.maxLength = 120, this.latin = false});

  final String label;
  final TextEditingController controller;
  final bool optional, latin;
  final int minLength, maxLength;

  @override
  Widget build(BuildContext context) => TextFormField(
        controller: controller,
        maxLength: maxLength,
        textDirection: latin ? TextDirection.ltr : null,
        decoration: InputDecoration(labelText: label, counterText: ''),
        validator: (value) {
          if (optional) return null;
          final length = (value ?? '').trim().length;
          if (length == 0) return 'هالخانة مطلوبة';
          return length < minLength ? 'على الأقل $minLength أحرف' : null;
        },
      );
}

class ChoiceField extends StatelessWidget {
  const ChoiceField(this.label, this.options, this.value, this.onChanged, {super.key});
  final String label;
  final Map<String, String> options;
  final String value;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) => DropdownButtonFormField<String>(
        initialValue: value,
        decoration: InputDecoration(labelText: label),
        items: [
          for (final option in options.entries)
            DropdownMenuItem(value: option.key, child: Text(option.value)),
        ],
        onChanged: (choice) => onChanged(choice!),
      );
}
