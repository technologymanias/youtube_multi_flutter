#import "SharedAlbumSyncBridge.h"

#import <Photos/Photos.h>
#import <UIKit/UIKit.h>

static NSDictionary<NSString *, id> *Payload(BOOL ok, NSString *code,
                                             NSString *error) {
  return @{@"ok" : @(ok), @"code" : code, @"error" : error ?: @""};
}

NSDictionary<NSString *, id> *SharedAlbumTryAdd(NSString * _Nullable assetId,
                                                NSString * _Nullable albumId,
                                                BOOL dryRun) {
  @try {
    if (albumId.length == 0) {
      return Payload(NO, @"bad_arguments", @"albumId is required");
    }
    PHAssetCollection *album = [PHAssetCollection
        fetchAssetCollectionsWithLocalIdentifiers:@[ albumId ]
                                          options:nil]
                          .firstObject;
    if (album == nil) {
      return Payload(NO, @"album_not_found",
                     @"The destination shared album no longer exists");
    }

    PHAsset *asset = nil;
    if (!dryRun) {
      if (assetId.length == 0) {
        return Payload(NO, @"bad_arguments", @"assetId is required");
      }
      asset = [PHAsset fetchAssetsWithLocalIdentifiers:@[ assetId ]
                                               options:nil]
                  .firstObject;
      if (asset == nil) {
        return Payload(NO, @"asset_not_found",
                       @"The photo is no longer in the library");
      }
    }

    __block BOOL created = NO;
    __block NSError *changeError = nil;

    // `performChangesAndWait` runs the block synchronously on this thread, so
    // an exception raised while building the request is caught by the @try
    // around it. Nothing is committed until the block returns.
    [[PHPhotoLibrary sharedPhotoLibrary]
        performChangesAndWait:^{
          PHAssetCollectionChangeRequest *request =
              [PHAssetCollectionChangeRequest
                  changeRequestForAssetCollection:album];
          if (request == nil) {
            return;
          }
          created = YES;
          if (asset != nil) {
            [request addAssets:@[ asset ]];
          }
        }
                          error:&changeError];

    if (changeError != nil) {
      // The bare localizedDescription of a PhotoKit failure often reads only
      // "The operation couldn't be completed. (PHPhotosErrorDomain error N.)",
      // which says nothing actionable — the domain and code are kept so the
      // probe and the queue can report *which* refusal this was.
      NSString *detail = [NSString
          stringWithFormat:@"[%@ %ld] %@", changeError.domain,
                           (long)changeError.code,
                           changeError.localizedDescription ?:
                               @"Photos rejected the change"];
      return Payload(NO, @"change_failed", detail);
    }
    if (!created) {
      return Payload(NO, @"change_request_unavailable",
                     @"PhotoKit returned no change request for this shared "
                     @"album");
    }
    return Payload(YES, dryRun ? @"editable" : @"accepted", @"");
  } @catch (NSException *exception) {
    // A refusal expressed as an exception is a *reported failure*, never a
    // crash: the queue can show it, and the probe can print the reason.
    return Payload(
        NO, @"change_exception",
        [NSString stringWithFormat:@"[%@] %@", exception.name,
                                   exception.reason ?: @""]);
  }
}

#pragma mark - Diagnostic matrix

static NSDictionary<NSString *, id> *Step(NSString *name, BOOL ok,
                                          NSString *code, NSString *error) {
  return @{
    @"name" : name,
    @"ok" : @(ok),
    @"code" : code ?: @"",
    @"error" : error ?: @""
  };
}

/// Runs one isolated change block: `@try` around it (Swift cannot catch
/// `NSException`, this translation unit can), error carries domain+code.
static NSDictionary<NSString *, id> *RunChange(
    NSString *name, void (^changeBlock)(void)) {
  @try {
    __block NSError *changeError = nil;
    [[PHPhotoLibrary sharedPhotoLibrary]
        performChangesAndWait:changeBlock
                        error:&changeError];
    if (changeError != nil) {
      return Step(name, NO, @"change_failed",
                  [NSString stringWithFormat:@"[%@ %ld] %@", changeError.domain,
                                             (long)changeError.code,
                                             changeError.localizedDescription ?:
                                                 @"rejected"]);
    }
    return Step(name, YES, @"ok", @"");
  } @catch (NSException *exception) {
    return Step(name, NO, @"change_exception",
                [NSString stringWithFormat:@"[%@] %@", exception.name,
                                           exception.reason ?: @""]);
  }
}

