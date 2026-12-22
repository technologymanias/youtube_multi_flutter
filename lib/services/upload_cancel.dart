/// Thrown when an upload is asked to abandon the file it is sending — a
/// paused queue, above all, since "pause" has to stop the bytes already
/// moving, not just keep new jobs from starting.
///
/// This is *not* a failure: the engine catches it and puts the job back to
/// `pending`, so resuming restarts it. Nothing marks a job failed for it.
///
/// Both senders poll a `shouldAbort` callback between pieces and throw this
/// at the next piece boundary — never mid-request, so the peer never sees a
/// half-written part.
class UploadCancelled implements Exception {
  const UploadCancelled();

  @override
  String toString() => 'Upload cancelled';
}
