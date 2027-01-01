#ifdef __linux__
#include "SonyHIF.h"
#include <libheif/heif.h>
#include <libheif/heif_properties.h>
#include <errno.h>
#include <string.h>
#include <unistd.h>

// Only the descriptor already checked by DirectoryReading. The HEIF parser
// can seek from the item table to a thumbnail without reading the main grid.
struct input {
    int fd;
    int64_t length, offset;
    const uint8_t *prefix;
    size_t prefix_length;
};

static int64_t position(void *data) { return ((struct input *)data)->offset; }

static int seek_to(int64_t offset, void *data) {
    struct input *in = data;
    if (offset < 0 || offset > in->length) return -1;
    in->offset = offset;
    return 0;
}

static enum heif_reader_grow_status available(int64_t size, void *data) {
    return size >= 0 && size <= ((struct input *)data)->length
        ? heif_reader_grow_status_size_reached : heif_reader_grow_status_size_beyond_eof;
}

static int read_bytes(void *dst, size_t size, void *data) {
    struct input *in = data;
    if (size > (uint64_t)(in->length - in->offset)) return -1;
    if ((uint64_t)in->offset < in->prefix_length) {
        size_t n = in->prefix_length - in->offset;
        if (n > size) n = size;
        memcpy(dst, in->prefix + in->offset, n);
        in->offset += n;
        dst = (uint8_t *)dst + n;
        size -= n;
    }
    while (size) {
        ssize_t n = pread(in->fd, dst, size, in->offset);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        dst = (uint8_t *)dst + n;
        in->offset += n;
        size -= n;
    }
    return 0;
}

static const struct heif_reader reader = {
    .reader_api_version = 1, .get_position = position, .read = read_bytes,
    .seek = seek_to, .wait_for_file_size = available
};

// Sony ILCE-7RM5 SDR. Other profiles, mirrors and clean apertures belong
// to the general color-managed loader.
static int supported(const struct heif_image_handle *image) {
    if (heif_image_handle_has_alpha_channel(image) ||
        heif_image_handle_get_luma_bits_per_pixel(image) != 10 ||
        heif_image_handle_get_raw_color_profile_size(image)) return 0;
    struct heif_color_profile_nclx *c = NULL;
    if (heif_image_handle_get_nclx_color_profile(image, &c).code || !c) return 0;
    int srgb = c->color_primaries == 1 && c->transfer_characteristics == 13 &&
               c->matrix_coefficients == 5 && !c->full_range_flag;
    heif_nclx_color_profile_free(c);
    return srgb;
}

static int rotation(const struct heif_context *ctx, const struct heif_image_handle *image) {
    heif_item_id id = heif_image_handle_get_item_id(image);
    heif_property_id props[2];
    if (heif_item_get_transformation_properties(ctx, id, props, 2) != 1 ||
        heif_item_get_property_type(ctx, id, props[0]) != heif_item_property_type_transform_rotation)
        return -1;
    return heif_item_get_property_transform_rotation_ccw(ctx, id, props[0]);
}

static struct heif_image_handle *camera_preview(const struct heif_image_handle *main) {
    heif_item_id ids[16];
    int n = heif_image_handle_get_number_of_thumbnails(main);
    if (n < 1 || n > 16 || heif_image_handle_get_list_of_thumbnail_IDs(main, ids, n) != n) return NULL;
    struct heif_image_handle *result = NULL;
    for (int i = 0; i < n; ++i) {
        struct heif_image_handle *t = NULL;
        if (heif_image_handle_get_thumbnail(main, ids[i], &t).code) goto invalid;
        if (heif_image_handle_get_ispe_width(t) == 1472 && heif_image_handle_get_ispe_height(t) == 1088) {
            if (result || ids[i] == heif_image_handle_get_item_id(main)) {
                heif_image_handle_release(t);
                goto invalid;
            }
            result = t;
        } else heif_image_handle_release(t);
    }
    return result;
invalid:
    if (result) heif_image_handle_release(result);
    return NULL;
}

static void release_pixels(void *p) { heif_image_release(p); }

