#include "Bzip2Encoder.h"
#include "ArchiveEncoderPump.h"
#include <bzlib.h>

struct tr_bzip2_encoder {
    tr_encoder_state state;
    bz_stream stream;
};

static void tr_end(void *codec) {
    tr_bzip2_encoder *encoder = codec;
    tr_encoder_state *state = &encoder->state;
    if (state->initialized) {
        int status = BZ2_bzCompressEnd(&encoder->stream);
        state->initialized = false;
        if (status != BZ_OK && state->result.status == TR_CODEC_OK) {
            state->result.status = TR_CODEC_INTERNAL;
        }
    }
    tr_encoder_check_heap(state);
}

tr_bzip2_encoder *tr_bzip2_encoder_create(uint64_t max_input, uint64_t max_output, int32_t block_size,
    tr_codec_cancel cancel, tr_codec_consume consume, void *context, tr_codec_result *result) {
    if (!result) return NULL;
    *result = tr_invalid_encoder();
    if (!tr_encoder_budgets_valid(max_input, max_output) || block_size < 1 || block_size > 9 || !consume)
        return NULL;
    if (cancel && cancel(context)) {
        result->status = TR_CODEC_CANCELLED;
        return NULL;
    }

    tr_bzip2_encoder *encoder = calloc(1, sizeof(*encoder));
    if (!encoder) {
        result->status = TR_CODEC_MEMORY_LIMIT;
        return NULL;
    }
    tr_encoder_state *state = &encoder->state;
    state->maximum_input = max_input;
    state->maximum_output = max_output;
    state->cancel = cancel;
    state->consume = consume;
    state->context = context;
    state->heap.limit = UINT64_C(8) << 20;
    encoder->stream.bzalloc = tr_bz_allocate;
    encoder->stream.bzfree = tr_release;
    encoder->stream.opaque = &state->heap;

    int status = BZ2_bzCompressInit(&encoder->stream, block_size, 0, 30);
    if (status != BZ_OK) {
        state->result.status = status == BZ_MEM_ERROR ? TR_CODEC_MEMORY_LIMIT : TR_CODEC_INTERNAL;
        state->initialized = encoder->stream.state != NULL;
        tr_end(encoder);
        *result = tr_encoder_result(state);
        free(encoder);
        return NULL;
    }
    state->initialized = true;
    *result = tr_encoder_result(state);
    return encoder;
}

static tr_encoder_step tr_encode_bzip2(void *codec, const uint8_t *bytes, uint32_t count,
                                      uint8_t *output, uint32_t capacity, bool finish) {
    tr_bzip2_encoder *encoder = codec;
    bz_stream *stream = &encoder->stream;
    stream->next_in = (char *)bytes;
    stream->avail_in = count;
    stream->next_out = (char *)output;
    stream->avail_out = capacity;
    int status = BZ2_bzCompress(stream, finish ? BZ_FINISH : BZ_RUN);
    bool succeeded = finish ? status == BZ_FINISH_OK || status == BZ_STREAM_END : status == BZ_RUN_OK;
    stream->next_in = NULL;
    stream->next_out = NULL;
    return (tr_encoder_step){
        .status = succeeded ? TR_CODEC_OK : status == BZ_MEM_ERROR ? TR_CODEC_MEMORY_LIMIT : TR_CODEC_INTERNAL,
        .consumed = count - stream->avail_in, .produced = capacity - stream->avail_out,
        .finished = status == BZ_STREAM_END,
        .total_consumed = ((uint64_t)stream->total_in_hi32 << 32) | stream->total_in_lo32,
        .total_written = ((uint64_t)stream->total_out_hi32 << 32) | stream->total_out_lo32,
    };
}

tr_codec_result tr_bzip2_encoder_write(tr_bzip2_encoder *encoder, const uint8_t *bytes, uint32_t count) {
    return tr_encoder_run(encoder ? &encoder->state : NULL, encoder, tr_encode_bzip2, tr_end, bytes, count, false);
}

tr_codec_result tr_bzip2_encoder_finish(tr_bzip2_encoder *encoder) {
    return tr_encoder_run(encoder ? &encoder->state : NULL, encoder, tr_encode_bzip2, tr_end, NULL, 0, true);
}

tr_codec_result tr_bzip2_encoder_destroy(tr_bzip2_encoder *encoder) {
    return tr_encoder_destroy(encoder ? &encoder->state : NULL, encoder, tr_end);
}
