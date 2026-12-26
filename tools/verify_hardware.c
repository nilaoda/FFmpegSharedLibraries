/*
 * 在真实显卡上检查硬件解码与编码，不需要素材文件：
 *   1. 逐个打开硬件设备；
 *   2. 用软件编码器生成各种码流，硬件解码后与软件解码逐像素比较；
 *   3. 用各硬件编码器编码合成画面，软件解码后与原画面比较。
 * 没有对应显卡或驱动的项目记为不可用，不算失败；解码或编码结果错误时返回非零值。
 *
 * 参数：-v 显示 FFmpeg 的详细信息；/dev/dri/renderD129 等路径指定 VAAPI 使用的设备。
 */
#include <math.h>
#include <stdio.h>
#include <string.h>

#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/intreadwrite.h>
#include <libavutil/macros.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>
#include <libavutil/time.h>

#define FRAMES 60
#define FPS 25

typedef struct Clip {
    AVPacket *packets[FRAMES * 2];
    int count;
    int64_t bytes;
    double seconds;
    AVCodecParameters *parameters;
} Clip;

typedef struct Result {
    AVFrame *frames[FRAMES];
    int count;
    int hardware;
    double seconds;
} Result;

static const enum AVHWDeviceType device_types[] = {
    AV_HWDEVICE_TYPE_CUDA, AV_HWDEVICE_TYPE_VAAPI, AV_HWDEVICE_TYPE_QSV,
    AV_HWDEVICE_TYPE_D3D11VA, AV_HWDEVICE_TYPE_DXVA2, AV_HWDEVICE_TYPE_VIDEOTOOLBOX
};
static AVBufferRef *devices[FF_ARRAY_ELEMS(device_types)];
static int failures;

static const char *error_text(int error)
{
    static char text[AV_ERROR_MAX_STRING_SIZE];
    av_strerror(error, text, sizeof(text));
    return text;
}

static int sample_read(const AVFrame *frame, const AVComponentDescriptor *c, int x, int y)
{
    const uint8_t *p = frame->data[c->plane] + (ptrdiff_t)y * frame->linesize[c->plane] + x * c->step + c->offset;
    return c->depth > 8 ? (AV_RL16(p) >> c->shift) & ((1 << c->depth) - 1) : *p;
}

/* 画面含平滑渐变、细纹理和运动；隔行时两场取自不同时刻。 */
static AVFrame *make_frame(enum AVPixelFormat format, int width, int height, int index, int interlaced)
{
    const AVPixFmtDescriptor *desc = av_pix_fmt_desc_get(format);
    AVFrame *frame = av_frame_alloc();
    if (!frame)
        return NULL;
    frame->format = format;
    frame->width = width;
    frame->height = height;
    if (av_frame_get_buffer(frame, 0) < 0) {
        av_frame_free(&frame);
        return NULL;
    }
    for (int i = 0; i < 3; i++) {
        const AVComponentDescriptor *c = &desc->comp[i];
        int sx = i ? desc->log2_chroma_w : 0, sy = i ? desc->log2_chroma_h : 0;
        double horizontal[2][4096];
        for (int field = 0; field < 2; field++)
            for (int x = 0; x < width >> sx; x++)
                horizontal[field][x] = 50 * sin(((x << sx) + (index * 2 + field) * 2) / (i ? 97.0 : 53.0));
        for (int y = 0; y < height >> sy; y++) {
            int field = interlaced ? y & 1 : 0, time = index * 2 + field;
            uint8_t *row = frame->data[c->plane] + (ptrdiff_t)y * frame->linesize[c->plane] + c->offset;
            double vertical = 30 * sin(((y << sy) - time) / 41.0);
            for (int x = 0; x < width >> sx; x++, row += c->step) {
                int px = (x << sx) + time * 2;
                double value = 128 + vertical + horizontal[field][x] + (i ? 0 : ((px >> 3 ^ y >> 3) & 1) * 14);
                int sample = (int)(value * (1 << (c->depth - 8)));
                if (c->depth > 8)
                    AV_WL16(row, sample << c->shift);
                else
                    *row = sample;
            }
        }
    }
    frame->pts = index;
    frame->color_range = AVCOL_RANGE_MPEG;
    frame->color_primaries = AVCOL_PRI_BT709;
    frame->color_trc = AVCOL_TRC_BT709;
    frame->colorspace = AVCOL_SPC_BT709;
    if (interlaced)
        frame->flags |= AV_FRAME_FLAG_INTERLACED | AV_FRAME_FLAG_TOP_FIELD_FIRST;
    return frame;
}

