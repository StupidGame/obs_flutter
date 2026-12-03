import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'models.dart';
import 'obs_connection.dart';

class PluginsPage extends StatelessWidget {
  const PluginsPage({
    super.key,
    required this.installed,
    required this.enabled,
    required this.onImport,
    required this.onInstallStarter,
    required this.onAddScenes,
    required this.onRemove,
  });

  final List<PluginPack> installed;
  final bool enabled;
  final VoidCallback onImport;
  final VoidCallback onInstallStarter;
  final void Function(PluginPack) onAddScenes;
  final void Function(PluginPack) onRemove;

  @override
  Widget build(BuildContext context) {
    final starterInstalled = installed.any(
      (pack) => pack.id == PluginPack.starter.id,
    );
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text('プラグイン', style: Theme.of(context).textTheme.headlineSmall),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: enabled ? onImport : null,
          icon: const Icon(Icons.file_open_outlined),
          label: const Text('ファイルからインストール'),
        ),
        if (!starterInstalled)
          Card(
            child: ListTile(
              leading: const Icon(Icons.subtitles_outlined),
              title: const Text('配信用テロップ'),
              subtitle: const Text('開始前・休憩・画面共有のシーン'),
              trailing: TextButton(
                onPressed: enabled ? onInstallStarter : null,
                child: const Text('インストール'),
              ),
            ),
          ),
        for (final pack in installed)
          Card(
            child: ListTile(
              leading: const Icon(Icons.extension_outlined),
              title: Text(pack.name),
              subtitle: Text('v${pack.version} ・ ${pack.scenes.length} シーン'),
              trailing: PopupMenuButton<String>(
                tooltip: '${pack.name} の操作',
                enabled: enabled,
                onSelected: (action) {
                  if (action == 'add') {
                    onAddScenes(pack);
                  } else {
                    onRemove(pack);
                  }
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'add', child: Text('シーンを追加')),
                  PopupMenuItem(value: 'remove', child: Text('アンインストール')),
                ],
              ),
              onTap: enabled ? () => onAddScenes(pack) : null,
            ),
          ),
        const SizedBox(height: 24),
        Text('デスクトップの OBS', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 8),
        Card(
          child: ListTile(
            leading: const Icon(Icons.computer_outlined),
            title: const Text('OBS WebSocket'),
            subtitle: const Text('PC に入れたプラグインの公開コマンドを実行'),
            trailing: const Icon(Icons.chevron_right),
            onTap: enabled
                ? () => Navigator.push<void>(
                    context,
                    MaterialPageRoute(builder: (_) => const _DesktopPlugins()),
                  )
                : null,
          ),
        ),
      ],
    );
  }
}

class _DesktopPlugins extends StatefulWidget {
  const _DesktopPlugins();

  @override
  State<_DesktopPlugins> createState() => _DesktopPluginsState();
}

class _DesktopPluginsState extends State<_DesktopPlugins> {
  final _address = TextEditingController();
  final _password = TextEditingController();
  final _vendor = TextEditingController();
  final _request = TextEditingController();
  final _data = TextEditingController(text: '{}');
  bool _busy = false;
  String? _response;

  @override
  void dispose() {
    _address.dispose();
    _password.dispose();
    _vendor.dispose();
    _request.dispose();
    _data.dispose();
    super.dispose();
  }

  Future<void> _run({required bool test}) async {
    setState(() {
      _busy = true;
      _response = null;
    });
    try {
      final uri = Uri.tryParse(_address.text.trim());
      if (uri == null ||
          !{'ws', 'wss'}.contains(uri.scheme) ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty) {
        throw const FormatException('ws://192.168.1.10:4455 の形式で入力してください。');
      }
      final obs = ObsConnection(uri, _password.text);
      final Map<String, dynamic> result;
      if (test) {
        result = await obs.request('GetVersion');
      } else {
        final vendor = _vendor.text.trim();
        final request = _request.text.trim();
        if (vendor.isEmpty || request.isEmpty) {
          throw const FormatException('ベンダー名とリクエスト名を入力してください。');
        }
        final data = jsonDecode(_data.text);
        if (data is! Map<String, dynamic>) {
          throw const FormatException('データは JSON オブジェクトで指定してください。');
        }
        result = await obs.request('CallVendorRequest', {
          'vendorName': vendor,
          'requestType': request,
          'requestData': data,
        });
      }
      _response = test
          ? 'OBS ${result['obsVersion']} に接続しました。'
          : const JsonEncoder.withIndent('  ')
                .convert(result['responseData'] ?? result);
    } on FormatException catch (error) {
      _response = error.message;
    } on TimeoutException {
      _response = 'OBS から応答がありません。';
    } catch (_) {
      _response = 'OBS WebSocket に接続できませんでした。';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('OBS WebSocket')),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text(
          'PC の OBS で WebSocket サーバーを有効にしてください。ベンダー名とリクエスト名は、プラグインの説明に記載されています。',
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _address,
          keyboardType: TextInputType.url,
          autocorrect: false,
          decoration: const InputDecoration(
            labelText: '接続先',
            hintText: 'ws://192.168.1.10:4455',
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _password,
          obscureText: true,
          autocorrect: false,
          enableSuggestions: false,
          decoration: const InputDecoration(labelText: 'WebSocket パスワード'),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            onPressed: _busy ? null : () => _run(test: true),
            child: const Text('接続を確認'),
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _vendor,
          autocorrect: false,
          decoration: const InputDecoration(labelText: 'ベンダー名'),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _request,
          autocorrect: false,
          decoration: const InputDecoration(labelText: 'リクエスト名'),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _data,
          minLines: 2,
          maxLines: 6,
          autocorrect: false,
          decoration: const InputDecoration(labelText: 'リクエストデータ（JSON）'),
        ),
        const SizedBox(height: 12),
        FilledButton(
          onPressed: _busy ? null : () => _run(test: false),
          child: const Text('リクエストを送信'),
        ),
        if (_busy) const LinearProgressIndicator(),
        if (_response case final value?)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: SelectableText(value),
          ),
      ],
    ),
  );
}
