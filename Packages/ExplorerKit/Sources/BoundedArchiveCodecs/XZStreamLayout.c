#include "XZStreamLayout.h"

#include <errno.h>
#include <stddef.h>
#include <string.h>
#include <unistd.h>
#include <zlib.h>

enum {
    XZ_STREAM_HEADER = 12,
    XZ_STREAM_FOOTER = 12,
    XZ_BLOCK_LIMIT = 4096,
    XZ_INDEX_LIMIT = 1 + 9 + XZ_BLOCK_LIMIT * 18 + 3 + 4,
    XZ_PADDING_LIMIT = 4096,
    XZ_BLOCK_HEADER_LIMIT = 1024,
    XZ_DICTIONARY_16_MIB = 24
};

static uint32_t little_endian32(const uint8_t *bytes) {
    return (uint32_t)bytes[0] | ((uint32_t)bytes[1] << 8)
        | ((uint32_t)bytes[2] << 16) | ((uint32_t)bytes[3] << 24);
}

static int check_crc32(const uint8_t *bytes, size_t count, const uint8_t *expected) {
    return crc32(0, bytes, (uInt)count) == little_endian32(expected);
}

static int read_exact(int fd, uint64_t offset, uint8_t *destination, size_t count,
                      tr_codec_cancel cancel, void *context) {
    while (count > 0) {
        if (cancel && cancel(context)) return TR_CODEC_CANCELLED;
        ssize_t amount = pread(fd, destination, count, (off_t)offset);
        if (amount < 0 && errno == EINTR) continue;
        if (amount < 0) return TR_CODEC_IO;
        if (amount == 0) return TR_CODEC_TRUNCATED;
        destination += (size_t)amount;
        count -= (size_t)amount;
        offset += (uint64_t)amount;
    }
    return TR_CODEC_OK;
}

/* Canonical variable-length integers contain at most 63 value bits. */
static int read_vli(const uint8_t *bytes, size_t end, size_t *position, uint64_t *value) {
    *value = 0;
    for (unsigned shift = 0; shift <= 56 && *position < end; shift += 7) {
        uint8_t byte = bytes[(*position)++];
        *value |= (uint64_t)(byte & 0x7f) << shift;
        if ((byte & 0x80) == 0) return shift == 0 || byte != 0;
    }
    return 0;
}

static int inspect_block(int fd, uint64_t start, uint64_t unpadded, uint64_t expanded,
                         size_t check_size, tr_codec_cancel cancel, void *context) {
    uint8_t header[XZ_BLOCK_HEADER_LIMIT];
    int status = read_exact(fd, start, header, 1, cancel, context);
    if (status != TR_CODEC_OK) return status;
    uint8_t size_byte = header[0];
    size_t length = ((size_t)size_byte + 1) * 4;
    if (size_byte == 0 || unpadded <= length + check_size) return TR_CODEC_CORRUPT;
    status = read_exact(fd, start + 1, header + 1, length - 1, cancel, context);
    if (status != TR_CODEC_OK) return status;
    size_t end = length - 4;
    if (!check_crc32(header, end, header + end)) return TR_CODEC_CORRUPT;
    uint8_t flags = header[1];
    if ((flags & 0x3c) != 0) return TR_CODEC_CORRUPT;
    if ((flags & 3) != 0) return TR_CODEC_UNSUPPORTED;
    size_t position = 2;
    uint64_t value = 0;
    if ((flags & 0x40) != 0 && (!read_vli(header, end, &position, &value)
                              || value != unpadded - length - check_size)) return TR_CODEC_CORRUPT;
    if ((flags & 0x80) != 0 && (!read_vli(header, end, &position, &value)
                              || value != expanded)) return TR_CODEC_CORRUPT;
    if (!read_vli(header, end, &position, &value)) return TR_CODEC_CORRUPT;
    if (value != 0x21) return TR_CODEC_UNSUPPORTED;
    if (!read_vli(header, end, &position, &value) || value != 1 || position >= end) return TR_CODEC_CORRUPT;
    if (header[position] > 40) return TR_CODEC_CORRUPT;
    if (header[position++] > XZ_DICTIONARY_16_MIB) return TR_CODEC_MEMORY_LIMIT;
    while (position < end) if (header[position++] != 0) return TR_CODEC_CORRUPT;
    return TR_CODEC_OK;
}