/* 返回 PSNR；max_difference 为最大的单点差异，画面规格不一致时返回负数。 */
static double compare_frames(const AVFrame *a, const AVFrame *b, int *max_difference)
{
    const AVPixFmtDescriptor *da = av_pix_fmt_desc_get(a->format), *db = av_pix_fmt_desc_get(b->format);
    double sum = 0, count = 0;
    if (a->width != b->width || a->height != b->height || da->comp[0].depth != db->comp[0].depth ||
        da->log2_chroma_w != db->log2_chroma_w || da->log2_chroma_h != db->log2_chroma_h)
        return -1;
    for (int i = 0; i < 3; i++) {
        int width = a->width >> (i ? da->log2_chroma_w : 0), height = a->height >> (i ? da->log2_chroma_h : 0);
        for (int y = 0; y < height; y++)
            for (int x = 0; x < width; x++) {
                int difference = sample_read(a, &da->comp[i], x, y) - sample_read(b, &db->comp[i], x, y);
                sum += (double)difference * difference;
                *max_difference = FFMAX(*max_difference, FFABS(difference));
            }
        count += (double)width * height;
    }
    double peak = (1 << da->comp[0].depth) - 1;
    return sum ? 10 * log10(peak * peak * count / sum) : 100;
}

static void free_clip(Clip *clip)
{
    for (int i = 0; i < clip->count; i++)
        av_packet_free(&clip->packets[i]);
    avcodec_parameters_free(&clip->parameters);
    memset(clip, 0, sizeof(*clip));
}

static void free_result(Result *result)
{
    for (int i = 0; i < FRAMES; i++)
        av_frame_free(&result->frames[i]);
    memset(result, 0, sizeof(*result));
}

static AVBufferRef *find_device(enum AVHWDeviceType type)
{
    for (int i = 0; i < FF_ARRAY_ELEMS(device_types); i++)
        if (device_types[i] == type)
            return devices[i];
    return NULL;
}

