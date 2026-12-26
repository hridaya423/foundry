#pragma once

#include <stdbool.h>
#include <stdint.h>

typedef enum {
    MediaHTTPComplete,
    MediaHTTPTooLarge,
    MediaHTTPTruncated,
    MediaHTTPCancelled,
    MediaHTTPWriteFailed,
    MediaHTTPTimedOut,
    MediaHTTPTLSFailed,
    MediaHTTPConnectionFailed
} MediaHTTPResult;

typedef bool (^MediaHTTPProgress)(int64_t received, int64_t total);
typedef void (^MediaHTTPHeaders)(long status, const char * _Nullable mime,
                                 const char * _Nullable disposition, const char * _Nullable location);

/// One request. The validated address selects the peer, while the URL supplies the TLS and HTTP hostname.
MediaHTTPResult MediaHTTPDownload(const char * _Nonnull url, const char * _Nonnull address,
                                 const char * _Nonnull path, int64_t limit,
                                 MediaHTTPProgress _Nonnull progress, MediaHTTPHeaders _Nonnull headers);
