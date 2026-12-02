#ifndef TRAVERSE_ARCHIVE_ENCODER_PUMP_H
#define TRAVERSE_ARCHIVE_ENCODER_PUMP_H

#include "ArchiveCodec.h"
#include "CodecMemory.h"
#include <errno.h>
#include <stdbool.h>

#define TR_ARCHIVE_MAXIMUM_BYTES (UINT64_C(512) << 20)
#define TR_ENCODER_CHUNK_BYTES 65536u

typedef struct tr_encoder_state {
    tr_heap heap;
    tr_codec_result result;
    uint64_t maximum_input, maximum_output;
    tr_codec_cancel cancel;
    tr_codec_consume consume;
    void *context;
    bool initialized, finished, busy;
} tr_encoder_state;

typedef struct tr_encoder_step {
    enum tr_codec_status status;
    uint32_t consumed, produced;
    bool finished;
    uint64_t total_consumed, total_written;
} tr_encoder_step;

/* A codec step borrows the input and output slices only for the call. */
typedef tr_encoder_step (*tr_encode_slice)(void *codec, const uint8_t *input,
    uint32_t input_count, uint8_t *output, uint32_t output_capacity, bool finish);
typedef void (*tr_finish_encoder)(void *codec);

static tr_codec_result tr_encoder_result(const tr_encoder_state *state) {
    tr_codec_result result = state->result;
    result.heap_peak_bytes = state->heap.peak;
    result.heap_remaining_bytes = state->heap.active;
    result.allocations = state->heap.allocations;
    return result;
}

static tr_codec_result tr_invalid_encoder(void) {
    return (tr_codec_result){.status = TR_CODEC_INVALID_INPUT};
}

static bool tr_encoder_budgets_valid(uint64_t maximum_input, uint64_t maximum_output) {
    return maximum_input > 0 && maximum_input <= TR_ARCHIVE_MAXIMUM_BYTES
        && maximum_output > 0 && maximum_output <= TR_ARCHIVE_MAXIMUM_BYTES;
}

static void tr_encoder_check_heap(tr_encoder_state *state) {
    if (state->heap.active || state->heap.invalid) state->result.status = TR_CODEC_INTERNAL;
}

static tr_codec_result tr_encoder_run(tr_encoder_state *state, void *codec,
    tr_encode_slice encode_slice, tr_finish_encoder end,
    const uint8_t *bytes, uint32_t count, bool finish) {
    if (!state || state->busy || state->finished) return tr_invalid_encoder();
    if (!finish && count == 0) return tr_encoder_result(state);
    if (state->result.status != TR_CODEC_OK) return tr_encoder_result(state);
    if (!state->initialized || count > TR_ENCODER_CHUNK_BYTES || (count && !bytes))
        return tr_invalid_encoder();
    if (count > state->maximum_input - state->result.read_bytes) {
        state->result.status = TR_CODEC_QUOTA;
        return tr_encoder_result(state);
    }

    state->busy = true;
    state->result.read_bytes += count;
    uint32_t offset = 0;
    uint8_t output[TR_ENCODER_CHUNK_BYTES];
    do {
        if (state->cancel && state->cancel(state->context)) {
            state->result.status = TR_CODEC_CANCELLED;
            break;
        }
        tr_encoder_step step = encode_slice(codec, bytes ? bytes + offset : NULL, count - offset,
                                            output, sizeof(output), finish);
        if (step.consumed > count - offset || step.produced > sizeof(output)) {
            state->result.status = TR_CODEC_INTERNAL;
            break;
        }
        offset += step.consumed;
        state->result.consumed_bytes += step.consumed;
        if (step.status != TR_CODEC_OK) {
            state->result.status = step.status;
            break;
        }
        if (step.produced > state->maximum_output - state->result.written_bytes) {
            state->result.status = TR_CODEC_QUOTA;
            break;
        }
        if (step.produced && !state->consume(state->context, output, step.produced)) {
            state->result.status = TR_CODEC_IO;
            state->result.system_error = EIO;
            break;
        }
        state->result.written_bytes += step.produced;
        if (step.finished) {
            if (!finish || offset != count || step.total_consumed != state->result.consumed_bytes
                || step.total_written != state->result.written_bytes) {
                state->result.status = TR_CODEC_INTERNAL;
                break;
            }
            state->finished = true;
            state->result.members = 1;
            break;
        }
        if (step.consumed == 0 && step.produced == 0) {
            state->result.status = TR_CODEC_INTERNAL;
            break;
        }
    } while (finish || offset < count);
    state->busy = false;
    if (finish) end(codec);
    return tr_encoder_result(state);
}

static tr_codec_result tr_encoder_destroy(tr_encoder_state *state, void *codec, tr_finish_encoder end) {
    if (!state || state->busy) return tr_invalid_encoder();
    if (state->result.status == TR_CODEC_OK && !state->finished) state->result.status = TR_CODEC_CANCELLED;
    end(codec);
    tr_codec_result result = tr_encoder_result(state);
    free(codec);
    return result;
}

#endif
