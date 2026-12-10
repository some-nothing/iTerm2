//
//  SPUDownloader.m
//  Downloader
//
//  Created by Mayur Pawashe on 4/1/16.
//  Copyright © 2016 Sparkle Project. All rights reserved.
//

#import "SPUDownloader.h"
#import "SPUDownloaderDelegate.h"
#import "SPULocalCacheDirectory.h"
#import "SPUDownloadData.h"
#import "SPUDownloadDataPrivate.h"
#import "SUErrors.h"
#import "SULog.h"


#include "AppKitPrevention.h"

typedef NS_ENUM(NSUInteger, SPUDownloadMode)
{
    SPUDownloadModePersistent,
    SPUDownloadModeTemporary
};

static NSString *SUDownloadingReason = @"Downloading update related file";

// How many consecutive resumes of an interrupted persistent download may fail without making progress before giving up on resuming
static const NSUInteger SPUMaxResumeAttempts = 3;

// Seconds to wait before restarting a failed persistent download in a fresh session
static const int64_t SPUFreshSessionRestartDelaySeconds = 4;

@interface SPUDownloader () <NSURLSessionDownloadDelegate>
@end

@implementation SPUDownloader
{
    NSURLSessionTask *_sessionTask;
    NSURLSession *_downloadSession;
    NSURLRequest *_request;
    NSString *_bundleIdentifier;
    NSString *_desiredFilename;
    
    // Delegate is intentionally strongly referenced; see header
    id <SPUDownloaderDelegate> _delegate;
    
    SPUDownloadMode _mode;
    
    BOOL _disabledAutomaticTermination;
    BOOL _receivedExpectedBytes;
    
    // Bytes of the current download reported to the delegate so far. A resumed download may re-send
    // bytes we already reported, so only progress beyond this is passed along.
    int64_t _reportedBytes;
    // totalBytesWritten from the current download (resumes continue it, a fresh start resets it)
    int64_t _currentTotalBytesWritten;
    // Resumes since the download last made progress past the point where it was interrupted
    NSUInteger _resumeAttempts;
    // Bytes received when the last interruption happened; progress beyond this resets _resumeAttempts
    int64_t _bytesAtLastInterruption;
    // All resumes, for logging
    NSUInteger _totalResumeAttempts;
    BOOL _restartedInEphemeralSession;
    // Protocol used by the most recent transaction (e.g. "h3", "h2"), for logging
    NSString *_lastNetworkProtocolName;
}

- (instancetype)initWithDelegate:(id <SPUDownloaderDelegate>)delegate
{
    self = [super init];
    if (self != nil) {
        _delegate = delegate;
    }
    return self;
}

- (void)startDownloadWithRequest:(NSURLRequest *)request SPU_OBJC_DIRECT
{
    if (request == nil) {
        NSString *message = @"The download request must not be nil";
        NSError *error = [NSError errorWithDomain:SUSparkleErrorDomain code:SUDownloadError userInfo:@{ NSLocalizedDescriptionKey: message }];
        [_delegate downloaderDidFailWithError:error];
        
        return;
    }
    
    // Prevent any unwanted URL schemes (e.g. file://)
    NSString *scheme = request.URL.scheme;
    if (scheme == nil) {
        NSString *message = @"The download request scheme must not be nil";
        NSError *error = [NSError errorWithDomain:SUSparkleErrorDomain code:SUDownloadError userInfo:@{ NSLocalizedDescriptionKey: message }];
        [_delegate downloaderDidFailWithError:error];
        
        return;
    }
    
    if ([scheme caseInsensitiveCompare:@"http"] != NSOrderedSame && [scheme caseInsensitiveCompare:@"https"] != NSOrderedSame) {
        NSString *message = [NSString stringWithFormat:@"The download request URL must use http or https (%@)", request.URL];
        NSError *error = [NSError errorWithDomain:SUSparkleErrorDomain code:SUDownloadError userInfo:@{ NSLocalizedDescriptionKey: message }];
        [_delegate downloaderDidFailWithError:error];
        
        return;
    }
    
    _request = request;
    _downloadSession = [NSURLSession
        sessionWithConfiguration:[NSURLSessionConfiguration defaultSessionConfiguration]
        delegate:self
        delegateQueue:[NSOperationQueue mainQueue]];
    
    switch (_mode) {
        case SPUDownloadModePersistent:
            _sessionTask = [_downloadSession downloadTaskWithRequest:request];
            break;
        case SPUDownloadModeTemporary: {
            __weak __typeof__(self) weakSelf = self;
            _sessionTask = [_downloadSession dataTaskWithRequest:request completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
                [weakSelf temporaryDownloadDidFinishWithData:data response:response error:error];
            }];
            break;
        }
    }
    
    [_sessionTask resume];
}