VipsImage *slug_sony_hif(int fd, int64_t length, int size, const void *prefix, size_t prefix_length) {
    struct input source = {fd, length, 0, prefix, prefix_length};
    int embedded = prefix_length != 0;
    struct heif_context *ctx = heif_context_alloc();
    if (!ctx) return NULL;
    struct heif_image_handle *main = NULL, *thumb = NULL;
    struct heif_decoding_options *options = NULL;
    struct heif_image *decoded = NULL;
    VipsImage *pixels = NULL, *active = NULL, *result = NULL;
    heif_context_set_max_decoding_threads(ctx, 4);
    heif_context_set_maximum_image_size_limit(ctx, 8448);
    if (heif_context_read_from_reader(ctx, &reader, &source, NULL).code ||
        heif_context_get_primary_image_handle(ctx, &main).code || !supported(main)) goto done;
    int width = heif_image_handle_get_ispe_width(main), height = heif_image_handle_get_ispe_height(main);
    if (!((width == 8448 && height == 6336) || (width == 5552 && height == 4160))) goto done;
    int ccw = rotation(ctx, main);
    if (ccw < 0 || ccw > 270 || ccw % 90) goto done;
    if (embedded) {
        thumb = camera_preview(main);
        if (size > 1440 || !thumb || rotation(ctx, thumb) != ccw || !supported(thumb)) goto done;
    }

    options = heif_decoding_options_alloc();
    if (!options) goto done;
    options->strict_decoding = 1;
    // Both sizes must match the unmodified ImageIO primary. Keep the
    // container range when Sony's HEVC bitstream disagrees with it.
    options->autocorrect_broken_input = 0;
    options->decoder_id = "ffmpeg";
    // Both sources use sensor coordinates. Rotating 4:2:2 before scaling
    // would expand the chroma planes at full resolution.
    options->ignore_transformations = 1;
    if (heif_decode_image(thumb ? thumb : main, &decoded, heif_colorspace_RGB,
                          heif_chroma_interleaved_RGB, options).code) goto done;
    struct heif_error warnings[4];
    int count = heif_image_get_decoding_warnings(decoded, 0, NULL, 0);
    if (count > 4) goto done;
    heif_image_get_decoding_warnings(decoded, 0, warnings, count);
    for (int i = 0; i < count; ++i)
        if (warnings[i].subcode != heif_suberror_NCLX_colr_VUI_mismatch) goto done;
    int w = heif_image_get_primary_width(decoded), h = heif_image_get_primary_height(decoded);
    if (w != (embedded ? 1472 : width) || h != (embedded ? 1088 : height)) goto done;

    int stride = 0;
    const uint8_t *rgb = heif_image_get_plane_readonly(decoded, heif_channel_interleaved, &stride);
    if (!rgb || stride < 3 * w || stride % 3) goto done;
    pixels = vips_image_new_from_memory(rgb, (size_t)stride * h, stride / 3, h, 3, VIPS_FORMAT_UCHAR);
    if (!pixels) goto done;
    g_object_set_data_full(G_OBJECT(pixels), "slug-heif", decoded, release_pixels);
    decoded = NULL;
    // Trim the linked image's right and bottom padding. Match the primary
    // aspect ratio, including 5552 × 4160 at 1280 × 959.
    if (vips_extract_area(pixels, &active, 0, 0, embedded ? 1440 : w, embedded ? 1080 : h, NULL)) goto done;
    // Only the serialized primary gets the full worker budget. Leave
    // concurrent thumbnails and other formats at their existing limits.
    if (!embedded) vips_image_set_int(active, VIPS_META_CONCURRENCY, 4);
    int short_edge = (size * height + width / 2) / width;
    if (vips_thumbnail_image(active, &result, size, "height", short_edge, "size", VIPS_SIZE_FORCE, NULL)) {
        result = NULL;
        goto done;
    }
    // HEIF counts counterclockwise turns. Use the worker's common EXIF finish.
    static const int exif[] = {1, 8, 3, 6};
    vips_image_set_int(result, VIPS_META_ORIENTATION, exif[ccw / 90]);
done:
    VIPS_UNREF(active);
    VIPS_UNREF(pixels);
    if (decoded) heif_image_release(decoded);
    if (options) heif_decoding_options_free(options);
    if (thumb) heif_image_handle_release(thumb);
    if (main) heif_image_handle_release(main);
    heif_context_free(ctx);
    return result;
}
#endif
