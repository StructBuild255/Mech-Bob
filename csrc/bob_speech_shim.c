#define _GNU_SOURCE
#include "bob_speech_shim.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <ifaddrs.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <pwd.h>
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/time.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

/* ----------------------------------------------------------------------------
 * Exact Debian Trixie C ABI declarations for:
 *   - libsphinxbase.so.3 & libpocketsphinx.so.3
 *   - libopus.so.0
 * (Zero direct espeak-ng waveform synthesis; audio synthesis runs exclusively
 *  through the persistent warm offline Piper Neural TTS worker!)
 * ---------------------------------------------------------------------------- */
typedef struct cmd_ln_s cmd_ln_t;
typedef struct arg_s arg_t;
typedef struct ps_decoder_s ps_decoder_t;

extern const arg_t* ps_args(void);
extern cmd_ln_t*    cmd_ln_init(cmd_ln_t* inout_cmdln, const arg_t* defn, int32_t strict, ...);
extern int          cmd_ln_free_r(cmd_ln_t* cmdln);
extern ps_decoder_t* ps_init(cmd_ln_t* config);
extern int          ps_free(ps_decoder_t* ps);
extern int          ps_set_jsgf_string(ps_decoder_t* ps, const char* name, const char* jsgf_string);
extern int          ps_set_allphone_file(ps_decoder_t* ps, const char* name, const char* path);
extern int          ps_set_search(ps_decoder_t* ps, const char* name);
extern char*        ps_lookup_word(ps_decoder_t* ps, const char* word);
extern int          ps_add_word(ps_decoder_t* ps, const char* word, const char* phones, int update);
extern int          ps_start_utt(ps_decoder_t* ps);
extern int          ps_process_raw(ps_decoder_t* ps, const int16_t* data, size_t n_samples, int no_search, int full_utt);
extern int          ps_end_utt(ps_decoder_t* ps);
extern const char*  ps_get_hyp(ps_decoder_t* ps, int32_t* out_best_score);

/* Opus ABI */
typedef struct OpusEncoder OpusEncoder;
typedef struct OpusDecoder OpusDecoder;

#define BOB_OPUS_OK                     0
#define BOB_OPUS_APPLICATION_VOIP       2048
#define BOB_OPUS_SET_BITRATE_REQUEST    4002
#define BOB_OPUS_SET_COMPLEXITY_REQUEST 4010
#define BOB_OPUS_SET_SIGNAL_REQUEST     4024
#define BOB_OPUS_SIGNAL_VOICE           3001

extern OpusEncoder* opus_encoder_create(int32_t Fs, int channels, int application, int* error);
extern void         opus_encoder_destroy(OpusEncoder* st);
extern int32_t      opus_encode(OpusEncoder* st, const int16_t* pcm, int frame_size, uint8_t* data, int32_t max_data_bytes);
extern int          opus_encoder_ctl(OpusEncoder* st, int request, ...);

extern OpusDecoder* opus_decoder_create(int32_t Fs, int channels, int* error);
extern void         opus_decoder_destroy(OpusDecoder* st);
extern int          opus_decode(OpusDecoder* st, const uint8_t* data, int32_t len, int16_t* pcm, int frame_size, int decode_fec);

/* ----------------------------------------------------------------------------
 * 1. PocketSphinx 3-Gear ASR Wrapper
 * ---------------------------------------------------------------------------- */
struct BobAsrEngine {
    ps_decoder_t*   ps;
    cmd_ln_t*       cfg;
    int             current_gear;
    int             has_gear[3];
    pthread_mutex_t mtx;
};

static const char* gear_search_name(int gear_id) {
    switch (gear_id) {
        case BOB_GEAR_0_WAKE_HALT: return "gear0";
        case BOB_GEAR_1_SHOP_JSGF: return "gear1";
        case BOB_GEAR_2_PHONETIC:  return "gear2";
        default:                   return "gear0";
    }
}

BobAsrEngine* bob_asr_create(const char* hmm_dir, const char* dict_path, const char* phone_lm_path) {
    const char* hmm  = (hmm_dir && hmm_dir[0]) ? hmm_dir : "/usr/share/pocketsphinx/model/en-us/en-us";
    const char* dict = (dict_path && dict_path[0]) ? dict_path : "/usr/share/pocketsphinx/model/en-us/cmudict-en-us.dict";

    if (access(dict, R_OK) != 0) {
        return NULL;
    }

    BobAsrEngine* eng = (BobAsrEngine*)calloc(1, sizeof(BobAsrEngine));
    if (!eng) return NULL;
    pthread_mutex_init(&eng->mtx, NULL);

    /* Preserve the acoustic model's trained feat.params (130..6800 Hz, 25 mel bins, batch CMN) */
    eng->cfg = cmd_ln_init(
        NULL, ps_args(), 0,
        "-hmm", hmm,
        "-dict", dict,
        "-samprate", "16000",
        "-remove_noise", "yes",
        "-remove_dc", "yes",
        "-logfn", "/dev/null",
        NULL
    );
    if (!eng->cfg) {
        pthread_mutex_destroy(&eng->mtx);
        free(eng);
        return NULL;
    }

    eng->ps = ps_init(eng->cfg);
    if (!eng->ps) {
        cmd_ln_free_r(eng->cfg);
        pthread_mutex_destroy(&eng->mtx);
        free(eng);
        return NULL;
    }

    if (phone_lm_path && phone_lm_path[0] && access(phone_lm_path, R_OK) == 0) {
        if (ps_set_allphone_file(eng->ps, "gear2_phone", phone_lm_path) == 0) {
            eng->has_gear[BOB_GEAR_2_PHONETIC] = 1;
        }
    }

    eng->current_gear = BOB_GEAR_0_WAKE_HALT;
    return eng;
}

