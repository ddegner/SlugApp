#include <dispatch/dispatch.h>
#include <xpc/xpc.h>

#include <fcntl.h>
#include <strings.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <vector>

#include <libraw/libraw.h>

namespace {
constexpr uint64_t protocolVersion = 2;
constexpr char decoderBuild[] = "libraw-0.22.3-x3f-3";
constexpr size_t maximumSourceBytes = 128 * 1024 * 1024;
constexpr size_t maximumPreviewBytes = 16 * 1024 * 1024;
constexpr uint64_t maximumRequestWindow = 2 * NSEC_PER_SEC;
constexpr uint64_t maximumDecodeWindow = 1500 * NSEC_PER_MSEC;
constexpr uint64_t clientReplyWindow = 150 * NSEC_PER_MSEC;

struct CameraProfile {
    const char *model;
    bool verifiesPreviewEXIF;
};

// Each model has an independently checked camera JPEG from an original X3F.
constexpr CameraProfile cameraProfiles[] = {
    {"DP1", false}, {"DP1 Merrill", false}, {"DP2 Merrill", false},
    {"DP3 Merrill", false}, {"SD1 Merrill", false}, {"SD14", false}, {"SD15", false},
    {"dp0 Quattro", true}, {"dp2 Quattro", true}, {"sd Quattro", true}, {"sd Quattro H", true}
};

bool readX3F(int file, std::vector<unsigned char> &source) {
    struct stat info = {};
    int flags = fcntl(file, F_GETFL);
    if (flags == -1 || (flags & O_ACCMODE) != O_RDONLY || fstat(file, &info) != 0 || !S_ISREG(info.st_mode) ||
        info.st_size <= 4 || static_cast<uint64_t>(info.st_size) > maximumSourceBytes) {
        return false;
    }

    unsigned char magic[4];
    if (pread(file, magic, sizeof(magic), 0) != sizeof(magic) || std::memcmp(magic, "FOVb", 4) != 0) {
        return false;
    }

    source.resize(static_cast<size_t>(info.st_size));
    size_t offset = 0;
    while (offset < source.size()) {
        ssize_t count = pread(file, source.data() + offset, source.size() - offset, static_cast<off_t>(offset));
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return false;
        offset += static_cast<size_t>(count);
    }
    return true;
}

template <size_t N> void setText(xpc_object_t reply, const char *key, const char (&value)[N]) {
    if (value[0] && strnlen(value, N) < N) xpc_dictionary_set_string(reply, key, value);
}

void setPositive(xpc_object_t reply, const char *key, double value) {
    if (value > 0 && std::isfinite(value)) xpc_dictionary_set_double(reply, key, value);
}

bool decode(int file, bool preview, xpc_object_t reply) {
    std::vector<unsigned char> source;
    if (!readX3F(file, source)) return false;

    // LibRaw's working tables exceed the stack available on a dispatch worker.
    auto raw = std::make_unique<LibRaw>();
    if (!(LibRaw::capabilities() & LIBRAW_CAPS_X3FTOOLS) || raw->open_buffer(source.data(), source.size()) != LIBRAW_SUCCESS) {
        return false;
    }
    auto &info = raw->imgdata;
    if (strcasecmp(info.idata.make, "SIGMA") != 0) return false;
    const CameraProfile *profile = nullptr;
    for (const auto &candidate : cameraProfiles) {
        if (strcasecmp(info.idata.model, candidate.model) == 0) {
            profile = &candidate;
            break;
        }
    }
    if (!profile) return false;

    static constexpr uint64_t orientations[] = {1, 2, 4, 3, 5, 8, 6, 7};
    int flip = info.sizes.flip;
    if (flip >= 0 && flip < 8) xpc_dictionary_set_uint64(reply, "orientation", orientations[flip]);
    // Use the recorded camera JPEG dimensions, which reflect the output crop.
    if (info.thumbnail.tformat == LIBRAW_THUMBNAIL_JPEG) {
        xpc_dictionary_set_uint64(reply, "width", info.thumbnail.twidth);
        xpc_dictionary_set_uint64(reply, "height", info.thumbnail.theight);
    }
    setPositive(reply, "iso", info.other.iso_speed);
    setPositive(reply, "shutter", info.other.shutter);
    setPositive(reply, "aperture", info.other.aperture);
    setPositive(reply, "focalLength", info.other.focal_len);
    setText(reply, "make", info.idata.make);
    setText(reply, "model", info.idata.model);
    setText(reply, "lens", info.lens.Lens);

    // Quattro files can omit the camera property section. LibRaw may then infer
    // the model from sensor dimensions. The caller verifies the stored JPEG's
    // EXIF identity before using its preview or camera facts.
    xpc_dictionary_set_bool(reply, "verifiesPreviewEXIF", profile->verifiesPreviewEXIF);
    if (!preview && !profile->verifiesPreviewEXIF) return true;

    if (info.thumbnail.tformat != LIBRAW_THUMBNAIL_JPEG || !raw->thumbOK(maximumPreviewBytes) ||
        raw->unpack_thumb() != LIBRAW_SUCCESS) return false;
    const auto &thumb = info.thumbnail;
    if (thumb.tformat != LIBRAW_THUMBNAIL_JPEG || !thumb.thumb || thumb.tlength < 4 || thumb.tlength > maximumPreviewBytes) {
        return false;
    }
    xpc_dictionary_set_data(reply, "jpeg", thumb.thumb, thumb.tlength);
    return true;
}

void handle(xpc_connection_t peer, xpc_object_t request) {
    if (xpc_get_type(request) != XPC_TYPE_DICTIONARY) return;
    xpc_object_t reply = xpc_dictionary_create_reply(request);
    if (!reply) return;

    bool success = false;
    const uint64_t deadline = xpc_dictionary_get_uint64(request, "deadline");
    // CLOCK_UPTIME_RAW uses the same clock as DispatchTime.uptimeNanoseconds.
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (xpc_dictionary_get_uint64(request, "protocol") == protocolVersion &&
        deadline > now && deadline - now > clientReplyWindow && deadline - now <= maximumRequestWindow) {
        int file = xpc_dictionary_dup_fd(request, "source");
        if (file >= 0) {
            // This watchdog runs outside the serial decoder queue. A stalled decoder
            // gets part of the caller's remaining time. Leave time for the client to
            // receive the failure before admitting a request on another connection.
            const uint64_t decodeDeadline = std::min(deadline - clientReplyWindow, now + maximumDecodeWindow);
            const uint64_t started = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            if (started < decodeDeadline) {
                std::shared_ptr<std::atomic_bool> finished;
                try {
                    finished = std::make_shared<std::atomic_bool>(false);
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(decodeDeadline - started)),
                                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                        if (!finished->exchange(true)) std::_Exit(124);
                    });
                    success = decode(file, xpc_dictionary_get_bool(request, "preview"), reply);
                } catch (...) {
                    success = false;
                }
                if (finished && finished->exchange(true)) std::_Exit(124);
                success = success && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < decodeDeadline;
            }
            close(file);
        }
    }

    xpc_dictionary_set_bool(reply, "ok", success);
    xpc_dictionary_set_uint64(reply, "protocol", protocolVersion);
    xpc_dictionary_set_string(reply, "decoder", decoderBuild);
    xpc_connection_send_message(peer, reply);
    xpc_release(reply);
}
}

int main() {
    xpc_main([](xpc_connection_t peer) {
        static dispatch_queue_t queue = dispatch_queue_create(
            "com.degner.framereview.raw-preview.decode", DISPATCH_QUEUE_SERIAL);
        xpc_connection_set_target_queue(peer, queue);
        xpc_connection_set_event_handler(peer, ^(xpc_object_t event) { handle(peer, event); });
        xpc_connection_activate(peer);
    });
}
