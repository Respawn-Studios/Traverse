#ifndef TRAVERSE_XZ_STREAM_LAYOUT_H
#define TRAVERSE_XZ_STREAM_LAYOUT_H

#include "ArchiveCodec.h"

struct tr_xz_layout {
    uint64_t stream_bytes;
    uint64_t expanded_bytes;
};

int tr_xz_inspect(int fd, uint64_t file_size, uint64_t max_output, tr_codec_cancel cancel,
                  void *context, struct tr_xz_layout *layout);

#endif