void bob_asr_destroy(BobAsrEngine* eng) {
    if (!eng) return;
    pthread_mutex_lock(&eng->mtx);
    if (eng->ps) {
        ps_free(eng->ps);
        eng->ps = NULL;
    }
    if (eng->cfg) {
        cmd_ln_free_r(eng->cfg);
        eng->cfg = NULL;
    }
    pthread_mutex_unlock(&eng->mtx);
    pthread_mutex_destroy(&eng->mtx);
    free(eng);
}

int bob_asr_set_gear_jsgf(BobAsrEngine* eng, int gear_id, const char* jsgf_text) {
    if (!eng || !eng->ps || !jsgf_text || gear_id < 0 || gear_id > 2) return -1;
    pthread_mutex_lock(&eng->mtx);
    const char* sname = gear_search_name(gear_id);
    int rc = ps_set_jsgf_string(eng->ps, sname, jsgf_text);
    if (rc == 0) {
        eng->has_gear[gear_id] = 1;
        if (eng->current_gear == gear_id) {
            ps_set_search(eng->ps, sname);
        }
    }
    pthread_mutex_unlock(&eng->mtx);
    return rc;
}

int bob_asr_switch_gear(BobAsrEngine* eng, int gear_id) {
    if (!eng || !eng->ps || gear_id < 0 || gear_id > 2) return -1;
    pthread_mutex_lock(&eng->mtx);
    int rc = -1;
    const char* sname = gear_search_name(gear_id);
    if (eng->has_gear[gear_id]) {
        rc = ps_set_search(eng->ps, sname);
        if (rc < 0 && gear_id == BOB_GEAR_2_PHONETIC) {
            rc = ps_set_search(eng->ps, "gear2_phone");
        }
    }
    if (rc == 0) {
        eng->current_gear = gear_id;
    }
    pthread_mutex_unlock(&eng->mtx);
    return rc;
}

int bob_asr_has_word(BobAsrEngine* eng, const char* word) {
    if (!eng || !eng->ps || !word || !word[0]) return 0;
    pthread_mutex_lock(&eng->mtx);
    char* phones = ps_lookup_word(eng->ps, word);
    pthread_mutex_unlock(&eng->mtx);
    if (phones) {
        free(phones);
        return 1;
    }
    return 0;
}

int bob_asr_add_word(BobAsrEngine* eng, const char* word, const char* phones, int update) {
    if (!eng || !eng->ps || !word || !word[0] || !phones || !phones[0]) return -1;
    pthread_mutex_lock(&eng->mtx);
    int wid = ps_add_word(eng->ps, word, phones, update);
    pthread_mutex_unlock(&eng->mtx);
    return (wid >= 0) ? 0 : -1;
}

int bob_asr_verify_dict_log_clean(const char* hmm_dir, const char* dict_path) {
    const char* hmm  = (hmm_dir && hmm_dir[0]) ? hmm_dir : "/usr/share/pocketsphinx/model/en-us/en-us";
    const char* dict = (dict_path && dict_path[0]) ? dict_path : "/usr/share/pocketsphinx/model/en-us/cmudict-en-us.dict";
    if (access(dict, R_OK) != 0) return 0;

    char tmpl[64] = "/tmp/bob_ps_dict_XXXXXX";
    int lfd = mkstemp(tmpl);
    if (lfd < 0) return 0;
    close(lfd);

    cmd_ln_t* cfg = cmd_ln_init(
        NULL, ps_args(), 0,
        "-hmm", hmm,
        "-dict", dict,
        "-samprate", "16000",
        "-logfn", tmpl,
        NULL
    );
    if (!cfg) {
        unlink(tmpl);
        return 0;
    }

    ps_decoder_t* ps = ps_init(cfg);
    int clean = (ps != NULL) ? 1 : 0;
    if (ps) ps_free(ps);
    cmd_ln_free_r(cfg);

    FILE* fp = fopen(tmpl, "r");
    if (fp) {
        char line[512];
        while (fgets(line, sizeof(line), fp) != NULL) {
            if (strstr(line, "ERROR:") != NULL ||
                strstr(line, "FATAL") != NULL ||
                strstr(line, "Missing phone") != NULL ||
                strstr(line, "Bad phone") != NULL) {
                clean = 0;
                break;
            }
        }
        fclose(fp);
    } else {
        clean = 0;
    }
    unlink(tmpl);
    return clean;
}

int bob_asr_get_gear(const BobAsrEngine* eng) {
    if (!eng) return 0;
    return eng->current_gear;
}