/* 编码合成画面。VAAPI 编码器只接受显存画面，先上传；其他编码器直接接受内存画面。 */
static int encode(const char *name, enum AVPixelFormat format, int width, int height,
                  int interlaced, const char *options, Clip *clip)
{
    const AVCodec *codec = avcodec_find_encoder_by_name(name);
    AVCodecContext *encoder = codec ? avcodec_alloc_context3(codec) : NULL;
    AVBufferRef *pool = NULL;
    AVFrame *source = NULL, *upload = NULL;
    int ret = codec ? AVERROR(ENOMEM) : AVERROR_ENCODER_NOT_FOUND;
    int hardware_frames = strstr(name, "_vaapi") != NULL;
    int64_t started;

    memset(clip, 0, sizeof(*clip));
    if (!encoder)
        return ret;
    encoder->width = width;
    encoder->height = height;
    encoder->pix_fmt = format;
    encoder->time_base = (AVRational){1, FPS};
    encoder->framerate = (AVRational){FPS, 1};
    encoder->bit_rate = 20000000;
    encoder->gop_size = FPS;
    encoder->color_range = AVCOL_RANGE_MPEG;
    encoder->color_primaries = AVCOL_PRI_BT709;
    encoder->color_trc = AVCOL_TRC_BT709;
    encoder->colorspace = AVCOL_SPC_BT709;
    if (interlaced) {
        encoder->flags |= AV_CODEC_FLAG_INTERLACED_DCT | AV_CODEC_FLAG_INTERLACED_ME;
        encoder->field_order = AV_FIELD_TT;
    }
    if (options && (ret = av_set_options_string(encoder->priv_data, options, "=", ":")) < 0)
        goto end;
    if (hardware_frames) {
        AVBufferRef *device = find_device(AV_HWDEVICE_TYPE_VAAPI);
        ret = AVERROR(ENODEV);
        if (!device || !(pool = av_hwframe_ctx_alloc(device)))
            goto end;
        AVHWFramesContext *frames = (AVHWFramesContext *)pool->data;
        frames->format = AV_PIX_FMT_VAAPI;
        frames->sw_format = format;
        frames->width = width;
        frames->height = height;
        frames->initial_pool_size = 24;
        if ((ret = av_hwframe_ctx_init(pool)) < 0)
            goto end;
        encoder->pix_fmt = AV_PIX_FMT_VAAPI;
        encoder->hw_frames_ctx = av_buffer_ref(pool);
    }
    if ((ret = avcodec_open2(encoder, codec, NULL)) < 0)
        goto end;
    started = av_gettime_relative();
    for (int i = 0; i <= FRAMES; i++) {
        AVFrame *input = NULL;
        if (i < FRAMES) {
            int64_t paused = av_gettime_relative();
            ret = AVERROR(ENOMEM);
            if (!(source = make_frame(format, width, height, i, interlaced)))
                goto end;
            started += av_gettime_relative() - paused;
            input = source;
            if (hardware_frames) {
                if (!(upload = av_frame_alloc()))
                    goto end;
                if ((ret = av_hwframe_get_buffer(pool, upload, 0)) < 0 ||
                    (ret = av_hwframe_transfer_data(upload, source, 0)) < 0 ||
                    (ret = av_frame_copy_props(upload, source)) < 0)
                    goto end;
                input = upload;
            }
        }
        if ((ret = avcodec_send_frame(encoder, input)) < 0)
            goto end;
        av_frame_free(&source);
        av_frame_free(&upload);
        for (;;) {
            AVPacket *packet = av_packet_alloc();
            ret = packet ? avcodec_receive_packet(encoder, packet) : AVERROR(ENOMEM);
            if (ret < 0 || clip->count == FF_ARRAY_ELEMS(clip->packets)) {
                av_packet_free(&packet);
                break;
            }
            clip->bytes += packet->size;
            clip->packets[clip->count++] = packet;
        }
        if (ret != AVERROR(EAGAIN) && ret != AVERROR_EOF)
            goto end;
    }
    clip->seconds = (av_gettime_relative() - started) / 1e6;
    clip->parameters = avcodec_parameters_alloc();
    ret = clip->parameters ? avcodec_parameters_from_context(clip->parameters, encoder) : AVERROR(ENOMEM);
end:
    av_frame_free(&source);
    av_frame_free(&upload);
    av_buffer_unref(&pool);
    avcodec_free_context(&encoder);
    if (ret < 0)
        free_clip(clip);
    return ret;
}

static enum AVPixelFormat choose_format(AVCodecContext *decoder, const enum AVPixelFormat *formats)
{
    AVHWDeviceContext *device = decoder->hw_device_ctx ? (AVHWDeviceContext *)decoder->hw_device_ctx->data : NULL;
    for (int i = 0; device; i++) {
        const AVCodecHWConfig *config = avcodec_get_hw_config(decoder->codec, i);
        if (!config)
            break;
        if (config->device_type != device->type || !(config->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX))
            continue;
        for (const enum AVPixelFormat *format = formats; *format != AV_PIX_FMT_NONE; format++)
            if (*format == config->pix_fmt)
                return *format;
    }
    for (const enum AVPixelFormat *format = formats; *format != AV_PIX_FMT_NONE; format++)
        if (!(av_pix_fmt_desc_get(*format)->flags & AV_PIX_FMT_FLAG_HWACCEL))
            return *format;
    return AV_PIX_FMT_NONE;
}

