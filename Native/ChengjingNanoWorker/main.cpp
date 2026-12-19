#include "transcribe.h"

#include <atomic>
#include <cmath>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include <errno.h>
#include <unistd.h>

namespace {

constexpr uint32_t kHandshakeMagic = 0x434A5631U; // "CJV1"
constexpr uint32_t kProtocolVersion = 1U;
constexpr uint32_t kMaxSamples = 305U * 16000U;
constexpr uint32_t kMaxTextBytes = 1000000U;
constexpr uint8_t kMaxLanguageBytes = 16U;

constexpr uint8_t kKindPreview = 1U;
constexpr uint8_t kKindFinal = 2U;
constexpr uint8_t kKindShutdown = 3U;

constexpr uint8_t kStatusOK = 0U;
constexpr uint8_t kStatusTruncated = 1U;
constexpr uint8_t kStatusFailed = 2U;

std::atomic<bool> g_abort_requested{false};

void handle_signal(int) {
    g_abort_requested.store(true, std::memory_order_relaxed);
}

bool abort_callback(void *) {
    return g_abort_requested.load(std::memory_order_relaxed);
}

void silent_log_callback(transcribe_log_level, const char *, void *) {
    // Never emit diagnostic logs containing internal buffers or text to stdout/stderr.
}

bool read_exact(int fd, void * dst, size_t len) {
    uint8_t * ptr = static_cast<uint8_t *>(dst);
    size_t remaining = len;
    while (remaining > 0) {
        if (g_abort_requested.load(std::memory_order_relaxed)) {
            return false;
        }
        ssize_t n = ::read(fd, ptr, remaining);
        if (n == 0) {
            return false; // EOF
        }
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        ptr += static_cast<size_t>(n);
        remaining -= static_cast<size_t>(n);
    }
    return true;
}

bool write_exact(int fd, const void * src, size_t len) {
    const uint8_t * ptr = static_cast<const uint8_t *>(src);
    size_t remaining = len;
    while (remaining > 0) {
        ssize_t n = ::write(fd, ptr, remaining);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) {
                continue;
            }
            return false;
        }
        ptr += static_cast<size_t>(n);
        remaining -= static_cast<size_t>(n);
    }
    return true;
}

void append_u16_le(std::vector<uint8_t> & out, uint16_t v) {
    out.push_back(static_cast<uint8_t>(v & 0xFFU));
    out.push_back(static_cast<uint8_t>((v >> 8) & 0xFFU));
}

void append_u32_le(std::vector<uint8_t> & out, uint32_t v) {
    out.push_back(static_cast<uint8_t>(v & 0xFFU));
    out.push_back(static_cast<uint8_t>((v >> 8) & 0xFFU));
    out.push_back(static_cast<uint8_t>((v >> 16) & 0xFFU));
    out.push_back(static_cast<uint8_t>((v >> 24) & 0xFFU));
}

void append_u64_le(std::vector<uint8_t> & out, uint64_t v) {
    for (int i = 0; i < 8; ++i) {
        out.push_back(static_cast<uint8_t>((v >> (i * 8)) & 0xFFU));
    }
}

uint32_t read_u32_le(const uint8_t * p) {
    return static_cast<uint32_t>(p[0]) |
           (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) |
           (static_cast<uint32_t>(p[3]) << 24);
}

uint64_t read_u64_le(const uint8_t * p) {
    uint64_t v = 0;
    for (int i = 0; i < 8; ++i) {
        v |= static_cast<uint64_t>(p[i]) << (i * 8);
    }
    return v;
}

bool send_handshake(uint16_t status, const std::string & info) {
    std::vector<uint8_t> buf;
    buf.reserve(12 + info.size());
    append_u32_le(buf, kHandshakeMagic);
    append_u16_le(buf, static_cast<uint16_t>(kProtocolVersion));
    append_u16_le(buf, status);
    uint32_t len = static_cast<uint32_t>(std::min<size_t>(info.size(), 1024));
    append_u32_le(buf, len);
    buf.insert(buf.end(), info.data(), info.data() + len);
    return write_exact(STDOUT_FILENO, buf.data(), buf.size());
}