int bob_asr_decode_utt(
    BobAsrEngine* eng,
    const int16_t* pcm16_16k,
    size_t num_samples,
    char* out_hyp,
    size_t out_cap,
    int32_t* out_score
) {
    if (out_hyp && out_cap > 0) out_hyp[0] = '\0';
    if (out_score) *out_score = 0;
    if (!eng || !eng->ps || !pcm16_16k || num_samples == 0 || !out_hyp || out_cap < 2) {
        return -1;
    }

    pthread_mutex_lock(&eng->mtx);
    if (ps_start_utt(eng->ps) < 0) {
        pthread_mutex_unlock(&eng->mtx);
        return -1;
    }

    /* Pass full_utt=1 so PocketSphinx applies exact batch CMN across the segmented utterance */
    ps_process_raw(eng->ps, pcm16_16k, num_samples, 0, 1);
    ps_end_utt(eng->ps);

    int32_t score = 0;
    const char* hyp = ps_get_hyp(eng->ps, &score);
    if (out_score) *out_score = score;
    int ok = 0;
    if (hyp && hyp[0] != '\0') {
        size_t len = strlen(hyp);
        if (len >= out_cap) len = out_cap - 1;
        memcpy(out_hyp, hyp, len);
        out_hyp[len] = '\0';
        ok = 1;
    }
    pthread_mutex_unlock(&eng->mtx);
    return ok;
}

/* ----------------------------------------------------------------------------
 * 2. Persistent Warm Offline Piper Neural TTS Worker + Static Scratch Resampler
 *    - Eliminates espeak-ng formant waveform audio completely
 *    - Keeps ONE neural ONNX voice warm at a time ("alan" default, "ryan" alt)
 *    - Pinned to housekeeping CPU 0, Nice 5, OMP_NUM_THREADS=1, PDEATHSIG
 * ---------------------------------------------------------------------------- */
#define BOB_TTS_RAW_CAP 524288 /* ~23.7 seconds @ 22.05 kHz */

static pthread_mutex_t g_tts_mtx         = PTHREAD_MUTEX_INITIALIZER;
static char            g_desired_voice[16] = "alan";
static char            g_worker_voice[16]  = "";
static pid_t           g_piper_pid       = -1;
static int             g_piper_in_fd     = -1;
static int             g_piper_out_fd    = -1;
static uint64_t        g_piper_seq       = 0;
static int16_t         g_tts_raw_buf[BOB_TTS_RAW_CAP];

static const char* normalize_voice_id(const char* v) {
    if (v && (strcasecmp(v, "ryan") == 0 || strcasecmp(v, "en_us") == 0 || strcasecmp(v, "us") == 0)) {
        return "ryan";
    }
    return "alan";
}

static int resolve_piper_paths(
    const char* voice_id,
    char* out_piper_dir, size_t dir_cap,
    char* out_piper_bin, size_t bin_cap,
    char* out_espeak_data, size_t esp_cap,
    char* out_model_onnx, size_t mod_cap
) {
    const char* env_pdir = getenv("BOB_PIPER_DIR");
    const char* pdir_candidates[3] = {
        (env_pdir && env_pdir[0]) ? env_pdir : NULL,
        "/usr/lib/mech/mech-bob/piper",
        ".cache/piper_probe/piper"
    };
    const char* chosen_pdir = NULL;
    for (int i = 0; i < 3; ++i) {
        if (!pdir_candidates[i]) continue;
        char probe[512];
        snprintf(probe, sizeof(probe), "%s/piper", pdir_candidates[i]);
        if (access(probe, X_OK) == 0) {
            chosen_pdir = pdir_candidates[i];
            break;
        }
    }
    if (!chosen_pdir) return -1;

    const char* env_vdir = getenv("BOB_VOICES_DIR");
    const char* vdir_candidates[3] = {
        (env_vdir && env_vdir[0]) ? env_vdir : NULL,
        "/usr/share/mech/mech-bob/voices",
        ".cache/voices"
    };
    const char* model_fname = (strcmp(voice_id, "ryan") == 0)
        ? "en_US-ryan-medium.onnx"
        : "en_GB-alan-medium.onnx";

    const char* chosen_vdir = NULL;
    for (int i = 0; i < 3; ++i) {
        if (!vdir_candidates[i]) continue;
        char probe[512];
        snprintf(probe, sizeof(probe), "%s/%s", vdir_candidates[i], model_fname);
        if (access(probe, R_OK) == 0) {
            chosen_vdir = vdir_candidates[i];
            break;
        }
    }
    if (!chosen_vdir) return -1;

    snprintf(out_piper_dir,   dir_cap, "%s", chosen_pdir);
    snprintf(out_piper_bin,   bin_cap, "%s/piper", chosen_pdir);
    snprintf(out_espeak_data, esp_cap, "%s/espeak-ng-data", chosen_pdir);
    snprintf(out_model_onnx,  mod_cap, "%s/%s", chosen_vdir, model_fname);
    return 0;
}

static void bob_piper_stop_locked(void) {
    if (g_piper_in_fd >= 0) {
        close(g_piper_in_fd);
        g_piper_in_fd = -1;
    }
    if (g_piper_out_fd >= 0) {
        close(g_piper_out_fd);
        g_piper_out_fd = -1;
    }
    if (g_piper_pid > 0) {
        int status = 0;
        pid_t r = waitpid(g_piper_pid, &status, WNOHANG);
        if (r == 0) {
            kill(g_piper_pid, SIGTERM);
            for (int i = 0; i < 25; ++i) {
                usleep(10000);
                if (waitpid(g_piper_pid, &status, WNOHANG) == g_piper_pid) {
                    r = g_piper_pid;
                    break;
                }
            }
            if (r == 0) {
                kill(g_piper_pid, SIGKILL);
                waitpid(g_piper_pid, &status, 0);
            }
        }
        g_piper_pid = -1;
    }
    g_worker_voice[0] = '\0';
}