int tr_xz_inspect(int fd, uint64_t file_size, uint64_t max_output, tr_codec_cancel cancel,
                  void *context, struct tr_xz_layout *layout) {
    static const uint8_t magic[] = {0xfd, '7', 'z', 'X', 'Z', 0};
    uint8_t header[XZ_STREAM_HEADER], tail[XZ_PADDING_LIMIT + XZ_STREAM_FOOTER];
    if (file_size < XZ_STREAM_HEADER + XZ_STREAM_FOOTER + 8 || file_size % 4 != 0) return TR_CODEC_TRUNCATED;
    int status = read_exact(fd, 0, header, sizeof(header), cancel, context);
    if (status != TR_CODEC_OK) return status;
    if (memcmp(header, magic, sizeof(magic)) != 0 || header[6] != 0
        || !check_crc32(header + 6, 2, header + 8)) return TR_CODEC_CORRUPT;
    size_t check_size;
    switch (header[7]) {
    case 1: check_size = 4; break;
    case 4: check_size = 8; break;
    case 10: check_size = 32; break;
    default: return TR_CODEC_UNSUPPORTED;
    }

    size_t tail_size = file_size < sizeof(tail) ? (size_t)file_size : sizeof(tail);
    status = read_exact(fd, file_size - tail_size, tail, tail_size, cancel, context);
    if (status != TR_CODEC_OK) return status;
    size_t tail_end = tail_size;
    while (tail_end > 0 && tail[tail_end - 1] == 0) tail_end--;
    size_t padding = tail_size - tail_end;
    if (padding > XZ_PADDING_LIMIT) return TR_CODEC_QUOTA;
    if (padding % 4 != 0 || tail_end < XZ_STREAM_FOOTER) return TR_CODEC_CORRUPT;
    uint64_t stream_size = file_size - padding;
    const uint8_t *footer = tail + tail_end - XZ_STREAM_FOOTER;
    if (stream_size < XZ_STREAM_HEADER + XZ_STREAM_FOOTER + 8 || footer[10] != 'Y' || footer[11] != 'Z'
        || memcmp(footer + 8, header + 6, 2) != 0 || !check_crc32(footer + 4, 6, footer)) return TR_CODEC_CORRUPT;
    uint64_t index_size = ((uint64_t)little_endian32(footer + 4) + 1) * 4;
    if (index_size < 8 || index_size > stream_size - XZ_STREAM_HEADER - XZ_STREAM_FOOTER) return TR_CODEC_CORRUPT;
    if (index_size > XZ_INDEX_LIMIT) return TR_CODEC_QUOTA;
    uint64_t index_start = stream_size - XZ_STREAM_FOOTER - index_size;
    uint8_t index[XZ_INDEX_LIMIT];
    status = read_exact(fd, index_start, index, (size_t)index_size, cancel, context);
    if (status != TR_CODEC_OK) return status;
    size_t end = (size_t)index_size - 4, position = 1;
    uint64_t count = 0;
    if (index[0] != 0 || !check_crc32(index, end, index + end)
        || !read_vli(index, end, &position, &count)) return TR_CODEC_CORRUPT;
    if (count > XZ_BLOCK_LIMIT) return TR_CODEC_QUOTA;

    uint64_t block_start = XZ_STREAM_HEADER, raw_total = 0;
    for (uint64_t ordinal = 0; ordinal < count; ordinal++) {
        uint64_t unpadded, expand;
        if (!read_vli(index, end, &position, &unpadded) || !read_vli(index, end, &position, &expand)
            || unpadded == 0 || unpadded > index_start - block_start) return TR_CODEC_CORRUPT;
        uint64_t extent = (unpadded + 3) & ~UINT64_C(3);
        if (extent > index_start - block_start) return TR_CODEC_CORRUPT;
        if (expand > max_output - raw_total) return TR_CODEC_QUOTA;
        status = inspect_block(fd, block_start, unpadded, expand, check_size, cancel, context);
        if (status != TR_CODEC_OK) return status;
        block_start += extent;
        raw_total += expand;
    }
    if (block_start != index_start || end - position > 3) return TR_CODEC_CORRUPT;
    while (position < end) if (index[position++] != 0) return TR_CODEC_CORRUPT;
    layout->stream_bytes = stream_size;
    layout->expanded_bytes = raw_total;
    return TR_CODEC_OK;
}
