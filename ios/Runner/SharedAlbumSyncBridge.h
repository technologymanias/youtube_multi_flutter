#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// PhotoKit change attempts with the Objective-C exception caught.
///
/// `PHAssetCollectionChangeRequest` refuses a collection it cannot edit, and
/// that refusal can arrive in **two** shapes: a nil request, or an
/// `NSException`. Swift cannot catch `NSException` — one escaping here would
/// take the whole app down in the middle of an upload — so the change runs in
/// this translation unit, inside `@try`, and hands back a payload instead.
///
/// It also exists because `PHCollection.canPerform(.addContent)` has been
/// observed answering `false` for a shared album. That flag is a *hint*, not
/// a verdict: gating on it would disable the feature on a false negative, so
/// the real answer is obtained by attempting and catching whatever PhotoKit
/// does about it.
///
/// @param assetId localIdentifier of the photo. Ignored when `dryRun` is YES.
/// @param albumId localIdentifier of the destination shared album.
/// @param dryRun  YES creates the change request and commits nothing at all.
///                That answers "is this album editable?" without touching it,
///                which is what the probe needs to tell a false-negative
///                capability check from a genuine refusal.
/// @return `@{ok, code, error}`; `code` is one of `editable`, `accepted`,
///         `album_not_found`, `asset_not_found`, `bad_arguments`,
///         `change_request_unavailable`, `change_failed`, `change_exception`.
NSDictionary<NSString *, id> *SharedAlbumTryAdd(NSString * _Nullable assetId,
                                                NSString * _Nullable albumId,
                                                BOOL dryRun);

/// **Diagnostic matrix** — isolated change attempts whose individual results
/// name the boundary the production post hit with `PHPhotosErrorChangeNotSupported`
/// (3300, "not supported as configured").
///
/// Steps, each in its own `performChangesAndWait` (so one failure cannot
/// poison the next) and each inside `@try`:
///
///  * `control_add` — same `addAssets` call into a **regular** album, then
///    verify, then remove. Proves the plumbing works from this app at all;
///    if this fails, the shared-album result means nothing.
///  * `shared_existing` — the production path with a **non-PNG** asset
///    (camera photos are HEIC/JPEG; the earlier failure used a screenshot).
///  * `shared_fetch_result` — the header's recommended variant
///    `changeRequestForAssetCollection:assets:` with the album's own fetch
///    result, which tracks positions across external edits.
///  * `shared_same_block` — a tiny asset **created in the same change
///    block** and added via its placeholder: the pattern Apple's own
///    "save into album" flow uses, isolating "existing asset" as the cause.
///  * `shared_cleanup` — deletes anything the matrix created, so the probe
///    leaves the library and albums as it found them.
///
/// @param sharedAlbumId destination under test.
/// @return array of `@{name, ok, code, error}` — every step always reports,
///         even when it throws.
NSArray<NSDictionary<NSString *, id> *> *SharedAlbumProbeMatrix(
    NSString * _Nullable sharedAlbumId);

NS_ASSUME_NONNULL_END