static int bob_piper_ensure_locked(const char* voice_id) {
    const char* vid = normalize_voice_id(voice_id);
    if (g_piper_pid > 0 && strcmp(g_worker_voice, vid) == 0 && g_piper_in_fd >= 0 && g_piper_out_fd >= 0) {
        int status = 0;
        pid_t dead = waitpid(g_piper_pid, &status, WNOHANG);
        if (dead == 0) {
            return 0; /* Already warm & healthy */
        }
    }

    bob_piper_stop_locked();

    char piper_dir[384], piper_bin[420], espeak_data[420], model_onnx[420];
    if (resolve_piper_paths(vid, piper_dir, sizeof(piper_dir), piper_bin, sizeof(piper_bin),
                            espeak_data, sizeof(espeak_data), model_onnx, sizeof(model_onnx)) != 0) {
        return -1;
    }

    int in_pipe[2]  = {-1, -1};
    int out_pipe[2] = {-1, -1};
    if (pipe(in_pipe) != 0) return -1;
    if (pipe(out_pipe) != 0) {
        close(in_pipe[0]);
        close(in_pipe[1]);
        return -1;
    }

    pid_t pid = fork();
    if (pid < 0) {
        close(in_pipe[0]); close(in_pipe[1]);
        close(out_pipe[0]); close(out_pipe[1]);
        return -1;
    }

    if (pid == 0) {
        /* Child: bind lifecycle to parent; pin to CPU 0 Nice 5 only when local PLC SHM exists */
        prctl(PR_SET_PDEATHSIG, SIGTERM);
        if (access("/dev/shm/mech_gvl", F_OK) == 0) {
            bob_pin_housekeeping_cpu(0, 5);
        }

        dup2(in_pipe[0],  STDIN_FILENO);
        dup2(out_pipe[1], STDOUT_FILENO);
        int devnull = open("/dev/null", O_WRONLY);
        if (devnull >= 0) {
            dup2(devnull, STDERR_FILENO);
            if (devnull > 2) close(devnull);
        }
        for (int fd = 3; fd < 256; ++fd) {
            close(fd);
        }

        const char* cur_ld = getenv("LD_LIBRARY_PATH");
        if (cur_ld && cur_ld[0]) {
            char merged_ld[768];
            snprintf(merged_ld, sizeof(merged_ld), "%s:%s", piper_dir, cur_ld);
            setenv("LD_LIBRARY_PATH", merged_ld, 1);
        } else {
            setenv("LD_LIBRARY_PATH", piper_dir, 1);
        }
        setenv("OMP_NUM_THREADS",          "1", 1);
        setenv("ORT_INTRA_OP_NUM_THREADS", "1", 1);
        setenv("ORT_INTER_OP_NUM_THREADS", "1", 1);
        setenv("MKL_NUM_THREADS",          "1", 1);

        char* const argv[] = {
            (char*)piper_bin,
            (char*)"--model",            (char*)model_onnx,
            (char*)"--espeak_data",      (char*)espeak_data,
            (char*)"--noise_scale",      (char*)"0.333",
            (char*)"--noise_w",          (char*)"0.25",
            (char*)"--sentence_silence", (char*)"0.12",
            (char*)"--json-input",
            (char*)"--quiet",
            NULL
        };
        execv(piper_bin, argv);
        _exit(127);
    }

    close(in_pipe[0]);
    close(out_pipe[1]);
    fcntl(in_pipe[1],  F_SETFD, FD_CLOEXEC);
    fcntl(out_pipe[0], F_SETFD, FD_CLOEXEC);

    g_piper_pid    = pid;
    g_piper_in_fd  = in_pipe[1];
    g_piper_out_fd = out_pipe[0];
    snprintf(g_worker_voice, sizeof(g_worker_voice), "%s", vid);
    return 0;
}

static size_t json_escape_tts_text(const char* src, char* dst, size_t dst_cap) {
    size_t j = 0;
    for (size_t i = 0; src[i] != '\0' && j + 4 < dst_cap; ++i) {
        unsigned char c = (unsigned char)src[i];
        if (c == '"' || c == '\\') {
            dst[j++] = '\\';
            dst[j++] = (char)c;
        } else if (c == '\n' || c == '\r' || c == '\t') {
            dst[j++] = ' ';
        } else if (c >= 0x20) {
            dst[j++] = (char)c;
        }
    }
    dst[j] = '\0';
    return j;
}

