#ifndef TRAVERSE_XZ_DECODER_H
#define TRAVERSE_XZ_DECODER_H

#include "ArchiveCodec.h"

tr_codec_result tr_xz_expand_fd(int input, int output, uint64_t max_input, uint64_t max_output,
                               tr_codec_cancel cancel, void *context);
tr_codec_result tr_xz_consume_fd(int input, uint64_t max_input, uint64_t max_output, uint32_t max_members,
                               tr_codec_cancel cancel, tr_codec_consume consume, void *context);

#endif
