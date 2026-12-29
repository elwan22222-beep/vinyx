import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

const String kGithubRepo = 'USERNAME/vinyx';

Future<void> checkForUpdate(
  BuildContext context, {
  bool manual = false,
}) async {
  void say(String msg) {
    if (manual && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(msg)),
      );
    }
  }

  try {
    final info = await PackageInfo.fromPlatform();
    final current = int.tryParse(info.buildNumber) ?? 0;

    final res = await http
        .get(
          Uri.parse(
            'https://api.github.com/repos/$kGithubRepo/releases/latest',
          ),
          headers: {'Accept': 'application/vnd.github+json'},
        )
        .timeout(const Duration(seconds: 12));

    if (res.statusCode != 200) {
      say('تعذّر التحقق من التحديث');
      return;
    }

    final data = jsonDecode(res.body) as Map<String, dynamic>;
    final tag = (data['tag_name'] ?? '').toString();
    final latest = int.tryParse(tag.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;

    String? apkUrl;
    final assets = (data['assets'] as List?) ?? [];
    for (final a in assets) {
      final url = (a as Map)['browser_download_url']?.toString();
      if (url != null && url.toLowerCase().endsWith('.apk')) {
        apkUrl = url;
        break;
      }
    }

    if (latest <= current || apkUrl == null) {
      say('إنت على أحدث نسخة ✅');
      return;
    }

    if (!context.mounted) return;

    final notes = (data['body'] ?? '').toString().trim();
    final go = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('في نسخة جديدة من Vinyx 🎵'),
        content: SingleChildScrollView(
          child: Text(notes.isEmpty ? 'تحديث جديد جاهز للتحميل.' : notes),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('بعدين'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('حمّل التحديث'),
          ),
        ],
      ),
    );

    if (go == true) {
      await launchUrl(
        Uri.parse(apkUrl),
        mode: LaunchMode.externalApplication,
      );
    }
  } catch (_) {
    say('تعذّر التحقق من التحديث');
  }
}