static int read_riff_wav_pcm16(const char* wav_path, int16_t* dst, size_t max_samps, size_t* out_samps, int* out_sr) {
    *out_samps = 0;
    *out_sr    = 22050;
    int fd = open(wav_path, O_RDONLY);
    if (fd < 0) return -1;

    uint8_t hdr12[12];
    if (read(fd, hdr12, 12) != 12 || memcmp(hdr12, "RIFF", 4) != 0 || memcmp(hdr12 + 8, "WAVE", 4) != 0) {
        close(fd);
        return -1;
    }

    int sr = 22050;
    int found_data = 0;
    while (!found_data) {
        uint8_t chdr[8];
        if (read(fd, chdr, 8) != 8) break;
        uint32_t csize = (uint32_t)chdr[4] | ((uint32_t)chdr[5] << 8) | ((uint32_t)chdr[6] << 16) | ((uint32_t)chdr[7] << 24);
        if (memcmp(chdr, "fmt ", 4) == 0) {
            uint8_t fmtbuf[32];
            size_t rlen = (csize < sizeof(fmtbuf)) ? csize : sizeof(fmtbuf);
            if (read(fd, fmtbuf, rlen) != (ssize_t)rlen) break;
            if (rlen >= 8) {
                uint32_t parsed_sr = (uint32_t)fmtbuf[4] | ((uint32_t)fmtbuf[5] << 8) |
                                     ((uint32_t)fmtbuf[6] << 16) | ((uint32_t)fmtbuf[7] << 24);
                if (parsed_sr >= 8000 && parsed_sr <= 96000) sr = (int)parsed_sr;
            }
            if (csize > rlen) lseek(fd, (off_t)(csize - rlen), SEEK_CUR);
        } else if (memcmp(chdr, "data", 4) == 0) {
            size_t want_bytes = csize;
            if (want_bytes > max_samps * sizeof(int16_t)) {
                want_bytes = max_samps * sizeof(int16_t);
            }
            size_t got_bytes = 0;
            while (got_bytes < want_bytes) {
                ssize_t n = read(fd, ((uint8_t*)dst) + got_bytes, want_bytes - got_bytes);
                if (n <= 0) break;
                got_bytes += (size_t)n;
            }
            *out_samps = got_bytes / sizeof(int16_t);
            *out_sr    = sr;
            found_data = 1;
        } else {
            lseek(fd, (off_t)(csize + (csize & 1u)), SEEK_CUR);
        }
    }

    close(fd);
    return found_data ? 0 : -1;
}

static int piper_synth_once_locked(const char* voice_id, const char* text, size_t* out_raw_len, int* out_sr) {
    *out_raw_len = 0;
    *out_sr      = 22050;
    if (bob_piper_ensure_locked(voice_id) != 0) return -1;

    char escaped[1536];
    if (json_escape_tts_text(text, escaped, sizeof(escaped)) == 0) return 0;

    g_piper_seq++;
    char tmp_wav[160];
    snprintf(tmp_wav, sizeof(tmp_wav), "/tmp/bob_piper_%d_%llu.wav", (int)getpid(), (unsigned long long)g_piper_seq);
    unlink(tmp_wav);

    char cmd_line[1850];
    int cmd_len = snprintf(cmd_line, sizeof(cmd_line), "{\"text\":\"%s\",\"output_file\":\"%s\"}\n", escaped, tmp_wav);
    if (cmd_len <= 0 || (size_t)cmd_len >= sizeof(cmd_line)) return -1;

    ssize_t wn = write(g_piper_in_fd, cmd_line, (size_t)cmd_len);
    if (wn != (ssize_t)cmd_len) {
        bob_piper_stop_locked();
        return -1;
    }

    /* Wait up to 20s bounded timeout for Piper stdout completion line "<tmp_wav>\n" */
    char line_buf[256];
    size_t lp = 0;
    int got_nl = 0;
    while (lp + 1 < sizeof(line_buf)) {
        struct pollfd pfd;
        pfd.fd      = g_piper_out_fd;
        pfd.events  = POLLIN;
        pfd.revents = 0;
        int prc = poll(&pfd, 1, 20000);
        if (prc <= 0) {
            bob_piper_stop_locked();
            unlink(tmp_wav);
            return -1;
        }
        char ch = 0;
        ssize_t rn = read(g_piper_out_fd, &ch, 1);
        if (rn <= 0) {
            bob_piper_stop_locked();
            unlink(tmp_wav);
            return -1;
        }
        if (ch == '\n') {
            got_nl = 1;
            break;
        }
        line_buf[lp++] = ch;
    }
    line_buf[lp] = '\0';
    if (!got_nl) {
        unlink(tmp_wav);
        return -1;
    }

    int rc = read_riff_wav_pcm16(tmp_wav, g_tts_raw_buf, BOB_TTS_RAW_CAP, out_raw_len, out_sr);
    unlink(tmp_wav);
    return rc;
}

int bob_tts_init(void) {
    pthread_mutex_lock(&g_tts_mtx);
    int rc = bob_piper_ensure_locked(g_desired_voice);
    pthread_mutex_unlock(&g_tts_mtx);
    return (rc == 0) ? 22050 : -1;
}

int bob_tts_set_voice(const char* voice_id) {
    const char* vid = normalize_voice_id(voice_id);
    pthread_mutex_lock(&g_tts_mtx);
    snprintf(g_desired_voice, sizeof(g_desired_voice), "%s", vid);
    int rc = bob_piper_ensure_locked(g_desired_voice);
    pthread_mutex_unlock(&g_tts_mtx);
    return rc;
}

const char* bob_tts_get_voice(void) {
    return g_desired_voice;
}

int bob_tts_warmup(const char* voice_id) {
    int16_t dummy[16000];
    if (voice_id && voice_id[0]) {
        bob_tts_set_voice(voice_id);
    }
    int n = bob_tts_render_pcm16("Ready.", 1, 16000, 1, dummy, 16000);
    return (n > 0) ? 0 : -1;
}

void bob_tts_shutdown(void) {
    pthread_mutex_lock(&g_tts_mtx);
    bob_piper_stop_locked();
    pthread_mutex_unlock(&g_tts_mtx);
}

