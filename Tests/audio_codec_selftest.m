//
//  audio_codec_selftest.m
//  VeilRD — 音频编解码自检（M4.2）
//
//  端到端验证「PCM → AAC-ELD 编码 → 'A' 打包/解包 → AAC 解码 → PCM」：
//  合成 440Hz 正弦（0.5s，48k 立体声 float32），逐 10ms 帧编码，
//  断言包长/序号/时间戳、解码帧数与能量保真。不建链、不碰音频设备（解码不需要）。
//

#import <Foundation/Foundation.h>
#import <math.h>
#import "M1AudioEncoder.h"
#import "M1AudioDecoder.h"
#import "ProtocolCodec.h"

static int gPass = 0, gFail = 0;
static void OK(BOOL cond, const char *name) {
    if (cond) { gPass++; printf("[PASS] %s\n", name); }
    else { gFail++; printf("[FAIL] %s\n", name); }
}

int main(void) {
    @autoreleasepool {
        const uint32_t SR = 48000, CH = 2, FPP = 480;
        const uint64_t BASE_US = 1700000000000000ULL;
        const uint32_t chunks = 50;                    // 0.5s
        const double amp = 0.30, freq = 440.0;

        M1AudioEncoder *enc = [[M1AudioEncoder alloc] initWithSampleRate:SR channels:CH];
        NSError *err = nil;
        BOOL prepared = [enc prepareWithError:&err];
        OK(prepared, "encoder-prepared");
        if (!prepared) {
            printf("encoder error: %s\n", err.localizedDescription.UTF8String ?: "unknown");
            return 1;
        }
        OK(enc.codec == P1AudioCodecAACELD, "encoder-codec-eld");
        OK(enc.framesPerPacket == FPP, "encoder-480-frames-per-packet");

        M1AudioDecoder *dec = [[M1AudioDecoder alloc] initWithCodec:enc.codec
                                                          sampleRate:SR channels:CH];
        OK([dec prepareWithError:&err], "decoder-prepared");

        __block uint32_t packets = 0;
        __block uint32_t minLen = UINT32_MAX, maxLen = 0;
        __block BOOL seqOK = YES, tsOK = YES, unpackOK = YES;
        __block double sumSquares = 0.0;
        __block uint64_t decodedFrames = 0;
        __block uint32_t expectSeq = 0;
        __block uint64_t expectTs = BASE_US;

        for (uint32_t c = 0; c < chunks; c++) {
            NSMutableData *pcm = [NSMutableData dataWithLength:FPP * CH * 4];
            float *dst = pcm.mutableBytes;
            for (uint32_t i = 0; i < FPP; i++) {
                float s = (float)(amp * sin(2.0 * M_PI * freq *
                                            (double)(c * FPP + i) / (double)SR));
                dst[i * CH + 0] = s;
                dst[i * CH + 1] = s;
            }
            NSArray<NSDictionary<NSString *, id> *> *out =
                [enc encodeInterleavedPCM:pcm frames:FPP
                               startTsUs:BASE_US + (uint64_t)c * 10000ULL
                                    error:&err];
            if (!out) {
                OK(NO, "encode-chunk");
                break;
            }
            for (NSDictionary *pkt in out) {
                NSData *aac = pkt[@"data"];
                packets += 1;
                minLen = MIN(minLen, (uint32_t)aac.length);
                maxLen = MAX(maxLen, (uint32_t)aac.length);
                if ([pkt[@"seq"] unsignedIntValue] != expectSeq) seqOK = NO;
                if ([pkt[@"tsUs"] unsignedLongLongValue] != expectTs) tsOK = NO;
                expectSeq += 1;
                expectTs += 10000;

                P1AudioPacket hdr = {
                    .codec = (uint8_t)enc.codec, .flags = 0,
                    .seq = [pkt[@"seq"] unsignedIntValue],
                    .tsUs = [pkt[@"tsUs"] unsignedLongLongValue],
                };
                NSData *datagram = P1PackAudioPacket(hdr, aac, NULL);
                P1AudioPacket got = {0};
                NSData *gotPayload = nil;
                if (!datagram || !P1UnpackAudioPacket(datagram, &got, &gotPayload, NULL) ||
                    got.seq != hdr.seq || got.tsUs != hdr.tsUs ||
                    ![gotPayload isEqualToData:aac]) {
                    unpackOK = NO;
                    continue;
                }
                uint32_t frames = 0;
                NSData *outPCM = [dec decodePacket:gotPayload frames:&frames error:NULL];
                if (!outPCM || frames != FPP || outPCM.length != FPP * CH * 4) continue;
                decodedFrames += frames;
                const float *p = outPCM.bytes;
                for (uint32_t i = 0; i < frames * CH; i++) sumSquares += (double)p[i] * p[i];
            }
        }

        OK(packets >= chunks - 2, "encode-packet-count");   // 允许编码器预热丢 1–2 帧
        OK(seqOK, "encode-seq-monotonic");
        OK(tsOK, "encode-ts-10ms-cadence");
        OK(minLen >= 16 && maxLen < (uint32_t)P1AudioMaxDatagramBytes - 16,
           "encode-packet-sizes-in-range");
        OK(unpackOK, "audio-datagram-roundtrip");
        OK(decodedFrames >= (uint64_t)(chunks - 2) * FPP, "decode-frame-count");

        double rms = decodedFrames > 0 ? sqrt(sumSquares / (double)(decodedFrames * CH)) : 0.0;
        // 编码有损：正弦 0.3 幅值的 RMS 理论 0.212，留宽裕区间。
        OK(rms > 0.10 && rms < 0.40, "decode-energy-preserved");
        printf("音频编解码：packets=%u sizes=%u..%u decodedFrames=%llu rms=%.3f "
               "encoderFailures=%llu decoderFailures=%llu\n",
               packets, minLen, maxLen, decodedFrames, rms,
               enc.encodeFailures, dec.decodeFailures);
        OK(enc.encodeFailures == 0 && dec.decodeFailures == 0, "no-codec-failures");

        // 拒绝路径（PROTOCOL §4.2 / SECURITY G4）：未知 codec、载荷超 1164B。
        P1AudioPacket badCodec = { .codec = 9, .flags = 0, .seq = 1, .tsUs = BASE_US };
        uint8_t tone[4] = { 0xDE, 0xAD, 0xBE, 0xEF };
        OK(P1PackAudioPacket(badCodec, [NSData dataWithBytes:tone length:4], NULL) == nil,
           "pack-reject-unknown-codec");
        P1AudioPacket okCodec = { .codec = P1AudioCodecAACELD, .flags = 0, .seq = 1, .tsUs = BASE_US };
        NSMutableData *oversize = [NSMutableData dataWithLength:P1AudioMaxDatagramBytes];
        OK(P1PackAudioPacket(okCodec, oversize, NULL) == nil, "pack-reject-oversize");
        NSData *truncated = [NSData dataWithBytes:tone length:4];
        P1AudioPacket ignored = {0};
        NSData *ignoredPayload = nil;
        OK(!P1UnpackAudioPacket(truncated, &ignored, &ignoredPayload, NULL),
           "unpack-reject-truncated");

        printf("audio_codec_selftest: %d passed, %d failed\n", gPass, gFail);
        return gFail == 0 ? 0 : 1;
    }
}
