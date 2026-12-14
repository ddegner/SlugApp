#include "HTTP.h"
#include <curl/curl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static size_t receive(char *data, size_t size, size_t count, void *dest) {
    Reply *reply = dest;
    size_t bytes = size * count;
    if (bytes > 64 * 1024 * 1024 - reply->length) return 0;
    unsigned char *buffer = realloc(reply->bytes, reply->length + bytes);
    if (!buffer) return 0;
    memcpy(buffer + reply->length, data, bytes);
    reply->length += bytes;
    reply->bytes = buffer;
    return bytes;
}

static int interrupted(void *stop, curl_off_t d, curl_off_t n, curl_off_t u, curl_off_t m) {
    return access(stop, F_OK) == 0;
}

static size_t read_file(char *data, size_t size, size_t count, void *source) {
    ssize_t n = read(*(int *)source, data, size * count);
    return n < 0 ? CURL_READFUNC_ABORT : (size_t)n;
}

Reply request_once(const char *url, const char *method, const char *headers[],
                   const char *body, int file, long long byteCount, const char *stop) {
    Reply result = {0};
    CURL *curl = curl_easy_init();
    if (!curl) return result;
    struct curl_slist *fields = NULL;
    for (; *headers; ++headers) {
        struct curl_slist *next = curl_slist_append(fields, *headers);
        if (!next) goto done;
        fields = next;
    }
#define SET(option,value) if (curl_easy_setopt(curl, option, value) != CURLE_OK) goto done
    SET(CURLOPT_URL, url);
    SET(CURLOPT_HTTP_VERSION, CURL_HTTP_VERSION_1_1);
    SET(CURLOPT_USERAGENT, "Frame Review Nextcloud/1.0");
    SET(CURLOPT_HTTPHEADER, fields);
    SET(CURLOPT_NOSIGNAL, 1L);
    SET(CURLOPT_FOLLOWLOCATION, 0L);
    SET(CURLOPT_CONNECTTIMEOUT, 20L);
    SET(CURLOPT_LOW_SPEED_LIMIT, 1L);
    SET(CURLOPT_LOW_SPEED_TIME, 60L);
    SET(CURLOPT_TIMEOUT, file < 0 ? 120L : 1800L);
    SET(CURLOPT_WRITEFUNCTION, receive);
    SET(CURLOPT_WRITEDATA, &result);
    SET(CURLOPT_XFERINFOFUNCTION, interrupted);
    SET(CURLOPT_XFERINFODATA, stop);
    SET(CURLOPT_NOPROGRESS, 0L);
    if (file >= 0) {
        SET(CURLOPT_UPLOAD, 1L);
        SET(CURLOPT_READFUNCTION, read_file);
        SET(CURLOPT_READDATA, &file);
        SET(CURLOPT_INFILESIZE_LARGE, (curl_off_t)byteCount);
    } else if (body) {
        SET(CURLOPT_POSTFIELDS, body);
    }
    SET(CURLOPT_CUSTOMREQUEST, method);
    if (access(stop, F_OK) != 0 && curl_easy_perform(curl) == CURLE_OK)
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &result.status);
done:
    curl_easy_cleanup(curl);
    curl_slist_free_all(fields);
    return result;
}