int bob_tts_render_pcm16_voice(
    const char* voice_id,
    const char* text,
    int is_final_prosody,
    int target_rate_hz,
    int trim_silence,
    int16_t* out_pcm,
    size_t max_samples
) {
    (void)is_final_prosody;
    if (!text || !text[0] || !out_pcm || max_samples == 0 || target_rate_hz <= 0) {
        return 0;
    }

    pthread_mutex_lock(&g_tts_mtx);
    const char* vid = (voice_id && voice_id[0]) ? normalize_voice_id(voice_id) : g_desired_voice;
    snprintf(g_desired_voice, sizeof(g_desired_voice), "%s", vid);

    size_t raw_len = 0;
    int    src_sr  = 22050;
    int rc = piper_synth_once_locked(vid, text, &raw_len, &src_sr);
    if (rc != 0) {
        /* Single automatic recovery retry if worker restarted */
        rc = piper_synth_once_locked(vid, text, &raw_len, &src_sr);
    }
    if (rc != 0 || raw_len == 0 || src_sr <= 0) {
        pthread_mutex_unlock(&g_tts_mtx);
        return 0;
    }

    size_t start_idx = 0;
    size_t end_idx   = raw_len;
    if (trim_silence) {
        const int16_t thresh = 120;
        while (start_idx < end_idx && abs((int)g_tts_raw_buf[start_idx]) < thresh) {
            start_idx++;
        }
        while (end_idx > start_idx && abs((int)g_tts_raw_buf[end_idx - 1]) < thresh) {
            end_idx--;
        }
        size_t pad = (size_t)(src_sr / 100); /* 10 ms natural consonant guard */
        start_idx = (start_idx > pad) ? (start_idx - pad) : 0;
        end_idx   = (end_idx + pad < raw_len) ? (end_idx + pad) : raw_len;
    }

    size_t src_len = (end_idx > start_idx) ? (end_idx - start_idx) : 0;
    if (src_len == 0) {
        pthread_mutex_unlock(&g_tts_mtx);
        return 0;
    }

    const int16_t* src = g_tts_raw_buf + start_idx;
    size_t out_len = (size_t)(((uint64_t)src_len * (uint64_t)target_rate_hz) / (uint64_t)src_sr);
    if (out_len > max_samples) out_len = max_samples;

    const double step = (double)src_sr / (double)target_rate_hz;
    for (size_t i = 0; i < out_len; ++i) {
        double pos = (double)i * step;
        size_t idx = (size_t)pos;
        double frac = pos - (double)idx;
        double s0 = (idx < src_len) ? (double)src[idx] : 0.0;
        double s1 = (idx + 1 < src_len) ? (double)src[idx + 1] : s0;
        double v  = s0 + (s1 - s0) * frac;
        if (v >  32767.0) v =  32767.0;
        if (v < -32768.0) v = -32768.0;
        out_pcm[i] = (int16_t)v;
    }

    pthread_mutex_unlock(&g_tts_mtx);
    return (int)out_len;
}

int bob_tts_render_pcm16(
    const char* text,
    int is_final_prosody,
    int target_rate_hz,
    int trim_silence,
    int16_t* out_pcm,
    size_t max_samples
) {
    return bob_tts_render_pcm16_voice(NULL, text, is_final_prosody, target_rate_hz, trim_silence, out_pcm, max_samples);
}

/* ----------------------------------------------------------------------------
 * 3. Opus 20 ms Framed Blob Codec (2-byte LE packet length prefix per 20 ms)
 * ---------------------------------------------------------------------------- */
int bob_opus_encode_stream(
    const int16_t* pcm16,
    size_t num_samples,
    int sample_rate_hz,
    uint8_t* out_blob,
    size_t max_blob_bytes
) {
    if (!pcm16 || !out_blob || max_blob_bytes < 4) return -1;
    if (sample_rate_hz != 16000 && sample_rate_hz != 48000) return -1;

    int err = 0;
    OpusEncoder* enc = opus_encoder_create(sample_rate_hz, 1, BOB_OPUS_APPLICATION_VOIP, &err);
    if (!enc || err != BOB_OPUS_OK) return -1;

    opus_encoder_ctl(enc, BOB_OPUS_SET_BITRATE_REQUEST, 24000);
    opus_encoder_ctl(enc, BOB_OPUS_SET_COMPLEXITY_REQUEST, 4);
    opus_encoder_ctl(enc, BOB_OPUS_SET_SIGNAL_REQUEST, BOB_OPUS_SIGNAL_VOICE);

    const int frame_samps = sample_rate_hz / 50; /* 20 ms = 320 @ 16k, 960 @ 48k */
    int16_t frame_buf[960];
    size_t pos = 0;
    size_t out_off = 0;

    while (pos < num_samples) {
        size_t take = (num_samples - pos < (size_t)frame_samps) ? (num_samples - pos) : (size_t)frame_samps;
        memcpy(frame_buf, pcm16 + pos, take * sizeof(int16_t));
        if (take < (size_t)frame_samps) {
            memset(frame_buf + take, 0, ((size_t)frame_samps - take) * sizeof(int16_t));
        }
        if (out_off + 2 + 240 > max_blob_bytes) break;
        int32_t nb = opus_encode(enc, frame_buf, frame_samps, out_blob + out_off + 2, 240);
        if (nb <= 0) {
            opus_encoder_destroy(enc);
            return -1;
        }
        out_blob[out_off + 0] = (uint8_t)(nb & 0xFF);
        out_blob[out_off + 1] = (uint8_t)((nb >> 8) & 0xFF);
        out_off += 2 + (size_t)nb;
        pos += (size_t)frame_samps;
    }

    opus_encoder_destroy(enc);
    return (int)out_off;
}