bool send_response(uint64_t request_id, uint8_t status, const std::string & payload) {
    if (payload.size() > kMaxTextBytes) {
        std::string err = "output_too_large";
        return send_response(request_id, kStatusFailed, err);
    }
    std::vector<uint8_t> buf;
    buf.reserve(17 + payload.size());
    append_u32_le(buf, kProtocolVersion);
    append_u64_le(buf, request_id);
    buf.push_back(status);
    append_u32_le(buf, static_cast<uint32_t>(payload.size()));
    buf.insert(buf.end(), payload.data(), payload.data() + payload.size());
    return write_exact(STDOUT_FILENO, buf.data(), buf.size());
}

bool contains_case_insensitive(const char * haystack, const char * needle) {
    if (!haystack || !needle) return false;
    std::string h(haystack);
    std::string n(needle);
    for (char & c : h) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    for (char & c : n) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return h.find(n) != std::string::npos;
}

bool is_allowed_language(const std::string & lang) {
    return lang == "zh" || lang == "en" || lang == "ja" || lang == "ko" || lang == "yue";
}

bool is_ascii_word_char(unsigned char c) {
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9');
}

void append_chunk_text(std::string & out, const std::string & piece) {
    size_t start = 0;
    while (start < piece.size() && (piece[start] == ' ' || piece[start] == '\t' || piece[start] == '\r' || piece[start] == '\n')) {
        ++start;
    }
    size_t end = piece.size();
    while (end > start && (piece[end - 1] == ' ' || piece[end - 1] == '\t' || piece[end - 1] == '\r' || piece[end - 1] == '\n')) {
        --end;
    }
    if (start >= end) {
        return;
    }
    std::string trimmed = piece.substr(start, end - start);
    if (!out.empty() &&
        is_ascii_word_char(static_cast<unsigned char>(out.back())) &&
        is_ascii_word_char(static_cast<unsigned char>(trimmed.front()))) {
        out.push_back(' ');
    }
    out.append(trimmed);
}

// Splits long (>35s) 16 kHz audio for context-capped models (e.g. Qwen3-ASR) at the quietest 100 ms
// window within [28s, 35s] of each segment so 1-5 minute dictations never exceed KV context limits.
std::vector<std::pair<size_t, size_t>> compute_energy_chunks(const std::vector<float> & pcm) {
    constexpr size_t kMaxChunk = 35U * 16000U;
    constexpr size_t kMinCut = 28U * 16000U;
    constexpr size_t kWin = 1600U; // 100 ms
    constexpr size_t kStep = 400U; // 25 ms

    std::vector<std::pair<size_t, size_t>> chunks;
    size_t total = pcm.size();
    size_t pos = 0;
    while (pos < total) {
        if (total - pos <= kMaxChunk) {
            chunks.emplace_back(pos, total - pos);
            break;
        }
        size_t search_start = pos + kMinCut;
        size_t search_end = pos + kMaxChunk - kWin;
        size_t best_cut = pos + kMaxChunk;
        double best_energy = 1e30;
        for (size_t s = search_start; s <= search_end; s += kStep) {
            double e = 0.0;
            for (size_t i = 0; i < kWin; ++i) {
                double v = static_cast<double>(pcm[s + i]);
                e += v * v;
            }
            if (e < best_energy) {
                best_energy = e;
                best_cut = s + (kWin / 2);
            }
        }
        chunks.emplace_back(pos, best_cut - pos);
        pos = best_cut;
    }
    return chunks;
}

transcribe_status open_session(const std::string & model_path,
                               transcribe_backend_request backend,
                               struct transcribe_session ** out_session) {
    struct transcribe_model_load_params load_params;
    transcribe_model_load_params_init(&load_params);
    load_params.backend = backend;
    load_params.no_mmap = false;

    struct transcribe_session_params session_params;
    transcribe_session_params_init(&session_params);
    session_params.n_threads = 0;

    return transcribe_open(model_path.c_str(), &load_params, &session_params, out_session);
}

} // namespace

