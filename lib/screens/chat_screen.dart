import 'dart:async';
import 'package:material_ui/material_ui.dart';
import 'package:intl/intl.dart';
import 'dart:convert';
import 'dart:typed_data';
import 'package:file_picker/file_picker.dart';
import 'package:record/record.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:provider/provider.dart';
import '../api_service.dart';
import '../app_state.dart';

String chatTime(dynamic value) {
  final date = DateTime.tryParse(value?.toString() ?? '');
  return date == null ? '' : DateFormat('MMM d, HH:mm').format(date.toLocal());
}

/// Poll only the visible foreground route. Transport can later be replaced.
class ChatScreen extends StatefulWidget {
  final String? conversationId;
  final String title;
  const ChatScreen({super.key, this.conversationId, this.title = 'Chat'});
  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> with WidgetsBindingObserver {
  final composer = TextEditingController();
  final recorder = AudioRecorder();
  Timer? timer;
  Timer? recordingTimer;
  bool recording = false;
  bool stoppingRecording = false;
  int recordingSeconds = 0;
  final BytesBuilder voiceBytes = BytesBuilder(copy: false);
  StreamSubscription<Uint8List>? voiceSubscription;
  Completer<void>? voiceStreamDone;
  List<dynamic> rows = [];
  bool loading = true, busy = false, sending = false, hasMore = false;
  bool foreground = true;
  String? error;
  bool get thread => widget.conversationId != null;
  String get path => '/chat/conversations/${widget.conversationId}';

  Future<Map<String, dynamic>> request(String path,
      {String method = 'GET', Map<String, dynamic>? body}) {
    return ApiService.request(path,
        method: method,
        body: body,
        token: context.read<AppState>().token,
        timeout: const Duration(seconds: 20));
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => refresh());
    timer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (foreground && (ModalRoute.of(context)?.isCurrent ?? false)) refresh();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    foreground = state == AppLifecycleState.resumed;
    if (foreground && (ModalRoute.of(context)?.isCurrent ?? false)) refresh();
  }

