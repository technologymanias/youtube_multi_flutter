import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../services/photos_sync_controller.dart';
import '../services/photos_sync_store.dart';

/// The **iCloud Shared Albums Sync** section of the existing Status (Sync)
/// page.
///
/// Every surface here is built from the pieces the page already uses — the
/// `grey[900]` card at radius 12, the `grey[850]` tile at radius 8, the
/// 13px/w600 `grey[300]` section title, the 11px `grey[600]` help line, the
/// green accent and the same `LinearProgressIndicator` treatment as the
/// YouTube and Telegram rows above it. Nothing about the rest of the page
/// changes, and the queue's own Active / Waiting / Failed sections below keep
/// showing these jobs — this card only *reports*, it never renders a second
/// copy of the queue.
class PhotosSyncCard extends StatefulWidget {
  const PhotosSyncCard({super.key, required this.controller});

  final PhotosSyncController controller;

  @override
  State<PhotosSyncCard> createState() => _PhotosSyncCardState();
}

class _PhotosSyncCardState extends State<PhotosSyncCard> {
  late final PhotosSyncController _c;
  bool _busy = false;
  bool _expandedUnclassified = false;

  static final DateFormat _time = DateFormat('dd MMM yyyy, HH:mm');

  @override
  void initState() {
    super.initState();
    _c = widget.controller;
    _c.addListener(_onChanged);
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _c.removeListener(_onChanged);
    super.dispose();
  }