/// Whether [albumId] currently contains [assetId] — the only thing that
/// counts as success anywhere in this file.
static BOOL AlbumContains(NSString *albumId, NSString *assetId) {
  PHAssetCollection *album = [PHAssetCollection
      fetchAssetCollectionsWithLocalIdentifiers:@[ albumId ]
                                        options:nil]
                        .firstObject;
  if (album == nil) return NO;
  __block BOOL found = NO;
  [[PHAsset fetchAssetsInAssetCollection:album options:nil]
      enumerateObjectsUsingBlock:^(PHAsset *asset, NSUInteger idx, BOOL *stop) {
        if ([asset.localIdentifier isEqualToString:assetId]) {
          found = YES;
          *stop = YES;
        }
      }];
  return found;
}

/// Newest asset whose file is **not** a PNG: camera photos are HEIC/JPEG and
/// `Photos.app` converts on share, but `addAssets` may receive the asset
/// exactly as stored — the earlier failure posted a `.PNG` screenshot, so the
/// format has to be isolated as its own variable.
static PHAsset *PickAsset(NSString *suffix, NSUInteger scanLimit) {
  PHFetchOptions *options = [PHFetchOptions new];
  options.sortDescriptors =
      @[ [NSSortDescriptor sortDescriptorWithKey:@"creationDate"
                                        ascending:NO] ];
  options.fetchLimit = scanLimit;
  __block PHAsset *match = nil;
  [[PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeImage options:options]
      enumerateObjectsUsingBlock:^(PHAsset *asset, NSUInteger idx, BOOL *stop) {
        NSArray<PHAssetResource *> *resources =
            [PHAssetResource assetResourcesForAsset:asset];
        NSString *filename =
            resources.firstObject.originalFilename.lowercaseString ?: @"";
        if ([filename hasSuffix:suffix]) {
          match = asset;
          *stop = YES;
        }
      }];
  return match;
}