  Future<void> refresh({bool older = false}) async {
    if (busy || !mounted) return;
    busy = true;
    try {
      final suffix =
          older && rows.isNotEmpty ? '?before=${rows.last['_id']}' : '';
      final data = await request(
          thread ? '$path/messages$suffix' : '/chat/conversations');
      if (!mounted) return;
      final incoming = (data[thread ? 'messages' : 'conversations'] as List);
      setState(() {
        if (thread && !older) {
          // A long pause can exceed one page: reset rather than leave a hidden gap.
          if (incoming.length == 50 &&
              rows.isNotEmpty &&
              !incoming.any((r) => rows.any((old) => old['_id'] == r['_id']))) {
            rows = [];
          }
          // Keep already loaded older pages, while merging refreshed recent messages.
          final merged = {
            for (final r in rows) r['_id']: r,
            for (final r in incoming) r['_id']: r
          };
          rows = merged.values.toList()
            ..sort(
                (a, b) => (b['_id'] as String).compareTo(a['_id'] as String));
        } else {
          rows = older ? [...rows, ...incoming] : incoming;
        }
        if (older || loading || rows.length <= 50) {
          hasMore = data['hasMore'] == true;
        }
        loading = false;
        error = null;
      });
      if (thread &&
          !older &&
          incoming.isNotEmpty &&
          foreground &&
          (ModalRoute.of(context)?.isCurrent ?? false)) {
        await request('$path/seen',
            method: 'POST', body: {'messageId': incoming.first['_id']});
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          error = e.toString();
          loading = false;
          if (e is ApiException && [401, 403, 404].contains(e.statusCode)) {
            rows = [];
          }
        });
      }
    } finally {
      busy = false;
    }
  }

  Future<void> startChat() async {
    try {
      final data = await request('/chat/contacts');
      if (!mounted) return;
      final contacts = data['contacts'] as List;
      final role = context.read<AppState>().user?['role'];
      final missingManager = role == 'employee' &&
          !contacts.any((contact) => contact['role'] == 'manager');
      final recipient = await showDialog<Map<String, dynamic>>(
        context: context,
        builder: (context) =>
            SimpleDialog(title: const Text('New conversation'), children: [
          if (missingManager)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                'No active manager is assigned to you. Ask an admin to select '
                'your Assigned manager under Live Location Settings → '
                'Employee permissions & manager assignments. '
                'You can still chat with an admin below.',
              ),
            ),
          if (contacts.isEmpty)
            const Padding(
                padding: EdgeInsets.all(24),
                child: Text('No contacts available.')),
          for (final contact in contacts)
            SimpleDialogOption(
              onPressed: () =>
                  Navigator.pop(context, Map<String, dynamic>.from(contact)),
              child: Text('${contact['name']} (${contact['role']})'),
            ),
        ]),
      );
      if (recipient == null || !mounted) return;
      final result = await request('/chat/conversations',
          method: 'POST', body: {'recipientId': recipient['id']});
      if (!mounted) return;
      await openThread(result['conversation']);
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    }
  }

  Future<void> openThread(dynamic conversation) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => ChatScreen(
              conversationId: conversation['id'],
              title: conversation['contact']['name'],
            )));
    if (mounted) refresh();
  }

  Future<void> send() async {
    final text = composer.text.trim();
    if (sending || text.isEmpty || composer.text.length > 4000) return;
    setState(() => sending = true);
    try {
      final data =
          await request('$path/messages', method: 'POST', body: {'text': text});
      if (!mounted) return;
      composer.clear();
      setState(() {
        rows = [
          data['message'],
          ...rows.where((r) => r['_id'] != data['message']['_id'])
        ];
        error = null;
      });
      await refresh();
    } catch (e) {
      if (mounted) setState(() => error = '$e Your draft is preserved.');
    } finally {
      if (mounted) setState(() => sending = false);
    }
  }

  Future<void> shareFile() async {
    if (sending) return;
    try {
      final picked = await FilePicker.pickFile();
      if (picked == null || !mounted) return;
      final bytes = await picked.readAsBytes();
      if (bytes.isEmpty) throw Exception('Could not read that file.');
      if (bytes.length > 10 * 1024 * 1024) throw Exception('Files must be 10MB or smaller.');
      final mime = _mimeType(picked.extension);
      await sendAttachment(bytes, picked.name, mime);
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    } finally {
      if (mounted) setState(() => sending = false);
    }
  }

  Future<void> sendAttachment(List<int> bytes, String name, String mime) async {
    if (sending) return;
    setState(() { sending = true; error = null; });
    try {
      final uploaded = await request('$path/files', method: 'POST', body: {
        'file': {'name': name, 'mimeType': mime, 'dataUrl': 'data:$mime;base64,${base64Encode(bytes)}'}
      });
      final data = await request('$path/messages', method: 'POST', body: {'text': '', 'attachment': uploaded['attachment']});
      if (!mounted) return;
      setState(() { rows = [data['message'], ...rows.where((r) => r['_id'] != data['message']['_id'])]; });
      await refresh();
    } finally {
      if (mounted) setState(() => sending = false);
    }
  }

  Future<void> toggleVoiceRecording() async {
    if (sending || stoppingRecording) return;
    if (recording) {
      await stopVoiceRecording();
      return;
    }
    try {
      if (!await recorder.hasPermission()) throw Exception('Microphone permission is required to record a voice note.');
      voiceBytes.clear();
      voiceStreamDone = Completer<void>();
      final stream = await recorder.startStream(
        const RecordConfig(encoder: AudioEncoder.aacLc, bitRate: 64000, sampleRate: 24000),
      );
      voiceSubscription = stream.listen(
        voiceBytes.add,
        onError: (Object e) { if (!(voiceStreamDone?.isCompleted ?? true)) voiceStreamDone!.completeError(e); },
        onDone: () { if (!(voiceStreamDone?.isCompleted ?? true)) voiceStreamDone!.complete(); },
      );
      if (!mounted) return;
      setState(() { recording = true; recordingSeconds = 0; error = null; });
      recordingTimer?.cancel();
      recordingTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted || !recording) return;
        setState(() => recordingSeconds++);
        if (recordingSeconds >= 120) stopVoiceRecording();
      });
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    }
  }

  Future<void> stopVoiceRecording() async {
    if (!recording || stoppingRecording) return;
    stoppingRecording = true;
    recordingTimer?.cancel();
    final duration = recordingSeconds;
    setState(() => recording = false);
    try {
      await recorder.stop();
      await voiceStreamDone?.future.timeout(const Duration(seconds: 3));
      final bytes = voiceBytes.takeBytes();
      if (bytes.isEmpty) throw Exception('The voice note was empty.');
      await sendAttachment(bytes, 'Voice note ($duration sec).aac', 'audio/aac');
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    } finally {
      stoppingRecording = false;
    }
  }

  String _mimeType(String? extension) {
    switch ((extension ?? '').toLowerCase()) {
      case 'pdf': return 'application/pdf';
      case 'png': return 'image/png';
      case 'jpg': case 'jpeg': return 'image/jpeg';
      case 'txt': return 'text/plain';
      case 'doc': return 'application/msword';
      case 'docx': return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
      case 'xls': return 'application/vnd.ms-excel';
      case 'xlsx': return 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
      default: return 'application/octet-stream';
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    recordingTimer?.cancel();
    voiceSubscription?.cancel();
    if (recording) recorder.cancel();
    recorder.dispose();
    WidgetsBinding.instance.removeObserver(this);
    composer.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final userId = context.watch<AppState>().user?['id'];
    return Scaffold(
      appBar: AppBar(title: Text(widget.title), actions: [
        IconButton(
            tooltip: 'Refresh',
            onPressed: () => refresh(),
            icon: const Icon(Icons.refresh)),
        if (!thread)
          IconButton(
              tooltip: 'New conversation',
              onPressed: startChat,
              icon: const Icon(Icons.add_comment_outlined)),
      ]),
      body: SafeArea(
          child: Column(children: [
        if (error != null)
          MaterialBanner(content: Text(error!), actions: [
            TextButton(onPressed: () => refresh(), child: const Text('Retry')),
          ]),
        Expanded(
            child: loading
                ? const Center(child: CircularProgressIndicator())
                : rows.isEmpty
                    ? Center(
                        child: Text(thread
                            ? 'Start the conversation.'
                            : 'No conversations yet. Tap + to start one.'))
                    : ListView.builder(
                        reverse: thread,
                        padding: const EdgeInsets.all(12),
                        itemCount: rows.length + (thread && hasMore ? 1 : 0),
                        itemBuilder: (context, index) {
                          if (index == rows.length) {
                            return TextButton(
                                onPressed: () => refresh(older: true),
                                child: const Text('Load older messages'));
                          }
                          final row = rows[index];
                          if (!thread) {
                            return ListTile(
                              leading: const Icon(Icons.chat_bubble_outline),
                              title: Text(row['contact']['name']),
                              subtitle: Text(
                                  row['lastMessage']?['text'] ??
                                      'No messages yet',
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis),
                              trailing: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Text(
                                        chatTime(
                                            row['lastMessage']?['createdAt']),
                                        style: Theme.of(context)
                                            .textTheme
                                            .labelSmall),
                                    if ((row['unread'] as num) > 0)
                                      Text('${row['unread']} unread',
                                          style: TextStyle(
                                              color: Theme.of(context)
                                                  .colorScheme
                                                  .primary,
                                              fontWeight: FontWeight.bold)),
                                  ]),
                              onTap: () => openThread(row),
                            );
                          }
                          final mine = row['sender'] == userId;
                          return Align(
                            alignment: mine
                                ? Alignment.centerRight
                                : Alignment.centerLeft,
                            child: Container(
                              constraints: const BoxConstraints(maxWidth: 560),
                              margin: const EdgeInsets.symmetric(vertical: 4),
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                  color: mine
                                      ? Theme.of(context)
                                          .colorScheme
                                          .primaryContainer
                                      : Theme.of(context)
                                          .colorScheme
                                          .surfaceContainerHighest,
                                  borderRadius: BorderRadius.circular(12)),
                              child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    if ((row['text'] ?? '').toString().isNotEmpty) SelectableText(row['text']),
                                    if (row['attachment'] is Map && (row['attachment']['mimeType']?.toString().startsWith('audio/') ?? false))
                                      VoiceNotePlayer(url: row['attachment']['url']?.toString() ?? ''),
                                    if (row['attachment'] is Map && !(row['attachment']['mimeType']?.toString().startsWith('audio/') ?? false)) ...[
                                      if ((row['text'] ?? '').toString().isNotEmpty) const SizedBox(height: 8),
                                      InkWell(
                                        onTap: () async {
                                          final uri = Uri.tryParse(row['attachment']['url']?.toString() ?? '');
                                          if (uri != null) await launchUrl(uri, mode: LaunchMode.externalApplication);
                                        },
                                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                                          const Icon(Icons.attach_file),
                                          const SizedBox(width: 6),
                                          Flexible(child: Text(row['attachment']['name']?.toString() ?? 'Shared file', overflow: TextOverflow.ellipsis)),
                                          const Icon(Icons.open_in_new, size: 16),
                                        ]),
                                      ),
                                    ],
                                    const SizedBox(height: 4),
                                    Text(chatTime(row['createdAt']),
                                        style: Theme.of(context)
                                            .textTheme
                                            .labelSmall),
                                  ]),
                            ),
                          );
                        },
                      )),
        if (thread)
          Padding(
              padding: const EdgeInsets.all(12),
              child:
                  Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(
                    child: TextField(
                  controller: composer,
                  enabled: !sending,
                  minLines: 1,
                  maxLines: 5,
                  maxLength: 4000,
                  onChanged: (_) => setState(() {}),
                  decoration: const InputDecoration(
                      labelText: 'Message', border: OutlineInputBorder()),
                )),
                IconButton(tooltip: 'Share file', onPressed: sending ? null : shareFile, icon: const Icon(Icons.attach_file)),
                IconButton(
                  tooltip: recording ? 'Stop and send voice note' : 'Record voice note',
                  onPressed: sending || stoppingRecording ? null : toggleVoiceRecording,
                  icon: Icon(recording ? Icons.stop_circle : Icons.mic, color: recording ? Colors.red : null),
                ),
                if (recording) Padding(padding: const EdgeInsets.only(top: 16), child: Text('${recordingSeconds}s')),
                IconButton(
                    tooltip: 'Send message',
                    onPressed: sending ||
                            composer.text.trim().isEmpty ||
                            composer.text.length > 4000
                        ? null
                        : send,
                    icon: sending
                        ? const SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.send)),
              ])),
      ])),
    );
  }
}

class VoiceNotePlayer extends StatefulWidget {
  final String url;
  const VoiceNotePlayer({super.key, required this.url});

  @override
  State<VoiceNotePlayer> createState() => _VoiceNotePlayerState();
}

class _VoiceNotePlayerState extends State<VoiceNotePlayer> {
  final AudioPlayer player = AudioPlayer();
  StreamSubscription<PlayerState>? stateSubscription;
  bool playing = false;

  @override
  void initState() {
    super.initState();
    stateSubscription = player.onPlayerStateChanged.listen((state) {
      if (mounted) setState(() => playing = state == PlayerState.playing);
    });
  }

  Future<void> toggle() async {
    if (playing) {
      await player.pause();
    } else {
      await player.play(UrlSource(widget.url));
    }
  }

  @override
  void dispose() {
    stateSubscription?.cancel();
    player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Row(mainAxisSize: MainAxisSize.min, children: [
        IconButton(
          tooltip: playing ? 'Pause voice note' : 'Play voice note',
          onPressed: toggle,
          icon: Icon(playing ? Icons.pause_circle_filled : Icons.play_circle_fill),
        ),
        const Text('Voice note'),
      ]);
}
