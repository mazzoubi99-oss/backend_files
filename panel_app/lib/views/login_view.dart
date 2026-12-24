import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../api.dart';
import '../panel_controller.dart';

class LoginView extends StatefulWidget {
  const LoginView({super.key});

  @override
  State<LoginView> createState() => _LoginViewState();
}

class _LoginViewState extends State<LoginView> {
  final _password = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy || _password.text.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await Get.find<PanelController>().signIn(_password.text);
    } on ApiError catch (error) {
      if (mounted) setState(() => _error = error.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 360),
              child: Card(
                child: Padding(
                  padding: const EdgeInsets.all(26),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 16,
                    children: [
                      Text('لوحة تحكم المتاجر', style: Theme.of(context).textTheme.titleLarge),
                      TextField(
                        controller: _password,
                        obscureText: true,
                        autofocus: true,
                        textDirection: TextDirection.ltr,
                        decoration:
                            InputDecoration(labelText: 'كلمة المرور', errorText: _error),
                        onSubmitted: (_) => _submit(),
                      ),
                      FilledButton(
                          onPressed: _busy ? null : _submit, child: const Text('دخول')),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
}
