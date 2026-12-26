#include "MediaHTTP.h"
#include <curl/curl.h>
#include <dispatch/dispatch.h>
#include <netdb.h>
#include <stdio.h>
#include <string.h>

struct Output {
    FILE *file;
    int64_t received;
    int64_t limit;
    bool tooLarge;
};

static size_t writeChunk(char *data, size_t size, size_t count, void *context) {
    struct Output *out = context;
    size_t bytes = size * count;
    if (bytes > (uint64_t)(out->limit - out->received)) {
        out->tooLarge = true;
        return 0;
    }
    out->received += bytes;
    return fwrite(data, 1, bytes, out->file);
}

static MediaHTTPResult transfer(CURL *request, struct Output *out, MediaHTTPProgress progress) {
    CURLM *multi = curl_multi_init();
    if (!multi) return MediaHTTPConnectionFailed;
    int running = 0;
    CURLMcode status = curl_multi_add_handle(multi, request);
    MediaHTTPResult result = MediaHTTPConnectionFailed;
    while (status == CURLM_OK) {
        status = curl_multi_perform(multi, &running);
        if (status != CURLM_OK) break;
        curl_off_t total = -1;
        curl_easy_getinfo(request, CURLINFO_CONTENT_LENGTH_DOWNLOAD_T, &total);
        if (!progress(out->received, total)) {
            result = MediaHTTPCancelled;
            break;
        }
        if (!running) {
            int left;
            CURLMsg *message = curl_multi_info_read(multi, &left);
            if (!message || message->msg != CURLMSG_DONE) break;
            CURLcode code = message->data.result;
            if (out->tooLarge || code == CURLE_FILESIZE_EXCEEDED) result = MediaHTTPTooLarge;
            else if (code == CURLE_PARTIAL_FILE) result = MediaHTTPTruncated;
            else if (code == CURLE_WRITE_ERROR) result = MediaHTTPWriteFailed;
            else if (code == CURLE_OPERATION_TIMEDOUT) result = MediaHTTPTimedOut;
            else if (code == CURLE_SSL_CONNECT_ERROR || code == CURLE_PEER_FAILED_VERIFICATION) result = MediaHTTPTLSFailed;
            else if (code == CURLE_OK) result = MediaHTTPComplete;
            break;
        }
        // Keep cancellation responsive even when the server stops sending data.
        status = curl_multi_poll(multi, NULL, 0, 100, NULL);
    }
    curl_multi_remove_handle(multi, request);
    curl_multi_cleanup(multi);
    return result;
}

MediaHTTPResult MediaHTTPDownload(const char *url, const char *address, const char *path, int64_t limit,
                                  MediaHTTPProgress progress, MediaHTTPHeaders headers) {
    static dispatch_once_t once;
    static CURLcode initialized;
    dispatch_once(&once, ^{ initialized = curl_global_init(CURL_GLOBAL_DEFAULT); });
    if (initialized != CURLE_OK || !address[0]) return MediaHTTPConnectionFailed;

    struct Output out = { .file = fopen(path, "wbx"), .limit = limit };
    if (!out.file) return MediaHTTPWriteFailed;
    MediaHTTPResult result = MediaHTTPConnectionFailed;
    CURL *request = curl_easy_init();
    char mapping[NI_MAXHOST + 6];
    struct curl_slist *peer = NULL;
    int length = snprintf(mapping, sizeof(mapping), strchr(address, ':') ? "::[%s]:" : "::%s:", address);
    if (!request || length < 0 || (size_t)length >= sizeof(mapping)) goto cleanup;
    peer = curl_slist_append(NULL, mapping);
    if (!peer) goto cleanup;
#define SET(option, value) if (curl_easy_setopt(request, option, value) != CURLE_OK) goto cleanup
    SET(CURLOPT_URL, url);
    SET(CURLOPT_PROTOCOLS_STR, "http,https");
    SET(CURLOPT_PROXY, "");
    SET(CURLOPT_CONNECT_TO, peer);
    SET(CURLOPT_FOLLOWLOCATION, 0L);
    SET(CURLOPT_NOSIGNAL, 1L);
    SET(CURLOPT_CONNECTTIMEOUT, 20L);
    SET(CURLOPT_LOW_SPEED_LIMIT, 1L);
    SET(CURLOPT_LOW_SPEED_TIME, 60L);
    SET(CURLOPT_MAXFILESIZE_LARGE, (curl_off_t)limit);
    SET(CURLOPT_WRITEFUNCTION, writeChunk);
    SET(CURLOPT_WRITEDATA, &out);
#undef SET

    result = transfer(request, &out, progress);
    if (result == MediaHTTPComplete) {
        long status = 0;
        char *mime = NULL, *location = NULL;
        struct curl_header *disposition = NULL;
        curl_easy_getinfo(request, CURLINFO_RESPONSE_CODE, &status);
        curl_easy_getinfo(request, CURLINFO_CONTENT_TYPE, &mime);
        curl_easy_getinfo(request, CURLINFO_REDIRECT_URL, &location);
        curl_easy_header(request, "Content-Disposition", 0, CURLH_HEADER, -1, &disposition);
        headers(status, mime, disposition ? disposition->value : NULL, location);
    }
cleanup:
    if (request) curl_easy_cleanup(request);
    curl_slist_free_all(peer);
    if (fclose(out.file) != 0 && result == MediaHTTPComplete) return MediaHTTPWriteFailed;
    return result;
}
