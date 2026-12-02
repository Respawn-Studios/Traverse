#include "GzipEncoder.h"
#include "ArchiveEncoderPump.h"
#include <string.h>

struct tr_gzip_encoder {
    tr_encoder_state state;
    z_stream stream;
    gz_header header;
    uint8_t *header_storage;
};

static void tr_end(void *codec) {
    tr_gzip_encoder *encoder = codec;
    tr_encoder_state *state = &encoder->state;
    if (state->initialized) {
        int status = deflateEnd(&encoder->stream);
        state->initialized = false;
        if (status != Z_OK && state->result.status == TR_CODEC_OK) state->result.status = TR_CODEC_INTERNAL;
    }
    tr_release(&state->heap, encoder->header_storage);
    encoder->header_storage = NULL;
    tr_encoder_check_heap(state);
}
static int tr_header_valid(const tr_gzip_header *h) {
    if(!h)return 1;
    if(h->text>1 || h->has_extra>1 || h->has_name>1 || h->has_comment>1 || h->header_crc>1 ||
       h->extra_count>65535 || (!h->has_extra && h->extra_count) || (!h->has_name && h->name_count) ||
       (!h->has_comment && h->comment_count) || (h->extra_count && !h->extra) ||
       (h->name_count && !h->name) || (h->comment_count && !h->comment))return 0;
    uint64_t total=10+(h->has_extra ? 2+(uint64_t)h->extra_count:0)+
        (h->has_name ? 1+(uint64_t)h->name_count:0)+(h->has_comment ? 1+(uint64_t)h->comment_count:0)+2*h->header_crc;
    if(total>65536)return 0;
    return !(h->name_count && memchr(h->name,0,h->name_count)) &&
           !(h->comment_count && memchr(h->comment,0,h->comment_count));
}
static int tr_copy_header(tr_gzip_encoder *e,const tr_gzip_header *h) {
    if(!h)return 1;
    uint64_t total=(h->has_extra ? (h->extra_count ? (uint64_t)h->extra_count:1):0)+
        (h->has_name ? (uint64_t)h->name_count+1:0)+(h->has_comment ? (uint64_t)h->comment_count+1:0);
    if(total>65536)return 0;
    uint8_t *cursor=tr_allocate(&e->state.heap,1,total ? (uInt)total:1);
    if(!cursor)return 0;
    e->header_storage=cursor;
    if(h->has_extra) {
        e->header.extra=cursor;e->header.extra_len=h->extra_count;
        if(h->extra_count)memcpy(cursor,h->extra,h->extra_count);
        cursor+=h->extra_count ? h->extra_count:1;
    }
    if(h->has_name) {
        e->header.name=cursor;if(h->name_count)memcpy(cursor,h->name,h->name_count);
        cursor+=h->name_count+1;
    }
    if(h->has_comment) {
        e->header.comment=cursor;if(h->comment_count)memcpy(cursor,h->comment,h->comment_count);
    }
    e->header.time=h->modification_time;e->header.os=h->operating_system;
    e->header.text=h->text;e->header.hcrc=h->header_crc;return 1;
}
tr_gzip_encoder *tr_gzip_encoder_create(uint64_t max_input,uint64_t max_output,int32_t level,const tr_gzip_header *header,
    tr_codec_cancel cancel,tr_codec_consume consume,void *context,tr_codec_result *result) {
    if(!result)return NULL;
    *result = tr_invalid_encoder();
    if(!tr_encoder_budgets_valid(max_input,max_output) ||
       level<0 || level>9 || !consume || !tr_header_valid(header))return NULL;
    if(cancel && cancel(context)){result->status=TR_CODEC_CANCELLED;return NULL;}
    tr_gzip_encoder *encoder=calloc(1,sizeof(*encoder));
    if(!encoder){result->status=TR_CODEC_MEMORY_LIMIT;return NULL;}
    tr_encoder_state *state = &encoder->state;
    state->maximum_input=max_input;state->maximum_output=max_output;
    state->cancel=cancel;state->consume=consume;state->context=context;
    state->heap.limit=TR_GZIP_HEAP_LIMIT;
    if(!tr_copy_header(encoder,header)) {
        state->result.status=TR_CODEC_MEMORY_LIMIT;tr_end(encoder);
        *result=tr_encoder_result(state);free(encoder);return NULL;
    }
    encoder->stream.zalloc=tr_allocate;encoder->stream.zfree=tr_release;encoder->stream.opaque=&state->heap;
    int status=deflateInit2(&encoder->stream,level,Z_DEFLATED,15+16,8,Z_DEFAULT_STRATEGY);
    if(status!=Z_OK) {
        state->result.status=status==Z_MEM_ERROR ? TR_CODEC_MEMORY_LIMIT:TR_CODEC_INTERNAL;
        if(encoder->stream.state) state->initialized=true;
        tr_end(encoder);
        *result=tr_encoder_result(state);free(encoder);return NULL;
    }
    state->initialized=true;
    if(header) {
        /* zlib retains this address until emission. It must live with the
         * encoder, never on this function's stack or in a Swift temporary. */
        if(deflateSetHeader(&encoder->stream,&encoder->header)!=Z_OK) {
            state->result.status=TR_CODEC_INTERNAL;tr_end(encoder);
            *result=tr_encoder_result(state);free(encoder);return NULL;
        }
    }
    *result=tr_encoder_result(state);return encoder;
}

static tr_encoder_step tr_encode_gzip(void *codec, const uint8_t *bytes, uint32_t count,
                                     uint8_t *output, uint32_t capacity, bool finish) {
    tr_gzip_encoder *encoder = codec;
    z_stream *stream = &encoder->stream;
    stream->next_in = (Bytef *)bytes;
    stream->avail_in = count;
    stream->next_out = output;
    stream->avail_out = capacity;
    int status = deflate(stream, finish ? Z_FINISH : Z_NO_FLUSH);
    stream->next_in = NULL;
    stream->next_out = NULL;
    return (tr_encoder_step){
        .status = (status == Z_OK || status == Z_STREAM_END) ? TR_CODEC_OK
            : status == Z_MEM_ERROR ? TR_CODEC_MEMORY_LIMIT : TR_CODEC_INTERNAL,
        .consumed = count - stream->avail_in, .produced = capacity - stream->avail_out,
        .finished = status == Z_STREAM_END,
        .total_consumed = stream->total_in, .total_written = stream->total_out,
    };
}

tr_codec_result tr_gzip_encoder_write(tr_gzip_encoder *encoder, const uint8_t *bytes, uint32_t count) {
    return tr_encoder_run(encoder ? &encoder->state : NULL, encoder, tr_encode_gzip, tr_end, bytes, count, false);
}

tr_codec_result tr_gzip_encoder_finish(tr_gzip_encoder *encoder) {
    return tr_encoder_run(encoder ? &encoder->state : NULL, encoder, tr_encode_gzip, tr_end, NULL, 0, true);
}

tr_codec_result tr_gzip_encoder_destroy(tr_gzip_encoder *encoder) {
    return tr_encoder_destroy(encoder ? &encoder->state : NULL, encoder, tr_end);
}