/* 同一格式可能有多个解码器，硬件解码要选支持该设备的那一个。 */
static const AVCodec *find_decoder(enum AVCodecID id, AVBufferRef *device)
{
    const AVCodec *codec;
    void *position = NULL;
    while (device && (codec = av_codec_iterate(&position))) {
        const AVCodecHWConfig *config;
        if (codec->id != id || !av_codec_is_decoder(codec))
            continue;
        for (int i = 0; (config = avcodec_get_hw_config(codec, i)); i++)
            if (config->device_type == ((AVHWDeviceContext *)device->data)->type &&
                config->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX)
                return codec;
    }
    return avcodec_find_decoder(id);
}

static int decode(const Clip *clip, AVBufferRef *device, Result *result)
{
    const AVCodec *codec = find_decoder(clip->parameters->codec_id, device);
    AVCodecContext *decoder = codec ? avcodec_alloc_context3(codec) : NULL;
    AVFrame *frame = av_frame_alloc(), *memory = NULL;
    int ret = codec ? AVERROR(ENOMEM) : AVERROR_DECODER_NOT_FOUND;
    int64_t started = av_gettime_relative();

    memset(result, 0, sizeof(*result));
    if (!decoder || !frame || (ret = avcodec_parameters_to_context(decoder, clip->parameters)) < 0)
        goto end;
    decoder->pkt_timebase = (AVRational){1, FPS};
    decoder->get_format = choose_format;
    decoder->thread_count = device ? 1 : 0;
    if (device)
        decoder->hw_device_ctx = av_buffer_ref(device);
    if ((ret = avcodec_open2(decoder, codec, NULL)) < 0)
        goto end;
    for (int i = 0; i <= clip->count; i++) {
        if ((ret = avcodec_send_packet(decoder, i < clip->count ? clip->packets[i] : NULL)) < 0)
            goto end;
        while ((ret = avcodec_receive_frame(decoder, frame)) >= 0) {
            int64_t index = frame->pts;
            if (frame->hw_frames_ctx) {
                ret = AVERROR(ENOMEM);
                if (!(memory = av_frame_alloc()) || (ret = av_hwframe_transfer_data(memory, frame, 0)) < 0)
                    goto end;
                memory->width = frame->width;
                memory->height = frame->height;
                result->hardware++;
            } else if (!(memory = av_frame_clone(frame))) {
                ret = AVERROR(ENOMEM);
                goto end;
            }
            av_frame_unref(frame);
            if (index < 0 || index >= FRAMES || result->frames[index]) {
                fprintf(stderr, "Unexpected timestamp %lld\n", (long long)index);
                ret = AVERROR_INVALIDDATA;
                goto end;
            }
            result->frames[index] = memory;
            memory = NULL;
            result->count++;
        }
        if (ret != AVERROR(EAGAIN) && ret != AVERROR_EOF)
            goto end;
    }
    ret = 0;
    result->seconds = (av_gettime_relative() - started) / 1e6;
end:
    av_frame_free(&memory);
    av_frame_free(&frame);
    avcodec_free_context(&decoder);
    if (ret < 0)
        free_result(result);
    return ret;
}