int bob_opus_decode_stream(
    const uint8_t* blob,
    size_t blob_bytes,
    int sample_rate_hz,
    int16_t* out_pcm,
    size_t max_samples
) {
    if (!blob || !out_pcm || max_samples == 0) return -1;
    if (sample_rate_hz != 16000 && sample_rate_hz != 48000) return -1;

    int err = 0;
    OpusDecoder* dec = opus_decoder_create(sample_rate_hz, 1, &err);
    if (!dec || err != BOB_OPUS_OK) return -1;

    const int frame_samps = sample_rate_hz / 50;
    size_t off = 0;
    size_t total_samps = 0;

    while (off + 2 <= blob_bytes && total_samps + (size_t)frame_samps <= max_samples) {
        uint16_t pkt_len = (uint16_t)blob[off] | ((uint16_t)blob[off + 1] << 8);
        off += 2;
        if (pkt_len == 0 || off + pkt_len > blob_bytes) break;
        int decoded = opus_decode(dec, blob + off, (int32_t)pkt_len, out_pcm + total_samps, frame_samps, 0);
        if (decoded <= 0) break;
        total_samps += (size_t)decoded;
        off += pkt_len;
    }

    opus_decoder_destroy(dec);
    return (int)total_samps;
}

/* ----------------------------------------------------------------------------
 * 4. Housekeeping Core Pinning & RSS Telemetry
 * ---------------------------------------------------------------------------- */
int bob_pin_housekeeping_cpu(int cpu_id, int nice_val) {
    long ncpus = sysconf(_SC_NPROCESSORS_ONLN);
    if (cpu_id >= 0 && ncpus > 0 && cpu_id < ncpus) {
        cpu_set_t set;
        CPU_ZERO(&set);
        CPU_SET(cpu_id, &set);
        sched_setaffinity(0, sizeof(set), &set);
    }
    if (nice_val != 0) {
        setpriority(PRIO_PROCESS, 0, nice_val);
    }
    return 0;
}

long bob_get_rss_kb(void) {
    FILE* f = fopen("/proc/self/statm", "r");
    if (!f) return 0;
    unsigned long size_pages = 0;
    unsigned long rss_pages  = 0;
    int matched = fscanf(f, "%lu %lu", &size_pages, &rss_pages);
    fclose(f);
    if (matched < 2) return 0;
    long page_kb = sysconf(_SC_PAGESIZE) / 1024;
    if (page_kb <= 0) page_kb = 4;
    return (long)(rss_pages * (unsigned long)page_kb);
}

static char g_cached_cpu_model[80] = {0};

void bob_read_host_metrics(BobHostMetrics* out_m, const char* ecat_iface) {
    if (!out_m) return;
    memset(out_m, 0, sizeof(BobHostMetrics));
    out_m->bob_rss_kb = bob_get_rss_kb();

    long ncpus = sysconf(_SC_NPROCESSORS_ONLN);
    out_m->cpu_cores = (ncpus > 0) ? (int)ncpus : 1;

    if (g_cached_cpu_model[0] == '\0') {
        FILE* fc = fopen("/proc/cpuinfo", "r");
        if (fc) {
            char line[256];
            while (fgets(line, sizeof(line), fc)) {
                if (strncmp(line, "model name", 10) == 0) {
                    const char* colon = strchr(line, ':');
                    if (colon) {
                        colon++;
                        while (*colon == ' ' || *colon == '\t') colon++;
                        size_t l = strlen(colon);
                        while (l > 0 && (colon[l - 1] == '\n' || colon[l - 1] == '\r')) l--;
                        if (l >= sizeof(g_cached_cpu_model)) l = sizeof(g_cached_cpu_model) - 1;
                        memcpy(g_cached_cpu_model, colon, l);
                        g_cached_cpu_model[l] = '\0';
                        break;
                    }
                }
            }
            fclose(fc);
        }
        if (g_cached_cpu_model[0] == '\0') {
            snprintf(g_cached_cpu_model, sizeof(g_cached_cpu_model), "x86_64 Goldmont Edge CPU");
        }
    }
    snprintf(out_m->cpu_model, sizeof(out_m->cpu_model), "%s", g_cached_cpu_model);

    /* /proc/meminfo */
    FILE* fm = fopen("/proc/meminfo", "r");
    if (fm) {
        char line[128];
        long total_kb = 0, avail_kb = 0;
        while (fgets(line, sizeof(line), fm)) {
            if (strncmp(line, "MemTotal:", 9) == 0) {
                sscanf(line + 9, "%ld", &total_kb);
            } else if (strncmp(line, "MemAvailable:", 13) == 0) {
                sscanf(line + 13, "%ld", &avail_kb);
            }
            if (total_kb > 0 && avail_kb > 0) break;
        }
        fclose(fm);
        out_m->mem_total_mb = total_kb / 1024;
        out_m->mem_avail_mb = avail_kb / 1024;
        out_m->mem_used_mb  = (total_kb >= avail_kb) ? ((total_kb - avail_kb) / 1024) : 0;
    }

    /* /proc/uptime */
    FILE* fu = fopen("/proc/uptime", "r");
    if (fu) {
        double up = 0.0;
        if (fscanf(fu, "%lf", &up) == 1 && up >= 0.0) {
            out_m->uptime_sec = (long)up;
        }
        fclose(fu);
    }

    /* /proc/loadavg */
    FILE* fl = fopen("/proc/loadavg", "r");
    if (fl) {
        double l1 = 0.0, l5 = 0.0, l15 = 0.0;
        if (fscanf(fl, "%lf %lf %lf", &l1, &l5, &l15) == 3) {
            out_m->load_1m  = l1;
            out_m->load_5m  = l5;
            out_m->load_15m = l15;
        }
        fclose(fl);
    }

    /* Root filesystem usage */
    struct statvfs vfs;
    if (statvfs("/", &vfs) == 0 && vfs.f_blocks > 0) {
        double bsize = (double)vfs.f_frsize;
        double total = ((double)vfs.f_blocks * bsize) / (1024.0 * 1024.0 * 1024.0);
        double freeb = ((double)vfs.f_bavail * bsize) / (1024.0 * 1024.0 * 1024.0);
        out_m->disk_total_gb = total;
        out_m->disk_free_gb  = freeb;
        out_m->disk_used_pct = (total > 0.0) ? (((total - freeb) / total) * 100.0) : 0.0;
    }

    /* Primary non-loopback, non-EtherCAT LAN IPv4 */
    struct ifaddrs* ifaddr = NULL;
    if (getifaddrs(&ifaddr) == 0 && ifaddr) {
        for (struct ifaddrs* ifa = ifaddr; ifa != NULL; ifa = ifa->ifa_next) {
            if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
            if (strcmp(ifa->ifa_name, "lo") == 0) continue;
            if (ecat_iface && ecat_iface[0] && strcmp(ifa->ifa_name, ecat_iface) == 0) continue;
            struct sockaddr_in* sin = (struct sockaddr_in*)ifa->ifa_addr;
            char ipbuf[INET_ADDRSTRLEN] = {0};
            if (inet_ntop(AF_INET, &sin->sin_addr, ipbuf, sizeof(ipbuf))) {
                snprintf(out_m->lan_iface, sizeof(out_m->lan_iface), "%s", ifa->ifa_name);
                snprintf(out_m->lan_ipv4,  sizeof(out_m->lan_ipv4),  "%s", ipbuf);
                break;
            }
        }
        freeifaddrs(ifaddr);
    }
}