NSArray<NSDictionary<NSString *, id> *> *SharedAlbumProbeMatrix(
    NSString * _Nullable sharedAlbumId) {
  NSMutableArray<NSDictionary<NSString *, id> *> *steps = [NSMutableArray array];
  if (sharedAlbumId.length == 0) {
    [steps addObject:Step(@"setup", NO, @"bad_arguments",
                          @"sharedAlbumId is required")];
    return steps;
  }
  PHAssetCollection *shared = [PHAssetCollection
      fetchAssetCollectionsWithLocalIdentifiers:@[ sharedAlbumId ]
                                        options:nil]
                        .firstObject;
  if (shared == nil) {
    [steps addObject:Step(@"setup", NO, @"album_not_found",
                          @"destination shared album does not resolve")];
    return steps;
  }

  PHAsset *pngAsset = PickAsset(@".png", 300);
  PHAsset *regularAsset = nil;
  for (NSString *suffix in @[ @".heic", @".jpg", @".jpeg" ]) {
    regularAsset = PickAsset(suffix, 300);
    if (regularAsset != nil) break;
  }
  [steps addObject:Step(
                      @"setup", YES, @"ok",
                      [NSString stringWithFormat:
                          @"shared=“%@” png=%@ nonPng=%@",
                          shared.localizedTitle ?: @"?",
                          pngAsset.localIdentifier ?: @"none",
                          regularAsset.localIdentifier ?: @"none"])];

  // ---- control: identical addAssets into a REGULAR album ---------------
  // Answers "can this app add assets to *any* album?". If this fails, the
  // shared-album results below say nothing about shared albums specifically.
  NSString *controlAlbumId = nil;
  BOOL controlAlbumCreated = NO;
  PHFetchResult<PHAssetCollection *> *regulars = [PHAssetCollection
      fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum
                            subtype:PHAssetCollectionSubtypeAlbumRegular
                            options:nil];
  if (regulars.firstObject != nil) {
    controlAlbumId = regulars.firstObject.localIdentifier;
  } else {
    __block NSString *createdId = nil;
    [steps addObject:RunChange(@"control_create_album", ^{
      PHAssetCollectionChangeRequest *create =
          [PHAssetCollectionChangeRequest
              creationRequestForAssetCollectionWithTitle:@"ZZ Probe Temp"];
      createdId = create.placeholderForCreatedAssetCollection.localIdentifier;
    })];
    controlAlbumId = createdId;
    controlAlbumCreated = (createdId != nil);
  }

  if (controlAlbumId != nil && regularAsset != nil) {
    NSDictionary<NSString *, id> *add = RunChange(@"control_add", ^{
      PHAssetCollectionChangeRequest *request =
          [PHAssetCollectionChangeRequest
              changeRequestForAssetCollection:[PHAssetCollection
                  fetchAssetCollectionsWithLocalIdentifiers:@[ controlAlbumId ]
                                                    options:nil]
                              .firstObject];
      [request addAssets:@[ regularAsset ]];
    });
    [steps addObject:add];
    if ([add[@"ok"] boolValue]) {
      BOOL landed = AlbumContains(controlAlbumId, regularAsset.localIdentifier);
      [steps addObject:Step(@"control_verify", landed, landed ? @"ok" : @"not_verified",
                            landed ? @"asset is in the regular album"
                                   : @"change accepted but asset not found")];
      if (landed) {
        [steps addObject:RunChange(@"control_remove", ^{
          PHAssetCollectionChangeRequest *request =
              [PHAssetCollectionChangeRequest
                  changeRequestForAssetCollection:[PHAssetCollection
                      fetchAssetCollectionsWithLocalIdentifiers:@[
                        controlAlbumId
                      ]
                                                        options:nil]
                                  .firstObject];
          [request removeAssets:@[ regularAsset ]];
        })];
      }
    }
  } else {
    [steps addObject:Step(@"control_add", NO, @"no_fixture",
                          controlAlbumId == nil
                              ? @"no regular album and could not create one"
                              : @"no non-PNG image to use as a fixture")];
  }

  // ---- the shared album, one variable at a time ------------------------
  if (pngAsset != nil) {
    // Reproduces the exact original failure with the original variable.
    NSDictionary<NSString *, id> *png = RunChange(@"shared_png", ^{
      PHAssetCollectionChangeRequest *request =
          [PHAssetCollectionChangeRequest
              changeRequestForAssetCollection:shared];
      [request addAssets:@[ pngAsset ]];
    });
    [steps addObject:png];
    if ([png[@"ok"] boolValue]) {
      [steps addObject:Step(@"shared_png_verify",
                            AlbumContains(sharedAlbumId, pngAsset.localIdentifier),
                            @"ok", @"")];
      [steps addObject:RunChange(@"shared_png_undo", ^{
        PHAssetCollectionChangeRequest *request =
            [PHAssetCollectionChangeRequest
                changeRequestForAssetCollection:shared];
        [request removeAssets:@[ pngAsset ]];
      })];
    }
  }

  if (regularAsset != nil) {
    NSDictionary<NSString *, id> *existing = RunChange(@"shared_existing", ^{
      PHAssetCollectionChangeRequest *request =
          [PHAssetCollectionChangeRequest
              changeRequestForAssetCollection:shared];
      [request addAssets:@[ regularAsset ]];
    });
    [steps addObject:existing];
    if ([existing[@"ok"] boolValue]) {
      BOOL landed =
          AlbumContains(sharedAlbumId, regularAsset.localIdentifier);
      [steps addObject:Step(@"shared_existing_verify", landed,
                            landed ? @"ok" : @"not_verified",
                            landed ? @"POSTED — non-PNG asset is in the "
                                      @"shared album"
                                   : @"accepted but not visible")];
      if (landed) {
        [steps addObject:RunChange(@"shared_existing_undo", ^{
          PHAssetCollectionChangeRequest *request =
              [PHAssetCollectionChangeRequest
                  changeRequestForAssetCollection:shared];
          [request removeAssets:@[ regularAsset ]];
        })];
      }
    }

    // Header-recommended variant: pass the album's own fetch result so
    // positions survive external edits between fetch and commit.
    NSDictionary<NSString *, id> *fetchVariant =
        RunChange(@"shared_fetch_result", ^{
          PHAssetCollectionChangeRequest *request =
              [PHAssetCollectionChangeRequest
                  changeRequestForAssetCollection:shared
                                           assets:[PHAsset
                                                       fetchAssetsInAssetCollection:
                                                           shared
                                                                       options:nil]];
          [request addAssets:@[ regularAsset ]];
        });
    [steps addObject:fetchVariant];
    if ([fetchVariant[@"ok"] boolValue]) {
      BOOL landed =
          AlbumContains(sharedAlbumId, regularAsset.localIdentifier);
      [steps addObject:Step(@"shared_fetch_result_verify", landed,
                            landed ? @"ok" : @"not_verified", @"")];
      if (landed) {
        [steps addObject:RunChange(@"shared_fetch_result_undo", ^{
          PHAssetCollectionChangeRequest *request =
              [PHAssetCollectionChangeRequest
                  changeRequestForAssetCollection:shared];
          [request removeAssets:@[ regularAsset ]];
        })];
      }
    }
  }

  // ---- asset created in the SAME block (Photos.app's own pattern) ------
  // Isolates "existing library asset" as the variable: if this posts while
  // `shared_existing` fails, the boundary is adding *pre-existing* assets.
  NSString *tempImagePath = [NSTemporaryDirectory()
      stringByAppendingPathComponent:@"probe_matrix_tiny.jpg"];
  BOOL wroteFixture = NO;
  @try {
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
        initWithSize:CGSizeMake(64, 64)];
    UIImage *image = [renderer imageWithActions:
                                     ^(UIGraphicsImageRendererContext *ctx) {
                                       [[UIColor redColor] setFill];
                                       [ctx fillRect:CGRectMake(0, 0, 64, 64)];
                                     }];
    NSData *jpeg = UIImageJPEGRepresentation(image, 0.9);
    wroteFixture = [jpeg writeToFile:tempImagePath atomically:YES];
  } @catch (NSException *exception) {
    [steps addObject:Step(@"shared_same_block", NO, @"fixture_failed",
                          exception.reason ?: @"")];
  }

  if (wroteFixture) {
    __block NSString *newAssetId = nil;
    NSDictionary<NSString *, id> *sameBlock = RunChange(@"shared_same_block", ^{
      PHAssetCreationRequest *create =
          [PHAssetCreationRequest creationRequestForAssetFromImageAtFileURL:
                                    [NSURL fileURLWithPath:tempImagePath]];
      PHAssetCollectionChangeRequest *request =
          [PHAssetCollectionChangeRequest
              changeRequestForAssetCollection:shared];
      [request addAssets:@[ create.placeholderForCreatedAsset ]];
      newAssetId = create.placeholderForCreatedAsset.localIdentifier;
    });
    [steps addObject:sameBlock];
    if ([sameBlock[@"ok"] boolValue] && newAssetId != nil) {
      BOOL landed = AlbumContains(sharedAlbumId, newAssetId);
      [steps addObject:Step(@"shared_same_block_verify", landed,
                            landed ? @"ok" : @"not_verified",
                            landed ? @"a newly created asset POSTED into the "
                                      @"shared album"
                                   : @"accepted but not visible")];
      // Remember it for cleanup regardless of where it landed.
      [steps addObject:Step(@"_scratch_new_asset", YES, @"ok", newAssetId)];
    }
  }

  // ---- cleanup: leave library and albums as found ----------------------
  NSString *newAssetId = nil;
  for (NSDictionary<NSString *, id> *s in steps) {
    if ([s[@"name"] isEqualToString:@"_scratch_new_asset"]) {
      newAssetId = s[@"error"];
    }
  }
  if (newAssetId != nil) {
    [steps addObject:RunChange(@"shared_cleanup_asset", ^{
      PHAsset *doomed = [PHAsset fetchAssetsWithLocalIdentifiers:@[ newAssetId ]
                                                         options:nil]
                            .firstObject;
      if (doomed != nil) [PHAssetChangeRequest deleteAssets:@[ doomed ]];
    })];
  }
  if (controlAlbumCreated && controlAlbumId != nil) {
    [steps addObject:RunChange(@"shared_cleanup_album", ^{
      PHAssetCollection *temp = [PHAssetCollection
          fetchAssetCollectionsWithLocalIdentifiers:@[ controlAlbumId ]
                                            options:nil]
                            .firstObject;
      if (temp != nil) [PHAssetCollectionChangeRequest deleteAssetCollections:@[ temp ]];
    })];
  }
  [[NSFileManager defaultManager] removeItemAtPath:tempImagePath error:nil];

  // Scratch bookkeeping is for cleanup, not for the report.
  NSIndexSet *scratch = [steps
      indexesOfObjectsPassingTest:^BOOL(NSDictionary<NSString *, id> *s,
                                        NSUInteger idx, BOOL *stop) {
        return [s[@"name"] hasPrefix:@"_"];
      }];
  [steps removeObjectsAtIndexes:scratch];
  return steps;
}