// Don't implement dealloc - make the client call cleanup, which is the only way to remove the reference cycle from the delegate anyway

- (void)startPersistentDownloadWithRequest:(NSURLRequest *)request bundleIdentifier:(NSString *)bundleIdentifier desiredFilename:(NSString *)desiredFilename
{
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_sessionTask == nil && self->_delegate != nil) {
            // Prevent service from automatically terminating while downloading the update asynchronously without any reply blocks
            [[NSProcessInfo processInfo] disableAutomaticTermination:SUDownloadingReason];
            self->_disabledAutomaticTermination = YES;
            
            self->_mode = SPUDownloadModePersistent;
            self->_desiredFilename = desiredFilename;
            self->_bundleIdentifier = [bundleIdentifier copy];
            
            [self startDownloadWithRequest:request];
        }
    });
}

- (void)startTemporaryDownloadWithRequest:(NSURLRequest *)request
{
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_sessionTask == nil && self->_delegate != nil) {
            // Prevent service from automatically terminating while downloading the update asynchronously without any reply blocks
            [[NSProcessInfo processInfo] disableAutomaticTermination:SUDownloadingReason];
            self->_disabledAutomaticTermination = YES;
            
            self->_mode = SPUDownloadModeTemporary;
            [self startDownloadWithRequest:request];
        }
    });
}

- (void)enableAutomaticTermination SPU_OBJC_DIRECT
{
    if (_disabledAutomaticTermination) {
        [[NSProcessInfo processInfo] enableAutomaticTermination:SUDownloadingReason];
        _disabledAutomaticTermination = NO;
    }
}

- (NSString *)rootPersistentDownloadCachePathForBundleIdentifier:(NSString *)bundleIdentifier SPU_OBJC_DIRECT
{
    // Note: The installer verifies this "PersistentDownloads" path component
    return [[SPULocalCacheDirectory cachePathForBundleIdentifier:bundleIdentifier] stringByAppendingPathComponent:@"PersistentDownloads"];
}

- (void)removeDownloadDirectoryWithDownloadToken:(NSString *)downloadToken bundleIdentifier:(NSString *)bundleIdentifier
{
    // Only take the directory name (from the download token) and compute most of the base path ourselves
    // This way we do not have to send/trust an absolute path
    // The downloader instance that creates this temp directory isn't necessarily the same as the one
    // that clears it (eg upon skipping an already downloaded update), so we can't just preserve it here too
    dispatch_async(dispatch_get_main_queue(), ^{
        if (bundleIdentifier != nil && downloadToken != nil) {
            NSString *rootPersistentDownloadCachePath = [self rootPersistentDownloadCachePathForBundleIdentifier:bundleIdentifier];
            if (rootPersistentDownloadCachePath != nil) {
                NSString *sanitizedDownloadToken = downloadToken.lastPathComponent;
                NSString *tempDir = [rootPersistentDownloadCachePath stringByAppendingPathComponent:sanitizedDownloadToken];
                
                [[NSFileManager defaultManager] removeItemAtPath:tempDir error:NULL];
            }
        }
    });
}

- (void)_cleanup SPU_OBJC_DIRECT
{
    [self enableAutomaticTermination];
    [_sessionTask cancel];
    [_downloadSession finishTasksAndInvalidate];
    _sessionTask = nil;
    _downloadSession = nil;
    _delegate = nil;
}

- (void)cleanup:(void (^)(void))completionHandler
{
    dispatch_async(dispatch_get_main_queue(), ^{
        [self _cleanup];
        
        if (completionHandler != NULL) {
            completionHandler();
        }
    });
}

static bool SPUValidateStatusCodeAndFailIfInvalid(NSURLResponse * _Nullable response, NSURL *url, id<SPUDownloaderDelegate> delegate)
{
    NSInteger statusCode = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 200;
    
    if ((statusCode < 200) || (statusCode >= 400))
    {
        NSString *message = [NSString stringWithFormat:@"A network error occurred while downloading %@. %@ (%ld)", url.absoluteString, [NSHTTPURLResponse localizedStringForStatusCode:statusCode], (long)statusCode];
        NSError *error = [NSError errorWithDomain:SUSparkleErrorDomain code:SUDownloadError userInfo:@{ NSLocalizedDescriptionKey: message }];
        [delegate downloaderDidFailWithError:error];
        
        return false;
    } else {
        return true;
    }
}