  Future<void> _guard(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final counts = _c.counts;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _mainCard(counts),
        const SizedBox(height: 10),
        _progressCard(counts),
        const SizedBox(height: 10),
        _batchCard(),
        const SizedBox(height: 10),
        _destinationsCard(),
        const SizedBox(height: 10),
        _queueNote(),
        const SizedBox(height: 10),
        _failuresCard(),
        const SizedBox(height: 10),
        _historyCard(),
        const SizedBox(height: 10),
        _unclassifiedCard(),
      ],
    );
  }

  // ---------------------------------------------------------------- A. main

  Widget _mainCard(PhotosSyncCounts counts) {
    final s = _c.settings;
    final status = _c.isRunning
        ? (_c.phase == 'scanning' ? 'Scanning library…' : 'Running')
        : _c.isPaused
        ? 'Paused'
        : 'Idle';

    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.cloud_sync, color: Colors.green, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'iCloud Shared Albums Sync',
                  style: TextStyle(
                    color: Colors.grey[300],
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: 3,
                ),
                decoration: BoxDecoration(
                  color: _c.isRunning
                      ? Colors.green.withValues(alpha: 0.15)
                      : _c.isPaused
                      ? Colors.amber.withValues(alpha: 0.15)
                      : Colors.grey[800],
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  status.toUpperCase(),
                  style: TextStyle(
                    color: _c.isRunning
                        ? Colors.green
                        : _c.isPaused
                        ? Colors.amber
                        : Colors.grey[400],
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.4,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          _albumLine('iPhone Shared Album', s.iphoneAlbumName, s.hasIphoneAlbum),
          _albumLine('Others Shared Album', s.othersAlbumName, s.hasOthersAlbum),
          const SizedBox(height: 8),
          Row(
            children: [
              _pill('Batch', '${s.batchSize}'),
              const SizedBox(width: 8),
              _pill('Oldest first', s.sortOldestFirst ? 'On' : 'Off'),
              const SizedBox(width: 8),
              _pill(
                'Auto',
                s.autoContinue ? 'On' : 'Off',
              ),
            ],
          ),
          if (_c.lastError.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(
              _c.lastError,
              style: TextStyle(color: Colors.red[300], fontSize: 11),
            ),
          ],
          if (_c.notice.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(
              _c.notice,
              style: TextStyle(color: Colors.green[300], fontSize: 11),
            ),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _actionButton(
                label: 'Start Sync',
                icon: Icons.play_arrow,
                enabled: _c.isIdle && !_busy && s.destinationsReady,
                primary: true,
                onTap: () => _guard(() async {
                  final ok = await _c.start();
                  if (!ok && mounted && _c.lastError.isNotEmpty) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text(_c.lastError)),
                    );
                  }
                }),
              ),
              _actionButton(
                label: 'Pause',
                icon: Icons.pause,
                enabled: _c.isRunning && !_busy,
                onTap: () => _guard(() async => _c.pause()),
              ),
              _actionButton(
                label: 'Resume',
                icon: Icons.play_circle,
                enabled: _c.isPaused && !_busy,
                onTap: () => _guard(() async => _c.resume()),
              ),
              _actionButton(
                label: 'Stop',
                icon: Icons.stop,
                enabled: (_c.isRunning || _c.isPaused) && !_busy,
                onTap: () => _confirmStop(),
              ),
              _actionButton(
                label: 'Retry Failed',
                icon: Icons.replay,
                enabled: counts.failed > 0 && !_busy,
                onTap: () => _guard(() async => _c.retryFailed()),
              ),
            ],
          ),
          if (!s.destinationsReady) ...[
            const SizedBox(height: 8),
            Text(
              'Pick both shared albums in Photos Sync Settings to enable Start.',
              style: TextStyle(color: Colors.amber, fontSize: 11),
            ),
          ],
        ],
      ),
    );
  }

  Widget _albumLine(String label, String value, bool configured) => Padding(
    padding: const EdgeInsets.only(bottom: 4),
    child: Row(
      children: [
        Icon(
          configured ? Icons.check_circle : Icons.radio_button_unchecked,
          size: 13,
          color: configured ? Colors.green : Colors.grey[600],
        ),
        const SizedBox(width: 6),
        Text(
          '$label: ',
          style: TextStyle(color: Colors.grey[500], fontSize: 12),
        ),
        Expanded(
          child: Text(
            configured && value.isNotEmpty
                ? value
                : 'Not configured — open Photos Sync Settings',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: configured ? Colors.grey[300] : Colors.amber,
              fontSize: 12,
            ),
          ),
        ),
      ],
    ),
  );

  Widget _pill(String label, String value) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
    decoration: BoxDecoration(
      color: Colors.grey[850],
      borderRadius: BorderRadius.circular(8),
    ),
    child: Text(
      '$label: $value',
      style: TextStyle(color: Colors.grey[400], fontSize: 11),
    ),
  );

  Widget _actionButton({
    required String label,
    required IconData icon,
    required bool enabled,
    required VoidCallback onTap,
    bool primary = false,
  }) {
    final color = primary ? Colors.green : Colors.blueGrey;
    return Opacity(
      opacity: enabled ? 1 : 0.4,
      child: ElevatedButton.icon(
        onPressed: enabled ? onTap : null,
        style: ElevatedButton.styleFrom(
          backgroundColor: primary ? Colors.green : Colors.grey[850],
          foregroundColor: primary ? Colors.black : Colors.grey[200],
          side: BorderSide(color: color),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          textStyle: const TextStyle(fontSize: 12),
        ),
        icon: Icon(icon, size: 15),
        label: Text(label),
      ),
    );
  }

  Future<void> _confirmStop() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.grey[900],
        title: const Text(
          'Stop Photos Sync?',
          style: TextStyle(color: Colors.white),
        ),
        content: Text(
          'No new batches will be queued. Everything already uploaded stays '
          'uploaded, and the progress so far is kept so a later Start '
          'continues where this stopped.',
          style: TextStyle(color: Colors.grey[400], fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Stop', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    if (confirmed == true) _c.stop();
  }

  // ------------------------------------------------------------- B. progress

  Widget _progressCard(PhotosSyncCounts counts) {
    final total = counts.totalEligible;
    final done = counts.uploaded;
    final value = total > 0 ? (done / total).clamp(0.0, 1.0) : null;

    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Overall Progress',
                  style: TextStyle(
                    color: Colors.grey[300],
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Text(
                total > 0 ? '$done / $total' : '—',
                style: TextStyle(color: Colors.grey[400], fontSize: 12),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: value,
              minHeight: 6,
              backgroundColor: Colors.grey[800],
              color: Colors.green,
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 12,
            runSpacing: 6,
            children: [
              _stat('Eligible', total, Colors.grey[400]!),
              _stat('Uploaded', counts.uploaded, Colors.green),
              _stat('Remaining', counts.remaining, Colors.blue[200]!),
              _stat('Failed', counts.failed, Colors.red[300]!),
              _stat('Skipped', counts.skipped, Colors.grey[500]!),
              _stat(
                'Unclassified',
                counts.unclassified,
                Colors.amber,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _stat(String label, int value, Color color) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(
        '$value',
        style: TextStyle(color: color, fontSize: 13, fontWeight: FontWeight.w600),
      ),
      const SizedBox(width: 4),
      Text(label, style: TextStyle(color: Colors.grey[500], fontSize: 11)),
    ],
  );

  // ---------------------------------------------------------- C. current batch

  Widget _batchCard() {
    final b = _c.currentBatch;
    if (b.batchNumber == 0 || b.size == 0) {
      return _card(
        child: Row(
          children: [
            Text(
              'Current Batch',
              style: TextStyle(
                color: Colors.grey[300],
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              'No batch yet',
              style: TextStyle(color: Colors.grey[600], fontSize: 12),
            ),
          ],
        ),
      );
    }
    final value = b.size > 0 ? (b.done / b.size).clamp(0.0, 1.0) : null;
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Batch ${b.batchNumber}',
                  style: TextStyle(
                    color: Colors.grey[300],
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Text(
                b.status,
                style: TextStyle(color: Colors.green[300], fontSize: 12),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: value,
              minHeight: 5,
              backgroundColor: Colors.grey[800],
              color: b.failed > 0 ? Colors.amber : Colors.green,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 12,
            runSpacing: 6,
            children: [
              _stat('Size', b.size, Colors.grey[400]!),
              _stat('Completed', b.completed, Colors.green),
              _stat('Remaining', b.remaining, Colors.blue[200]!),
              _stat('Failed', b.failed, Colors.red[300]!),
              _stat('In flight', b.active, Colors.blue),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'Destination: ${b.destination.isEmpty ? '—' : b.destination}  ·  '
            'Next batch is queued automatically once this one reaches a '
            'terminal state.',
            style: TextStyle(color: Colors.grey[600], fontSize: 11),
          ),
        ],
      ),
    );
  }

  // ----------------------------------------------------------- D. destinations

  Widget _destinationsCard() {
    final iphone = _c.statsFor(true);
    final others = _c.statsFor(false);
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Destination Statistics',
            style: TextStyle(
              color: Colors.grey[300],
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 10),
          _destinationRow('iPhone Shared Album', iphone),
          const SizedBox(height: 8),
          _destinationRow('Others Shared Album', others),
        ],
      ),
    );
  }

  Widget _destinationRow(String title, PhotosDestinationStats s) => Container(
    padding: const EdgeInsets.all(10),
    decoration: BoxDecoration(
      color: Colors.grey[850],
      borderRadius: BorderRadius.circular(8),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Icon(Icons.photo_library, size: 14, color: Colors.green),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '$title${s.albumName.isEmpty ? '' : ' · ${s.albumName}'}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: Colors.grey[300], fontSize: 12),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 12,
          runSpacing: 4,
          children: [
            _stat('Identified', s.identified, Colors.grey[400]!),
            _stat('Uploaded', s.uploaded, Colors.green),
            _stat('Pending', s.pending, Colors.blue[200]!),
            _stat('Failed', s.failed, Colors.red[300]!),
          ],
        ),
      ],
    ),
  );

  /// Pointing at the queue's own sections instead of duplicating them: the
  /// jobs are already rendered by `_buildJobTile` below with retry, remove
  /// and progress intact.
  Widget _queueNote() => Container(
    padding: const EdgeInsets.all(10),
    decoration: BoxDecoration(
      color: Colors.grey[900],
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: Colors.grey[800]!),
    ),
    child: Text(
      'Photos jobs run through the same queue as everything else — they '
      'appear in Active, Waiting and Failed below, with the same retry, '
      'pause and concurrency rules.',
      style: TextStyle(color: Colors.grey[600], fontSize: 11, height: 1.4),
    ),
  );

  // --------------------------------------------------------------- failures

  Widget _failuresCard() {
    final failures = _c.failures;
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Failed Items (${failures.length})',
                  style: TextStyle(
                    color: Colors.red[400],
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (failures.isNotEmpty)
                Text(
                  'Retry all',
                  style: TextStyle(color: Colors.green[300], fontSize: 12),
                ),
            ],
          ),
          const SizedBox(height: 8),
          if (failures.isEmpty)
            Text(
              'Nothing failed.',
              style: TextStyle(color: Colors.grey[600], fontSize: 11),
            )
          else
            for (final f in failures.take(20)) _failureTile(f),
          if (failures.length > 20)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '…and ${failures.length - 20} more in Failed below.',
                style: TextStyle(color: Colors.grey[600], fontSize: 11),
              ),
            ),
        ],
      ),
    );
  }

  Widget _failureTile(PhotosFailure f) => Container(
    margin: const EdgeInsets.only(bottom: 6),
    padding: const EdgeInsets.all(10),
    decoration: BoxDecoration(
      color: Colors.grey[850],
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: Colors.red.withValues(alpha: 0.25)),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              f.destination.isEmpty ? Icons.help_outline : Icons.photo,
              size: 14,
              color: Colors.red[300],
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                f.fileName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: Colors.grey[200], fontSize: 12),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          [
            if (f.createdAt != null) _time.format(f.createdAt!),
            if (f.cameraModel.isNotEmpty) f.cameraModel,
            if (f.destination.isNotEmpty) '→ ${f.destination}',
          ].join('  ·  '),
          style: TextStyle(color: Colors.grey[500], fontSize: 11),
        ),
        const SizedBox(height: 4),
        Text(
          f.error,
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: Colors.red[300], fontSize: 11),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            _tinyButton('Retry', () => _guard(() async {
              await _c.retryOne(f.jobId);
            })),
            const SizedBox(width: 8),
            _tinyButton('Skip', () => _guard(() async {
              await _c.skipOne(f.jobId);
            })),
          ],
        ),
      ],
    ),
  );

  Widget _tinyButton(String label, VoidCallback onTap) => GestureDetector(
    onTap: onTap,
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.grey[800],
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: TextStyle(color: Colors.grey[300], fontSize: 11),
      ),
    ),
  );

  // --------------------------------------------------------------- history

  Widget _historyCard() {
    final history = _c.store.history;
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Sync History',
            style: TextStyle(
              color: Colors.grey[300],
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          if (history.isEmpty)
            Text(
              'No finished run yet.',
              style: TextStyle(color: Colors.grey[600], fontSize: 11),
            )
          else
            for (final h in history.take(5)) _historyRow(h),
          if (history.length > 5)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '…and ${history.length - 5} earlier runs kept on disk.',
                style: TextStyle(color: Colors.grey[600], fontSize: 11),
              ),
            ),
        ],
      ),
    );
  }

  Widget _historyRow(PhotosSessionSummary h) => Container(
    margin: const EdgeInsets.only(bottom: 6),
    padding: const EdgeInsets.all(10),
    decoration: BoxDecoration(
      color: Colors.grey[850],
      borderRadius: BorderRadius.circular(8),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${_time.format(h.startedAt)} → ${_time.format(h.endedAt)}',
          style: TextStyle(color: Colors.grey[300], fontSize: 11),
        ),
        const SizedBox(height: 4),
        Wrap(
          spacing: 12,
          runSpacing: 4,
          children: [
            _stat('Processed', h.processed, Colors.grey[400]!),
            _stat('Success', h.succeeded, Colors.green),
            _stat('Failure', h.failed, Colors.red[300]!),
            _stat('Batches', h.batches, Colors.blue[200]!),
            _stat('Batch size', h.batchSize, Colors.grey[500]!),
          ],
        ),
      ],
    ),
  );

  // ----------------------------------------------------------- unclassified

  Widget _unclassifiedCard() {
    final items = _c.store.unclassified;
    final shown = _expandedUnclassified ? items.take(50) : items.take(10);
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.help_outline, size: 16, color: Colors.amber),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Unclassified (${items.length})',
                  style: TextStyle(
                    color: Colors.amber,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (items.length > 10)
                GestureDetector(
                  onTap: () =>
                      setState(() => _expandedUnclassified = !_expandedUnclassified),
                  child: Text(
                    _expandedUnclassified ? 'Show less' : 'Show all',
                    style: TextStyle(
                      color: Colors.grey[400],
                      fontSize: 12,
                      decoration: TextDecoration.underline,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'These have no camera model in their metadata, so nothing was '
            'sent anywhere. Assign one yourself — they are never routed '
            'automatically.',
            style: TextStyle(color: Colors.grey[600], fontSize: 11, height: 1.4),
          ),
          const SizedBox(height: 8),
          if (items.isEmpty)
            Text(
              'Nothing waiting for a decision.',
              style: TextStyle(color: Colors.grey[600], fontSize: 11),
            )
          else
            for (final item in shown) _unclassifiedTile(item),
        ],
      ),
    );
  }

  Widget _unclassifiedTile(UnclassifiedItem item) => Container(
    margin: const EdgeInsets.only(bottom: 6),
    padding: const EdgeInsets.all(10),
    decoration: BoxDecoration(
      color: Colors.grey[850],
      borderRadius: BorderRadius.circular(8),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              item.isVideo ? Icons.videocam : Icons.image,
              size: 14,
              color: Colors.grey[500],
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                item.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: Colors.grey[200], fontSize: 12),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          '${item.isVideo ? 'Video' : 'Photo'}  ·  '
          '${item.createdAt.year == 0 ? 'Date unknown' : _time.format(item.createdAt)}'
          '${item.reason == 'no_camera_model' ? '' : '  ·  ${item.reason}'}',
          style: TextStyle(color: Colors.grey[500], fontSize: 11),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            _assignButton('iPhone', () => _assign(item, 'iphone')),
            const SizedBox(width: 8),
            _assignButton('Others', () => _assign(item, 'others')),
          ],
        ),
      ],
    ),
  );

  Widget _assignButton(String label, VoidCallback onTap) => GestureDetector(
    onTap: onTap,
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: Colors.grey[800],
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: Colors.green.withValues(alpha: 0.4)),
      ),
      child: Text(
        'Assign $label',
        style: TextStyle(color: Colors.green[300], fontSize: 11),
      ),
    ),
  );

  void _assign(UnclassifiedItem item, String destination) {
    _c.store.setClassification(item.id, destination);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '${item.title} → $destination. It will be picked up in the next '
          'batch.',
        ),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  // ------------------------------------------------------------------ shell

  Widget _card({required Widget child}) => Container(
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: Colors.grey[900],
      borderRadius: BorderRadius.circular(12),
    ),
    child: child,
  );
}