static void verify_decoding(void)
{
    static const struct {
        const char *label, *encoder, *options;
        enum AVPixelFormat format;
        int interlaced;
    } streams[] = {
        {"H.264", "libx264", "preset=veryfast", AV_PIX_FMT_YUV420P, 0},
        {"H.264 interlaced", "libx264", "preset=veryfast", AV_PIX_FMT_YUV420P, 1},
        {"HEVC", "libx265", "preset=ultrafast:x265-params=log-level=error", AV_PIX_FMT_YUV420P, 0},
        {"HEVC 10-bit", "libx265", "preset=ultrafast:x265-params=log-level=error", AV_PIX_FMT_YUV420P10, 0},
        {"MPEG-2", "mpeg2video", NULL, AV_PIX_FMT_YUV420P, 0},
        {"MPEG-2 interlaced", "mpeg2video", NULL, AV_PIX_FMT_YUV420P, 1},
        {"VP9", "libvpx-vp9", "deadline=realtime:cpu-used=8", AV_PIX_FMT_YUV420P, 0},
        {"AV1", "libaom-av1", "usage=realtime:cpu-used=8", AV_PIX_FMT_YUV420P, 0},
    };
    printf("\nHardware decoding (1920x1080, %d frames)\n", FRAMES);
    for (int s = 0; s < FF_ARRAY_ELEMS(streams); s++) {
        Clip clip;
        Result software;
        int ret = encode(streams[s].encoder, streams[s].format, 1920, 1080, streams[s].interlaced, streams[s].options, &clip);
        if (ret < 0) {
            printf("  %-18s cannot create test stream: %s\n", streams[s].label, error_text(ret));
            failures++;
            continue;
        }
        int software_ret = decode(&clip, NULL, &software);
        for (int d = 0; d < FF_ARRAY_ELEMS(device_types); d++) {
            Result hardware;
            int maximum = 0, mismatched = 0;
            double lowest = 100;
            if (!devices[d])
                continue;
            printf("  %-18s %-13s ", streams[s].label, av_hwdevice_get_type_name(device_types[d]));
            ret = decode(&clip, devices[d], &hardware);
            if (ret < 0 || !hardware.hardware) {
                printf("not supported%s%s\n", ret < 0 ? ": " : "", ret < 0 ? error_text(ret) : "");
                free_result(&hardware);
                continue;
            }
            for (int i = 0; i < FRAMES; i++) {
                AVFrame *reference = software_ret < 0 ? make_frame(streams[s].format, 1920, 1080, i, streams[s].interlaced)
                                                      : av_frame_clone(software.frames[i]);
                double psnr = hardware.frames[i] && reference ? compare_frames(reference, hardware.frames[i], &maximum) : -1;
                if (psnr < 0)
                    mismatched++;
                else
                    lowest = FFMIN(lowest, psnr);
                av_frame_free(&reference);
            }
            /* MPEG-2 标准允许反变换有舍入差异，并会在预测帧之间累积；其余格式只允许输出时转换像素格式的舍入差异。 */
            int correct = !mismatched && hardware.count == FRAMES && hardware.hardware == FRAMES &&
                          (software_ret < 0 ? lowest > 30 : clip.parameters->codec_id == AV_CODEC_ID_MPEG2VIDEO ? lowest > 45 : maximum <= 2);
            failures += !correct;
            printf("%s  %d/%d frames, %s, max difference %d, lowest PSNR %.1f dB, %.0f fps\n", correct ? "ok" : "WRONG",
                   hardware.hardware, FRAMES, software_ret < 0 ? "against the source" : maximum ? "close to software" : "identical to software",
                   maximum, lowest, hardware.count / hardware.seconds);
            free_result(&hardware);
        }
        free_result(&software);
        free_clip(&clip);
    }
}