- (void)temporaryDownloadDidFinishWithData:(NSData * _Nullable)data response:(NSURLResponse * _Nullable)response error:(NSError * _Nullable)error SPU_OBJC_DIRECT
{
    if (!SPUValidateStatusCodeAndFailIfInvalid(response, _sessionTask.originalRequest.URL, _delegate)) {
        return;
    }
    
    SPUDownloadData *downloadData = nil;
    if (data != nil) {
        NSURL *responseURL = response.URL;
        if (responseURL == nil) {
            responseURL = _sessionTask.currentRequest.URL;
        }
        if (responseURL == nil) {
            responseURL = _sessionTask.originalRequest.URL;
        }
        assert(responseURL != nil);

        downloadData = [[SPUDownloadData alloc] initWithData:(NSData * _Nonnull)data URL:responseURL textEncodingName:response.textEncodingName MIMEType:response.MIMEType];
    }
    
    _sessionTask = nil;
    
    if (downloadData != nil) {
        [_delegate downloaderDidFinishWithTemporaryDownloadData:downloadData];
    } else {
        NSMutableDictionary *userInfo = [@{NSLocalizedDescriptionKey: @"Failed to download temporary data."} mutableCopy];
        
        if (error != nil) {
            userInfo[NSUnderlyingErrorKey] = error;
        }
        
        [_delegate downloaderDidFailWithError:[NSError errorWithDomain:SUSparkleErrorDomain code:SUDownloadError userInfo:userInfo]];
    }
    
    [self _cleanup];
}

