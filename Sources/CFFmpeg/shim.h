#pragma once
#include <libavformat/avformat.h>
#include <libavformat/avio.h>
#include <libavcodec/avcodec.h>
#include <libavcodec/bsf.h>
#include <libavfilter/avfilter.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavutil/avutil.h>
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_videotoolbox.h>
#include <libavutil/mastering_display_metadata.h>
#include <libavutil/hdr_dynamic_metadata.h>
#include <libavutil/dovi_meta.h>
#include <libavutil/replaygain.h>
#include <libavutil/channel_layout.h>
#include <libavutil/audio_fifo.h>
#include <libavutil/display.h>
#include <libavutil/error.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
#include <libbluray/bluray.h>
#include <libbluray/overlay.h>
#include <libbluray/keys.h>
#include <libbluray/player_settings.h>
#include <udfread/udfread.h>
#include <udfread/blockinput.h>

typedef struct FFUdfBlockInput {
    udfread_block_input callbacks;
    void *opaque;
} FFUdfBlockInput;


// Swift cannot import function-like macros; expose helpers.
static inline int ff_averror(int e) { return AVERROR(e); }
static inline int ff_averror_eof(void) { return AVERROR_EOF; }
static inline int64_t ff_nopts(void) { return AV_NOPTS_VALUE; }
static inline AVRational ff_time_base_q(void) { return AV_TIME_BASE_Q; }
