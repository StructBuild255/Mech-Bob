#ifndef BOB_SPEECH_SHIM_H
#define BOB_SPEECH_SHIM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ============================================================================
 * Mech-Bob v0.1.0 — Goldmont SSE4.2 C Speech & Codec Shim
 * Compiled strictly with:
 *   -march=goldmont -msse4.2 -mno-avx -mno-avx2 -mno-fma -mno-bmi -mno-bmi2 -mno-lzcnt
 * Wraps:
 *   1. PocketSphinx 3-Gear Finite-State JSGF & Phonetic Recognizer (16 kHz)
 *   2. eSpeak-NG Synchronous PCM Synthesizer + Resampler (16 kHz / 48 kHz)
 *   3. Opus 20 ms VoIP Packet Encoder / Decoder
 * ============================================================================ */

typedef struct BobAsrEngine BobAsrEngine;

enum {
    BOB_GEAR_0_WAKE_HALT = 0,
    BOB_GEAR_1_SHOP_JSGF = 1,
    BOB_GEAR_2_PHONETIC  = 2
};

BobAsrEngine* bob_asr_create(const char* hmm_dir, const char* dict_path, const char* phone_lm_path);
void          bob_asr_destroy(BobAsrEngine* eng);

int  bob_asr_set_gear_jsgf(BobAsrEngine* eng, int gear_id, const char* jsgf_text);
int  bob_asr_switch_gear(BobAsrEngine* eng, int gear_id);
int  bob_asr_get_gear(const BobAsrEngine* eng);
int  bob_asr_has_word(BobAsrEngine* eng, const char* word);
int  bob_asr_add_word(BobAsrEngine* eng, const char* word, const char* phones, int update);
int  bob_asr_verify_dict_log_clean(const char* hmm_dir, const char* dict_path);

int  bob_asr_decode_utt(
    BobAsrEngine* eng,
    const int16_t* pcm16_16k,
    size_t num_samples,
    char* out_hyp,
    size_t out_cap,
    int32_t* out_score
);

/* Persistent Warm Offline Piper Neural TTS Worker (alan / ryan, zero espeak waveform audio) */
int         bob_tts_init(void);
int         bob_tts_set_voice(const char* voice_id);
const char* bob_tts_get_voice(void);
int         bob_tts_warmup(const char* voice_id);
void        bob_tts_shutdown(void);

int  bob_tts_render_pcm16(
    const char* text,
    int is_final_prosody,
    int target_rate_hz,
    int trim_silence,
    int16_t* out_pcm,
    size_t max_samples
);

int  bob_tts_render_pcm16_voice(
    const char* voice_id,
    const char* text,
    int is_final_prosody,
    int target_rate_hz,
    int trim_silence,
    int16_t* out_pcm,
    size_t max_samples
);

/* Opus 20 ms framing helpers for Phrase Vault storage & verification */
int  bob_opus_encode_stream(
    const int16_t* pcm16,
    size_t num_samples,
    int sample_rate_hz,
    uint8_t* out_blob,
    size_t max_blob_bytes
);

int  bob_opus_decode_stream(
    const uint8_t* blob,
    size_t blob_bytes,
    int sample_rate_hz,
    int16_t* out_pcm,
    size_t max_samples
);

/* Linux process affinity, RSS & host OS telemetry helpers */
typedef struct BobHostMetrics {
    long   bob_rss_kb;
    long   mem_total_mb;
    long   mem_avail_mb;
    long   mem_used_mb;
    long   uptime_sec;
    double load_1m;
    double load_5m;
    double load_15m;
    double disk_total_gb;
    double disk_free_gb;
    double disk_used_pct;
    int    cpu_cores;
    char   cpu_model[80];
    char   lan_iface[24];
    char   lan_ipv4[24];
} BobHostMetrics;

int  bob_pin_housekeeping_cpu(int cpu_id, int nice_val);
long bob_get_rss_kb(void);
void bob_read_host_metrics(BobHostMetrics* out_m, const char* ecat_iface);

/* Kernel-verified AF_UNIX /run/mech-bob/auth.sock + SO_PEERCRED helpers */
int  bob_unix_listen(const char* sock_path, unsigned int mode);
int  bob_unix_accept_peercred(int listen_fd, int* out_client_fd, int* out_pid, unsigned int* out_uid, unsigned int* out_gid);
int  bob_unix_connect(const char* sock_path);
int  bob_uid_in_authorized_group(unsigned int uid, unsigned int primary_gid);

#ifdef __cplusplus
}
#endif

#endif /* BOB_SPEECH_SHIM_H */