static void verify_encoding(void)
{
    static const char *const vendors[] = {"nvenc", "qsv", "amf", "mf", "vaapi", "videotoolbox"};
    static const struct {
        const char *codec;
        enum AVPixelFormat format;
        int interlaced;
    } modes[] = {
        {"h264", AV_PIX_FMT_NV12, 0}, {"h264", AV_PIX_FMT_NV12, 1}, {"hevc", AV_PIX_FMT_NV12, 0},
        {"hevc", AV_PIX_FMT_P010, 0}, {"av1", AV_PIX_FMT_NV12, 0}, {"av1", AV_PIX_FMT_P010, 0},
        {"prores", AV_PIX_FMT_P210, 0},
    };
    printf("\nHardware encoding (1920x1080, %d frames)\n", FRAMES);
    for (int v = 0; v < FF_ARRAY_ELEMS(vendors); v++)
        for (int m = 0; m < FF_ARRAY_ELEMS(modes); m++) {
            char name[64];
            Clip clip;
            Result decoded;
            int maximum = 0, mismatched = 0;
            double lowest = 100;
            snprintf(name, sizeof(name), "%s_%s", modes[m].codec, vendors[v]);
            if (!avcodec_find_encoder_by_name(name))
                continue;
            printf("  %-20s %-6s%-12s", name, av_get_pix_fmt_name(modes[m].format), modes[m].interlaced ? " interlaced" : "");
            /* Media Foundation 默认选用系统的软件编码器，这里只检查硬件。 */
            int ret = encode(name, modes[m].format, 1920, 1080, modes[m].interlaced,
                             !strcmp(vendors[v], "mf") ? "hw_encoding=1" : NULL, &clip);
            if (ret < 0) {
                printf("not available: %s\n", error_text(ret));
                continue;
            }
            ret = decode(&clip, NULL, &decoded);
            for (int d = 0; ret < 0 && d < FF_ARRAY_ELEMS(device_types); d++)
                if (devices[d])
                    ret = decode(&clip, devices[d], &decoded);
            for (int i = 0; ret >= 0 && i < FRAMES; i++) {
                AVFrame *source = make_frame(modes[m].format, 1920, 1080, i, modes[m].interlaced);
                double psnr = decoded.frames[i] && source ? compare_frames(source, decoded.frames[i], &maximum) : -1;
                if (psnr < 0)
                    mismatched++;
                else
                    lowest = FFMIN(lowest, psnr);
                av_frame_free(&source);
            }
            int correct = ret >= 0 && !mismatched && decoded.count == FRAMES && lowest > 30;
            failures += !correct;
            if (ret < 0)
                printf("WRONG  %d packets cannot be decoded: %s\n", clip.count, error_text(ret));
            else
                printf("%s  %d frames, %.1f Mbps, lowest PSNR %.1f dB, %.0f fps%s\n", correct ? "ok" : "WRONG", decoded.count,
                       clip.bytes * 8.0 * FPS / FRAMES / 1e6, lowest, FRAMES / clip.seconds,
                       modes[m].interlaced && decoded.frames[0] ?
                       (decoded.frames[0]->flags & AV_FRAME_FLAG_INTERLACED ? ", interlaced kept" : ", encoded as progressive") : "");
            free_result(&decoded);
            free_clip(&clip);
        }
}

int main(int argc, char **argv)
{
    const char *vaapi_device = NULL;
    setvbuf(stdout, NULL, _IONBF, 0);
    av_log_set_level(AV_LOG_FATAL);
    for (int i = 1; i < argc; i++)
        if (!strcmp(argv[i], "-v"))
            av_log_set_level(AV_LOG_VERBOSE);
        else
            vaapi_device = argv[i];
    printf("Hardware devices\n");
    for (int i = 0; i < FF_ARRAY_ELEMS(device_types); i++) {
        int ret = av_hwdevice_ctx_create(&devices[i], device_types[i],
                                         device_types[i] == AV_HWDEVICE_TYPE_VAAPI ? vaapi_device : NULL, NULL, 0);
        printf("  %-13s %s\n", av_hwdevice_get_type_name(device_types[i]), ret < 0 ? error_text(ret) : "available");
    }
    verify_decoding();
    verify_encoding();
    for (int i = 0; i < FF_ARRAY_ELEMS(device_types); i++)
        av_buffer_unref(&devices[i]);
    printf("\n%d failed\n", failures);
    return failures != 0;
}