/* ----------------------------------------------------------------------------
 * 5. Kernel-Verified AF_UNIX Socket + SO_PEERCRED + Local Group Helpers
 * ---------------------------------------------------------------------------- */
int bob_unix_listen(const char* sock_path, unsigned int mode) {
    if (!sock_path || !sock_path[0]) return -1;
    struct sockaddr_un addr;
    if (strlen(sock_path) >= sizeof(addr.sun_path)) return -1;

    unlink(sock_path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, sock_path, sizeof(addr.sun_path) - 1);

    if (bind(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    chmod(sock_path, (mode_t)mode);
    if (listen(fd, 8) != 0) {
        close(fd);
        unlink(sock_path);
        return -1;
    }

    struct timeval tv;
    tv.tv_sec  = 0;
    tv.tv_usec = 250000; /* 250 ms accept poll timeout */
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    return fd;
}

int bob_unix_accept_peercred(
    int listen_fd,
    int* out_client_fd,
    int* out_pid,
    unsigned int* out_uid,
    unsigned int* out_gid
) {
    if (listen_fd < 0 || !out_client_fd || !out_pid || !out_uid || !out_gid) return -1;
    *out_client_fd = -1;

    int cfd = accept(listen_fd, NULL, NULL);
    if (cfd < 0) return -1;

    struct timeval tv;
    tv.tv_sec  = 2;
    tv.tv_usec = 0;
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct ucred cred;
    memset(&cred, 0, sizeof(cred));
    socklen_t clen = (socklen_t)sizeof(cred);
    if (getsockopt(cfd, SOL_SOCKET, SO_PEERCRED, &cred, &clen) != 0 || cred.pid <= 0) {
        close(cfd);
        return -1;
    }

    *out_client_fd = cfd;
    *out_pid       = (int)cred.pid;
    *out_uid       = (unsigned int)cred.uid;
    *out_gid       = (unsigned int)cred.gid;
    return 0;
}

int bob_unix_connect(const char* sock_path) {
    if (!sock_path || !sock_path[0]) return -1;
    struct sockaddr_un addr;
    if (strlen(sock_path) >= sizeof(addr.sun_path)) return -1;

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    struct timeval tv;
    tv.tv_sec  = 2;
    tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, sock_path, sizeof(addr.sun_path) - 1);

    if (connect(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

int bob_uid_in_authorized_group(unsigned int uid, unsigned int primary_gid) {
    if (uid == 0 || uid == (unsigned int)geteuid()) return 1;

    const char* allowed_names[4] = { "mech", "sudo", "adm", "wheel" };
    gid_t allowed_gids[4];
    int n_allowed = 0;
    for (int i = 0; i < 4; ++i) {
        struct group* gr = getgrnam(allowed_names[i]);
        if (gr) {
            allowed_gids[n_allowed++] = gr->gr_gid;
            if ((gid_t)primary_gid == gr->gr_gid) return 1;
        }
    }
    if (n_allowed == 0) return 0;

    struct passwd* pw = getpwuid((uid_t)uid);
    if (!pw || !pw->pw_name) return 0;

    gid_t groups[64];
    int ngroups = 64;
    if (getgrouplist(pw->pw_name, (gid_t)primary_gid, groups, &ngroups) < 0) {
        if (ngroups > 64) ngroups = 64;
    }
    for (int i = 0; i < ngroups && i < 64; ++i) {
        for (int k = 0; k < n_allowed; ++k) {
            if (groups[i] == allowed_gids[k]) return 1;
        }
    }
    return 0;
}