int main(int argc, char ** argv) {
    std::signal(SIGPIPE, SIG_IGN);
    std::signal(SIGTERM, handle_signal);
    std::signal(SIGINT, handle_signal);

    transcribe_log_set(silent_log_callback, nullptr);

    std::string model_path;
    std::string default_language = "zh";
    bool self_check = false;

    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--model") == 0 && i + 1 < argc) {
            model_path = argv[++i];
        } else if (std::strcmp(argv[i], "--language") == 0 && i + 1 < argc) {
            default_language = argv[++i];
        } else if (std::strcmp(argv[i], "--version") == 0) {
            std::printf("ChengjingNanoWorker transcribe.cpp=%s commit=%s\n",
                        transcribe_version(),
                        transcribe_version_commit());
            return 0;
        } else if (std::strcmp(argv[i], "--self-check") == 0) {
            self_check = true;
        }
    }

    if (self_check) {
        transcribe_status bs = transcribe_init_backends_default();
        bool metal_ok = transcribe_backend_available(TRANSCRIBE_BACKEND_METAL);
        std::printf("ok status=%d metal=%d version=%s\n",
                    static_cast<int>(bs),
                    metal_ok ? 1 : 0,
                    transcribe_version());
        return bs == TRANSCRIBE_OK ? 0 : 1;
    }

    if (model_path.empty()) {
        send_handshake(1, "missing_model_path");
        return 2;
    }

    if (transcribe_init_backends_default() != TRANSCRIBE_OK) {
        send_handshake(2, "backend_init_failed");
        return 3;
    }

    struct transcribe_session * session = nullptr;
    transcribe_status open_status = open_session(model_path, TRANSCRIBE_BACKEND_AUTO, &session);
    if (open_status == TRANSCRIBE_ERR_BACKEND) {
        open_status = open_session(model_path, TRANSCRIBE_BACKEND_CPU, &session);
    }
    if (open_status != TRANSCRIBE_OK || !session) {
        send_handshake(3, std::string("open_failed:") + transcribe_status_string(open_status));
        return 4;
    }

    const struct transcribe_model * model = transcribe_get_model(session);
    const char * arch = transcribe_model_arch_string(model);
    const char * variant = transcribe_model_variant_string(model);
    const char * backend_name = transcribe_model_backend(model);

    const bool is_cohere_nano = contains_case_insensitive(arch, "cohere") && contains_case_insensitive(variant, "nano");
    const bool is_qwen3_asr = contains_case_insensitive(arch, "qwen3_asr");

    if (!is_cohere_nano && !is_qwen3_asr) {
        transcribe_session_free(session);
        send_handshake(4, "unexpected_model_variant");
        return 5;
    }

    transcribe_set_abort_callback(session, abort_callback, nullptr);

    if (!send_handshake(0, backend_name ? backend_name : "unknown")) {
        transcribe_session_free(session);
        return 6;
    }

    std::vector<float> pcm;

    while (!g_abort_requested.load(std::memory_order_relaxed)) {
        uint8_t header[18];
        if (!read_exact(STDIN_FILENO, header, sizeof(header))) {
            break;
        }

        uint32_t version = read_u32_le(header + 0);
        uint64_t request_id = read_u64_le(header + 4);
        uint8_t kind = header[12];
        uint8_t lang_len = header[13];
        uint32_t sample_count = read_u32_le(header + 14);

        if (version != kProtocolVersion) {
            send_response(request_id, kStatusFailed, "unsupported_version");
            break;
        }

        if (lang_len > kMaxLanguageBytes || sample_count > kMaxSamples) {
            send_response(request_id, kStatusFailed, "invalid_frame_bounds");
            break;
        }

        std::string lang = default_language;
        if (lang_len > 0) {
            lang.resize(lang_len);
            if (!read_exact(STDIN_FILENO, lang.data(), lang_len)) {
                break;
            }
        }

        if (kind == kKindShutdown) {
            send_response(request_id, kStatusOK, "");
            break;
        }

        if (kind != kKindPreview && kind != kKindFinal) {
            send_response(request_id, kStatusFailed, "invalid_request_kind");
            break;
        }

        if (sample_count == 0) {
            send_response(request_id, kStatusFailed, "empty_audio");
            continue;
        }

        pcm.resize(sample_count);
        if (!read_exact(STDIN_FILENO, pcm.data(), static_cast<size_t>(sample_count) * sizeof(float))) {
            break;
        }

        // Sanitize NaN/Inf defensively so engine never receives non-finite PCM.
        bool finite_ok = true;
        for (float v : pcm) {
            if (!std::isfinite(v)) {
                finite_ok = false;
                break;
            }
        }
        if (!finite_ok) {
            send_response(request_id, kStatusFailed, "non_finite_pcm");
            continue;
        }

        if (!is_allowed_language(lang)) {
            send_response(request_id, kStatusFailed, "unsupported_language");
            continue;
        }

        struct transcribe_run_params params;
        transcribe_run_params_init(&params);
        params.task = TRANSCRIBE_TASK_TRANSCRIBE;
        params.timestamps = TRANSCRIBE_TIMESTAMPS_NONE;
        params.language = lang.c_str();

        auto run_slice = [&](const float * data, size_t count, std::string & out_text, bool & out_truncated) -> transcribe_status {
            transcribe_status st = transcribe_run(session, data, static_cast<int>(count), &params);
            if (st == TRANSCRIBE_ERR_BACKEND) {
                transcribe_session_free(session);
                session = nullptr;
                if (open_session(model_path, TRANSCRIBE_BACKEND_CPU, &session) == TRANSCRIBE_OK && session) {
                    transcribe_set_abort_callback(session, abort_callback, nullptr);
                    st = transcribe_run(session, data, static_cast<int>(count), &params);
                }
            }
            if (st == TRANSCRIBE_OK || st == TRANSCRIBE_ERR_OUTPUT_TRUNCATED) {
                const char * raw = transcribe_full_text(session);
                out_text = raw ? std::string(raw) : std::string();
                out_truncated = (st == TRANSCRIBE_ERR_OUTPUT_TRUNCATED) || transcribe_was_truncated(session);
            }
            return st;
        };

        std::string combined_text;
        bool any_truncated = false;
        transcribe_status final_status = TRANSCRIBE_OK;

        if (is_qwen3_asr && pcm.size() > 35U * 16000U) {
            auto chunks = compute_energy_chunks(pcm);
            for (const auto & chunk : chunks) {
                if (g_abort_requested.load(std::memory_order_relaxed)) {
                    final_status = TRANSCRIBE_ERR_ABORTED;
                    break;
                }
                std::string piece;
                bool piece_truncated = false;
                transcribe_status st = run_slice(pcm.data() + chunk.first, chunk.second, piece, piece_truncated);
                if (st != TRANSCRIBE_OK && st != TRANSCRIBE_ERR_OUTPUT_TRUNCATED) {
                    final_status = st;
                    break;
                }
                append_chunk_text(combined_text, piece);
                if (piece_truncated) {
                    any_truncated = true;
                }
            }
        } else {
            final_status = run_slice(pcm.data(), pcm.size(), combined_text, any_truncated);
        }

        if (final_status == TRANSCRIBE_OK || final_status == TRANSCRIBE_ERR_OUTPUT_TRUNCATED) {
            if (any_truncated) {
                if (!send_response(request_id, kStatusTruncated, combined_text)) break;
            } else {
                if (!send_response(request_id, kStatusOK, combined_text)) break;
            }
        } else {
            if (!send_response(request_id, kStatusFailed, transcribe_status_string(final_status))) break;
        }
    }

    if (session) {
        transcribe_session_free(session);
    }
    return 0;
}