- (void)URLSession:(NSURLSession *)__unused session downloadTask:(NSURLSessionDownloadTask *)downloadTask didFinishDownloadingToURL:(NSURL *)location
{
    if (!SPUValidateStatusCodeAndFailIfInvalid(downloadTask.response, downloadTask.originalRequest.URL, _delegate)) {
        return;
    }
    
    // Remove our old caches path so we don't start accumulating files in there
    NSString *rootPersistentDownloadCachePath = [self rootPersistentDownloadCachePathForBundleIdentifier:_bundleIdentifier];

    [SPULocalCacheDirectory removeOldItemsInDirectory:rootPersistentDownloadCachePath];
    
    NSString *tempDir = [SPULocalCacheDirectory createUniqueDirectoryInDirectory:rootPersistentDownloadCachePath];
    if (tempDir == nil)
    {
        // Okay, something's really broken with this user's file structure.
        [_sessionTask cancel];
        _sessionTask = nil;
        
        NSError *error = [NSError errorWithDomain:SUSparkleErrorDomain code:SUTemporaryDirectoryError userInfo:@{ NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Can't make a temporary directory for the update download at %@.", tempDir] }];
        
        [_delegate downloaderDidFailWithError:error];
    } else {
        NSString *downloadFileName = _desiredFilename;
        NSString *downloadFileNameDirectory = [tempDir stringByAppendingPathComponent:downloadFileName];
        
        NSError *createError = nil;
        if (![[NSFileManager defaultManager] createDirectoryAtPath:downloadFileNameDirectory withIntermediateDirectories:NO attributes:nil error:&createError]) {
            NSError *error = [NSError errorWithDomain:SUSparkleErrorDomain code:SUTemporaryDirectoryError userInfo:@{ NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Can't make a download file name %@ directory inside temporary directory for the update download at %@.", downloadFileName, downloadFileNameDirectory] }];
            
            [_delegate downloaderDidFailWithError:error];
        } else {
            NSString *name = _sessionTask.response.suggestedFilename;
            if (!name) {
                name = location.lastPathComponent; // This likely contains nothing useful to identify the file (e.g. CFNetworkDownload_87LVIz.tmp)
            }
            NSString *toPath = [downloadFileNameDirectory stringByAppendingPathComponent:name];
            NSString *fromPath = location.path; // suppress moveItemAtPath: non-null warning
            NSError *error = nil;
            if ([[NSFileManager defaultManager] moveItemAtPath:fromPath toPath:toPath error:&error]) {
                // Create a bookmark for the download
                // Don't pass any options (we don't want a persistent security scoped bookmark)
                
                NSURL *downloadURL = [NSURL fileURLWithPath:toPath isDirectory:NO];
                
                NSError *bookmarkError = nil;
                NSData *bookmarkData = [downloadURL bookmarkDataWithOptions:(NSURLBookmarkCreationOptions)0 includingResourceValuesForKeys:@[] relativeToURL:nil error:&bookmarkError];
                if (bookmarkData == nil) {
                    [_delegate downloaderDidFailWithError:bookmarkError];
                } else {
                    // The download token may be provided later to the downloader for removing a download
                    // and its temporary directory
                    NSString *downloadToken = tempDir.lastPathComponent;
                    [_delegate downloaderDidSetDownloadBookmarkData:bookmarkData downloadToken:downloadToken];
                    
                    _sessionTask = nil;
                    
                    [_delegate downloaderDidFinishWithTemporaryDownloadData:nil];
                }
            } else {
                [_delegate downloaderDidFailWithError:error];
            }
        }
    }
}

- (void)URLSession:(NSURLSession *)__unused session downloadTask:(NSURLSessionDownloadTask *)__unused downloadTask didWriteData:(int64_t)__unused bytesWritten totalBytesWritten:(int64_t)totalBytesWritten totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite
{
    if (_mode != SPUDownloadModePersistent) {
        return;
    }
    
    if (!_receivedExpectedBytes) {
        _receivedExpectedBytes = YES;
        [_delegate downloaderDidReceiveExpectedContentLength:(totalBytesExpectedToWrite != NSURLSessionTransferSizeUnknown) ? totalBytesExpectedToWrite : 0];
    }
    
    // Report only bytes beyond what we have already reported for this download, in case a resumed
    // download's totalBytesWritten overlaps what came before.
    _currentTotalBytesWritten = totalBytesWritten;
    if (_resumeAttempts > 0 && totalBytesWritten > _bytesAtLastInterruption) {
        // The resumed download got further than the one before it, so it doesn't count against the limit
        _resumeAttempts = 0;
    }
    
    if (totalBytesWritten > _reportedBytes) {
        int64_t newBytes = totalBytesWritten - _reportedBytes;
        _reportedBytes = totalBytesWritten;
        [_delegate downloaderDidReceiveDataOfLength:(uint64_t)newBytes];
    }
}

- (void)URLSession:(NSURLSession *)__unused session downloadTask:(NSURLSessionDownloadTask *)downloadTask didResumeAtOffset:(int64_t)fileOffset expectedTotalBytes:(int64_t)expectedTotalBytes
{
    SULog(SULogLevelDefault, @"Resumed download of %@ at offset %lld of %lld", downloadTask.originalRequest.URL, fileOffset, expectedTotalBytes);
}

- (void)URLSession:(NSURLSession *)__unused session task:(NSURLSessionTask *)__unused task didFinishCollectingMetrics:(NSURLSessionTaskMetrics *)metrics
{
    NSString *protocolName = metrics.transactionMetrics.lastObject.networkProtocolName;
    if (protocolName != nil) {
        _lastNetworkProtocolName = [protocolName copy];
    }
}

static BOOL SPUIsTransientNetworkError(NSError *error)
{
    if (![error.domain isEqualToString:NSURLErrorDomain]) {
        return NO;
    }
    switch (error.code) {
        case NSURLErrorNetworkConnectionLost:
        case NSURLErrorTimedOut:
        case NSURLErrorNotConnectedToInternet:
        case NSURLErrorDataNotAllowed:
            return YES;
        default:
            return NO;
    }
}

static NSString *SPUDescriptionOfDownloadError(NSError *error)
{
    NSError *underlyingError = error.userInfo[NSUnderlyingErrorKey];
    NSString *description = [NSString stringWithFormat:@"%@ %ld (%@)", error.domain, (long)error.code, error.localizedDescription];
    if (underlyingError == nil) {
        return description;
    }
    return [NSString stringWithFormat:@"%@; underlying: %@ %ld, stream error domain %@ code %@", description, underlyingError.domain, (long)underlyingError.code, underlyingError.userInfo[@"_kCFStreamErrorDomainKey"], underlyingError.userInfo[@"_kCFStreamErrorCodeKey"]];
}

- (void)restartPersistentDownloadInEphemeralSession SPU_OBJC_DIRECT
{
    // The fresh download starts from zero and gets its own resume budget
    _resumeAttempts = 0;
    _bytesAtLastInterruption = 0;
    _currentTotalBytesWritten = 0;
    
    // Report the expected content length again when data arrives, which tells the delegate to
    // reset its progress to 0, and count reported bytes from 0 so progress tracks the new download.
    _receivedExpectedBytes = NO;
    _reportedBytes = 0;
    
    [_downloadSession finishTasksAndInvalidate];
    _downloadSession = [NSURLSession
        sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]
        delegate:self
        delegateQueue:[NSOperationQueue mainQueue]];
    _sessionTask = [_downloadSession downloadTaskWithRequest:_request];
    [_sessionTask resume];
}

// Starts a new attempt after a persistent download was interrupted by a transient network error.
// Resumes from the resume data as long as each resume makes progress (allowing a few that don't),
// then makes one fresh start in an ephemeral session, which gets its own resume budget.
// An ephemeral session does not share the default session's learned Alt-Svc (HTTP/3) preference,
// so that attempt starts over TCP, which helps when an HTTP/3 path keeps dropping connections.
// Returns NO if the error should be reported instead.
- (BOOL)retryPersistentDownloadAfterError:(NSError *)error SPU_OBJC_DIRECT
{
    if (_mode != SPUDownloadModePersistent || _delegate == nil || _downloadSession == nil || !SPUIsTransientNetworkError(error)) {
        return NO;
    }
    
    NSData *resumeData = error.userInfo[NSURLSessionDownloadTaskResumeData];
    if (resumeData != nil && _resumeAttempts < SPUMaxResumeAttempts) {
        _resumeAttempts += 1;
        _totalResumeAttempts += 1;
        _bytesAtLastInterruption = _currentTotalBytesWritten;
        // Back off briefly (1, 2, 4 seconds) so a momentary outage has a chance to clear
        int64_t delaySeconds = 1LL << (_resumeAttempts - 1);
        SULog(SULogLevelDefault, @"Download of %@ was interrupted after %lld bytes over %@: %@. Resuming in %lld s (attempt %lu of %lu without progress, %lu in total).", _request.URL, _currentTotalBytesWritten, _lastNetworkProtocolName ?: @"unknown protocol", SPUDescriptionOfDownloadError(error), delaySeconds, (unsigned long)_resumeAttempts, (unsigned long)SPUMaxResumeAttempts, (unsigned long)_totalResumeAttempts);
        
        NSURLSession *session = _downloadSession;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delaySeconds * (int64_t)NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            // Bail if we were cleaned up while waiting
            if (self->_delegate == nil || self->_downloadSession != session) {
                return;
            }
            self->_sessionTask = [session downloadTaskWithResumeData:resumeData];
            [self->_sessionTask resume];
        });
        return YES;
    }
    
    if (!_restartedInEphemeralSession) {
        _restartedInEphemeralSession = YES;
        SULog(SULogLevelDefault, @"Download of %@ failed after %lld bytes over %@ (%@resume data, %lu resume attempts): %@. Restarting in a fresh session in %lld s.", _request.URL, _currentTotalBytesWritten, _lastNetworkProtocolName ?: @"unknown protocol", resumeData != nil ? @"" : @"no ", (unsigned long)_totalResumeAttempts, SPUDescriptionOfDownloadError(error), SPUFreshSessionRestartDelaySeconds);
        
        // Wait before restarting, since errors without resume data (e.g. being offline) tend to
        // recur immediately and would use up the restart before the network has a chance to recover.
        NSURLSession *session = _downloadSession;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, SPUFreshSessionRestartDelaySeconds * (int64_t)NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            // Bail if we were cleaned up while waiting
            if (self->_delegate == nil || self->_downloadSession != session) {
                return;
            }
            [self restartPersistentDownloadInEphemeralSession];
        });
        return YES;
    }
    
    return NO;
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)__unused task didCompleteWithError:(NSError *)error
{
    if (session != _downloadSession) {
        // A task from a session we already replaced
        return;
    }
    _sessionTask = nil;
    if (error != nil) {
        if ([self retryPersistentDownloadAfterError:error]) {
            return;
        }
        if (_delegate != nil) {
            SULog(SULogLevelError, @"Download of %@ failed after %lld bytes over %@ (%lu resume attempts, %@restarted in a fresh session): %@", _request.URL, _currentTotalBytesWritten, _lastNetworkProtocolName ?: @"unknown protocol", (unsigned long)_totalResumeAttempts, _restartedInEphemeralSession ? @"" : @"not ", SPUDescriptionOfDownloadError(error));
        }
        [_delegate downloaderDidFailWithError:error];
    }
}

@end
