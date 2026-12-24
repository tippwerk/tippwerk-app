// Direct C++ bridge over upstream llama.cpp (MIT) for keyboard context scoring & next-word
// prediction. CPU-only (n_gpu_layers = 0) so it runs safely inside iOS keyboard extensions.
#include "LatinLM.h"

#include <Accelerate/Accelerate.h>
#include <TargetConditionals.h>
#include <llama/llama.h>
#include <llama/ggml.h>
#include <llama/gguf.h>

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdlib>
#include <cstdio>
#include <cstring>
#include <map>
#include <unordered_map>
#include <mutex>
#include <set>
#include <string>
#include <string_view>
#include <unordered_set>
#include <utility>
#include <vector>

namespace {

constexpr int kContextSize = 80;
constexpr int kBatchSize = 16;
constexpr llama_token kMixTokenBase = 1 << 24;
constexpr int kUBatchSize = 8;
/// In-model correction beam search: beams per step and tokens per candidate. Each beam lives in its
/// own KV sequence (two sets, so a step can copy from the previous one) sharing the prompt's cells.
/// A correction also runs the completion search for the same letters in the same batches (two
/// groups of beams), so a set holds the beams of both.
constexpr int kBeam = 2;
constexpr int kMaxOut = 5;   // tokens per candidate (2 words incl. long compounds)
constexpr int kGroups = 2;
constexpr int kSetSize = kGroups * kBeam;
constexpr int kBeamSeqs = 2 * kSetSize;
bool gVerbose = false;
std::once_flag gBackendOnce;

void quietLog(ggml_log_level level, const char *text, void *) {
    if (gVerbose || level == GGML_LOG_LEVEL_ERROR) fputs(text, stderr);
}

void initBackend() {
    std::call_once(gBackendOnce, [] {
        // Disable Metal before ggml/llama initializes backends: saves ~90 MB phys_footprint,
        // ~4s shader init, and is required for iOS keyboard extensions.
        setenv("GGML_METAL_DEVICES", "", 1);
        llama_log_set(quietLog, nullptr);
        llama_backend_init();
    });
}

void copyString(char *dst, size_t dstSize, const std::string &src) {
    if (!dst || dstSize == 0) return;
    size_t n = std::min(dstSize - 1, src.size());
    std::memcpy(dst, src.data(), n);
    dst[n] = '\0';
}

std::string trimRight(const char *s) {
    if (!s) return "";
    std::string out(s);
    while (!out.empty() && std::isspace(static_cast<unsigned char>(out.back()))) out.pop_back();
    return out;
}

std::string trimBoth(const char *s) {
    if (!s) return "";
    std::string out(s);
    size_t b = 0;
    while (b < out.size() && std::isspace(static_cast<unsigned char>(out[b]))) ++b;
    size_t e = out.size();
    while (e > b && std::isspace(static_cast<unsigned char>(out[e - 1]))) --e;
    return out.substr(b, e - b);
}

bool isWordContinuationByte(unsigned char c) {
    if (c >= 0x80) return true; // UTF-8 multi-byte (ä, ö, ü, ß, etc.)
    return std::isalpha(c) != 0 || c == '\'' || c == '-';
}

bool isLeadingSpace(const std::string &piece) {
    return !piece.empty() && piece[0] == ' ';
}

float logSumExp(const float *logits, int nVocab, std::vector<float> &scratch, float *outMax = nullptr) {
    if (static_cast<int>(scratch.size()) < nVocab) scratch.resize(nVocab);
    float mx = -INFINITY;
    vDSP_maxv(logits, 1, &mx, nVocab);
    if (outMax) *outMax = mx;
    // Fast thresholded LSE: logits <= mx - 16 contribute < 1.1e-7 each (max total error < 0.003
    // even if all 32k tokens sat at -16; in practice < 0.00005), avoiding 32,000+ useless expf calls.
    const float cutoff = mx - 16.0f;
    float *dst = scratch.data();
    int kept = 0;
    for (int i = 0; i < nVocab; ++i) {
        const float v = logits[i];
        if (v > cutoff) dst[kept++] = v - mx;
    }
    if (kept == 0) return mx;
    vvexpf(dst, dst, &kept);
    float sum = 0.0f;
    vDSP_sve(dst, 1, &sum, kept);
    return mx + std::log(sum);
}

/// Combined single-pass thresholded logSumExp + top-K selection for beam search (scans 32k logits
/// once after vDSP_maxv, runs vvexpf on only the ~50-200 active logits instead of all 32,768).
template <size_t K>
float logSumExpAndTopK(const float *logits, int nVocab, std::vector<float> &scratch,
                       std::pair<float, llama_token> (&top)[K], size_t &nTop) {
    if (static_cast<int>(scratch.size()) < nVocab) scratch.resize(nVocab);
    float mx = -INFINITY;
    vDSP_maxv(logits, 1, &mx, nVocab);
    const float cutoff = mx - 16.0f;
    float *dst = scratch.data();
    int kept = 0;
    nTop = 0;
    for (int i = 0; i < nVocab; ++i) {
        const float v = logits[i];
        if (v <= cutoff) continue;
        dst[kept++] = v - mx;
        if (nTop < K || v > top[K - 1].first) {
            size_t at = nTop < K ? nTop++ : K - 1;
            for (; at > 0 && top[at - 1].first < v; --at) top[at] = top[at - 1];
            top[at] = {v, static_cast<llama_token>(i)};
        }
    }
    if (kept == 0) return mx;
    vvexpf(dst, dst, &kept);
    float sum = 0.0f;
    vDSP_sve(dst, 1, &sum, kept);
    return mx + std::log(sum);
}

bool isCompleteShortWord(std::string_view p) {
    static const std::unordered_set<std::string_view> kCompleteShortWords = {
        "in", "an", "zu", "es", "er", "im", "am", "um", "so", "da", "du",
        "to", "of", "is", "it", "on", "at", "be", "we", "he", "my", "me", "do",
        "den", "die", "das", "der", "dem", "des", "ein", "und", "ich", "sie",
        "wir", "ihr", "mit", "auf", "aus", "bei", "von", "vor", "für", "ist",
        "war", "hat", "bin", "nur", "the", "and", "for", "you", "are", "was",
    };
    return kCompleteShortWords.find(p) != kCompleteShortWords.end();
}

} // namespace

struct LMModel {
    llama_model *model = nullptr;
    llama_context *ctx = nullptr;
    const llama_vocab *vocab = nullptr;
    llama_batch_ext *batch = nullptr;
    std::vector<llama_token> activeTokens;
    std::vector<float> scratch;
    std::vector<std::pair<float, llama_token>> topBuf;
    int32_t lastLogitsIdx = -1;
    bool mmap = true;
    /// Control tokens (BOS/EOS/correction markers): excluded from word probabilities.
    std::vector<llama_token> controlTokens;
    /// In-model correction tokens (all LLAMA_TOKEN_NULL when the model has none).
    llama_token xbu = LLAMA_TOKEN_NULL, xbc = LLAMA_TOKEN_NULL, xec = LLAMA_TOKEN_NULL;
    /// Ends the typed letters of a word still being typed (`tippwerk.completion` models).
    llama_token partialMarker = LLAMA_TOKEN_NULL;
    std::map<std::string, llama_token> charTokens; // "A".."Z", "AE", "OE", "UE", "SS"
    /// Key mixes: input embeddings of the <CHAR_*> tokens in LM_MIX_ALPHABET order (empty if unavailable),
    /// plus marker embeddings (<XBU>, <XBC>, <partialMarker>) so mixed prompts decode in ONE batch.
    std::vector<float> mixLetterEmbd;
    std::vector<float> markerEmbd; // up to 3 rows: xbu, xbc, partialMarker
    std::unordered_map<llama_token, const float *> tokenEmbdPtr;
    float keyMixSigma = 0.0f;
    int nEmbd = 0;
    /// Pseudo tokens (>= kMixTokenBase) standing for a mixed input embedding; ids derive from the
    /// weights so the KV-cache prefix logic in decode() treats equal mixes as equal tokens.
    std::unordered_map<llama_token, std::vector<float>> mixRows;
    /// Reusable scratch row for mixChars() to avoid per-keystroke vector allocations.
    std::vector<float> mixScratch;
    /// Completion candidates computed alongside the last correction, for the completion call that
    /// usually follows with the same letters: its prompt (ending in partialMarker) and the results.
    std::vector<llama_token> sparePrompt;
    std::vector<std::pair<std::string, float>> spareDone;

    /// log of the softmax normalizer over non-control tokens.
    float wordNorm(const float *logits, int nVocab, float *outMax = nullptr) {
        float norm = logSumExp(logits, nVocab, scratch, outMax);
        if (controlTokens.empty()) return norm;
        float ctl = 0.0f;
        for (llama_token t : controlTokens) ctl += std::exp(logits[t] - norm);
        return ctl < 0.999f ? norm + std::log1p(-ctl) : norm;
    }

    llama_token special(const std::string &text) const {
        llama_token out[4];
        int32_t n = llama_tokenize(vocab, text.c_str(), static_cast<int32_t>(text.size()), out, 4, false, true);
        return n == 1 && llama_vocab_is_control(vocab, out[0]) ? out[0] : LLAMA_TOKEN_NULL;
    }

    ~LMModel() {
        if (batch) llama_batch_ext_free(batch);
        if (ctx) llama_free(ctx);
        if (model) llama_model_free(model);
    }

    std::vector<llama_token> tokenize(const std::string &text, bool addSpecial) const {
        if (text.empty()) return {};
        int32_t cap = static_cast<int32_t>(text.size()) + 8;
        std::vector<llama_token> out(cap);
        int32_t n = llama_tokenize(vocab, text.c_str(), static_cast<int32_t>(text.size()),
                out.data(), cap, addSpecial, false);
        if (n < 0) {
            out.resize(-n);
            n = llama_tokenize(vocab, text.c_str(), static_cast<int32_t>(text.size()),
                    out.data(), -n, addSpecial, false);
        }
        if (n < 0) return {};
        out.resize(n);
        return out;
    }

    std::string piece(llama_token tok) const {
        char buf[128];
        int32_t n = llama_token_to_piece(vocab, tok, buf, sizeof(buf), 0, false);
        if (n <= 0) return "";
        if (n <= static_cast<int32_t>(sizeof(buf))) return std::string(buf, n);
        std::string big(n, '\0');
        llama_token_to_piece(vocab, tok, big.data(), n, 0, false);
        return big;
    }

    // Decodes `tokens` reusing the longest matching KV-cache prefix.
    // Returns logits pointer for the last token, or nullptr on error.
    const float *decode(const std::vector<llama_token> &tokens) {
        if (tokens.empty() || static_cast<int>(tokens.size()) > kContextSize) return nullptr;
        size_t common = 0;
        const size_t limit = std::min(tokens.size(), activeTokens.size());
        while (common < limit && tokens[common] == activeTokens[common]) ++common;

        if (common == tokens.size() && activeTokens.size() == tokens.size() && lastLogitsIdx >= 0) {
            return llama_get_logits_ith(ctx, lastLogitsIdx);
        }
        // We need logits for the final token; if it's already cached we must re-decode it.
        if (common == tokens.size()) common = tokens.size() - 1;

        llama_memory_t mem = llama_get_memory(ctx);
        if (common == 0) {
            llama_memory_clear(mem, true);
        } else {
            llama_memory_seq_rm(mem, 0, static_cast<llama_pos>(common), -1);
        }

        // Helper to resolve an embedding pointer for mixed pseudo-tokens AND cached <CHAR_*>/marker
        // tokens so `[<XBU>, mix(c1), c2, mix(c3), <XBC>]` decodes in ONE single llama_process call!
        auto embdPtrFor = [&](llama_token tok) -> const float * {
            if (tok >= kMixTokenBase) {
                auto it = mixRows.find(tok);
                return it != mixRows.end() ? it->second.data() : nullptr;
            }
            auto it = tokenEmbdPtr.find(tok);
            return it != tokenEmbdPtr.end() ? it->second : nullptr;
        };

        // In chunks of at most kBatchSize tokens. If a chunk contains any mixed pseudo-token, keep
        // extending across adjacent cached-embedding tokens (<XBU>, <CHAR_*>, <XBC>, partialMarker)
        // so the entire typed word + marker runs in a single pass over the model weights.
        int32_t lastIdx = -1;
        for (size_t start = common, end = common; start < tokens.size(); start = end) {
            bool useEmbd = false;
            // Check if any token in the next window is a mix token reachable via cached embeddings.
            if (tokens[start] >= kMixTokenBase) {
                useEmbd = true;
            } else if (embdPtrFor(tokens[start]) != nullptr) {
                const size_t lookLim = std::min(tokens.size(), start + static_cast<size_t>(kBatchSize));
                for (size_t k = start + 1; k < lookLim; ++k) {
                    if (tokens[k] >= kMixTokenBase) { useEmbd = true; break; }
                    if (embdPtrFor(tokens[k]) == nullptr) break;
                }
            }
            end = start;
            if (useEmbd) {
                while (end < tokens.size() && end - start < static_cast<size_t>(kBatchSize)
                       && embdPtrFor(tokens[end]) != nullptr) ++end;
            } else {
                while (end < tokens.size() && end - start < static_cast<size_t>(kBatchSize)
                       && tokens[end] < kMixTokenBase) {
                    // Stop right before a cached-embedding prefix that leads into a mixed token,
                    // so the mixed section runs as one clean embd batch instead of splitting later.
                    if (end > start && embdPtrFor(tokens[end]) != nullptr) {
                        bool hasMixAhead = false;
                        const size_t lookLim = std::min(tokens.size(), end + static_cast<size_t>(kBatchSize));
                        for (size_t k = end + 1; k < lookLim; ++k) {
                            if (tokens[k] >= kMixTokenBase) { hasMixAhead = true; break; }
                            if (embdPtrFor(tokens[k]) == nullptr) break;
                        }
                        if (hasMixAhead) break;
                    }
                    ++end;
                }
            }
            llama_batch_ext_clear(batch);
            for (size_t i = start; i < end; ++i) {
                int32_t idx;
                if (useEmbd) {
                    const float *ptr = embdPtrFor(tokens[i]);
                    if (!ptr) { activeTokens.clear(); lastLogitsIdx = -1; return nullptr; }
                    idx = llama_batch_ext_add_embd(batch, 0, llama_embd{ptr, 1, static_cast<size_t>(nEmbd)});
                } else {
                    idx = llama_batch_ext_add_token(batch, 0, tokens[i]);
                }
                if (idx < 0) { activeTokens.clear(); lastLogitsIdx = -1; return nullptr; }
                llama_pos pos = static_cast<llama_pos>(i);
                llama_batch_ext_set_pos(batch, idx, &pos);
                bool needLogits = (i + 1 == tokens.size());
                llama_batch_ext_set_output_logits(batch, idx, needLogits);
                if (needLogits) lastIdx = idx;
            }
            if (llama_process(ctx, LLAMA_PROCESS_TYPE_DECODE, batch) != 0) {
                activeTokens.clear();
                lastLogitsIdx = -1;
                return nullptr;
            }
        }
        activeTokens = tokens;
        lastLogitsIdx = lastIdx;
        return llama_get_logits_ith(ctx, lastIdx);
    }

    std::vector<llama_token> contextTokens(const char *context, bool *outHasContext) const {
        std::string trimmed = trimRight(context);
        std::vector<llama_token> base;
        if (trimmed.empty()) {
            if (outHasContext) *outHasContext = false;
            llama_token bos = llama_vocab_bos(vocab);
            if (bos != LLAMA_TOKEN_NULL) base.push_back(bos);
            return base;
        }
        if (outHasContext) *outHasContext = true;
        base = tokenize(trimmed, true);
        // Ensure a BOS token starts the sequence if the model defines one and didn't add it.
        llama_token bos = llama_vocab_bos(vocab);
        if (bos != LLAMA_TOKEN_NULL && (base.empty() || base[0] != bos)) {
            base.insert(base.begin(), bos);
        }
        constexpr size_t kMaxBase = kContextSize - 24;
        if (base.size() > kMaxBase) {
            std::vector<llama_token> tail;
            if (bos != LLAMA_TOKEN_NULL) tail.push_back(bos);
            tail.insert(tail.end(), base.end() - (kMaxBase - tail.size()), base.end());
            base = std::move(tail);
        }
        return base;
    }
};

namespace {
const char *const kMixLetterKeys[LM_MIX_LETTERS] = {
    "A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "M", "N", "O", "P", "Q", "R", "S", "T",
    "U", "V", "W", "X", "Y", "Z", "AE", "OE", "UE", "SS"};

/// Reads the <CHAR_*> rows of token_embd.weight straight from the GGUF (dequantized), for key mixes.
void loadMixLetterEmbeddings(LMModel *m, const char *path) {
    char sigma[32] = {0};
    if (llama_model_meta_val_str(m->model, "tippwerk.key_mix_sigma", sigma, sizeof(sigma)) > 0
        || llama_model_meta_val_str(m->model, "klartyp.key_mix_sigma", sigma, sizeof(sigma)) > 0)
        m->keyMixSigma = static_cast<float>(std::atof(sigma));
    const int n = llama_model_n_embd(m->model);
    gguf_init_params gp{true, nullptr};
    gguf_context *g = gguf_init_from_file(path, gp);
    if (!g) return;
    const int64_t ti = gguf_find_tensor(g, "token_embd.weight");
    FILE *f = ti >= 0 ? std::fopen(path, "rb") : nullptr;
    if (f) {
        const ggml_type type = gguf_get_tensor_type(g, ti);
        const size_t rowBytes = ggml_row_size(type, n);
        const size_t base = gguf_get_data_offset(g) + gguf_get_tensor_offset(g, ti);
        const ggml_type_traits *traits = ggml_get_type_traits(type);
        std::vector<uint8_t> raw(rowBytes);
        std::vector<float> rows(static_cast<size_t>(n) * LM_MIX_LETTERS);
        bool ok = type == GGML_TYPE_F32 || (traits && traits->to_float);
        auto readRow = [&](llama_token tok, float *dst) -> bool {
            if (tok == LLAMA_TOKEN_NULL) return false;
            if (fseeko(f, static_cast<off_t>(base + static_cast<size_t>(tok) * rowBytes), SEEK_SET) != 0) return false;
            if (std::fread(raw.data(), 1, rowBytes, f) != rowBytes) return false;
            if (type == GGML_TYPE_F32) std::memcpy(dst, raw.data(), rowBytes);
            else traits->to_float(raw.data(), dst, n);
            return true;
        };
        for (int k = 0; ok && k < LM_MIX_LETTERS; ++k) {
            auto it = m->charTokens.find(kMixLetterKeys[k]);
            ok = it != m->charTokens.end() && readRow(it->second, rows.data() + static_cast<size_t>(k) * n);
        }
        if (ok) {
            m->mixLetterEmbd = std::move(rows);
            m->nEmbd = n;
            m->mixScratch.resize(n);
            for (int k = 0; k < LM_MIX_LETTERS; ++k) {
                llama_token tok = m->charTokens.at(kMixLetterKeys[k]);
                m->tokenEmbdPtr[tok] = m->mixLetterEmbd.data() + static_cast<size_t>(k) * n;
            }
            // Also cache <XBU>, <XBC>, <partialMarker> embeddings so mixed word prompts decode in ONE batch.
            const llama_token markers[3] = {m->xbu, m->xbc, m->partialMarker};
            m->markerEmbd.resize(static_cast<size_t>(n) * 3);
            for (int mi = 0; mi < 3; ++mi) {
                if (markers[mi] != LLAMA_TOKEN_NULL) {
                    float *dst = m->markerEmbd.data() + static_cast<size_t>(mi) * n;
                    if (readRow(markers[mi], dst)) m->tokenEmbdPtr[markers[mi]] = dst;
                }
            }
        }
        std::fclose(f);
    }
    gguf_free(g);
}
} // namespace

extern "C" LMModel *lm_open(const char *path, int useMmap) { return lm_open_ex(path, useMmap, 1); }

extern "C" LMModel *lm_open_ex(const char *path, int useMmap, int /*nextWordOnly*/) {
    if (!path || !*path) return nullptr;
    initBackend();

    llama_model_params mp = llama_model_default_params();
    mp.n_gpu_layers = 0; // CPU-only: safe inside iOS keyboard extensions
    static ggml_backend_dev_t cpuDevs[2] = {nullptr, nullptr};
    if (!cpuDevs[0]) cpuDevs[0] = ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_CPU);
    if (cpuDevs[0]) mp.devices = cpuDevs;
    mp.load_mode = useMmap ? LLAMA_LOAD_MODE_MMAP : LLAMA_LOAD_MODE_NONE;
    mp.use_extra_bufts = false; // keep clean mmap pages outside iOS Jetsam phys_footprint
    llama_model *model = llama_model_load_from_file(path, mp);
    if (!model) return nullptr;

    llama_context_params cp = llama_context_default_params();
    cp.n_ctx = kContextSize + kBeamSeqs * kMaxOut;  // prompt cells + the beams' own cells
    cp.n_batch = kBatchSize;
    cp.n_ubatch = kUBatchSize;
    cp.n_seq_max = 1 + kBeamSeqs;
    cp.kv_unified = true;  // beams share the prompt's cells
#if defined(__APPLE__) && TARGET_OS_IPHONE
    // iPhones have 2 P-cores; 4 threads forces 2 workers onto E-cores and stalls barriers.
    cp.n_threads = 2;
    cp.n_threads_batch = 2;
#else
    cp.n_threads = 4;
    cp.n_threads_batch = 4;
#endif
    cp.type_k = GGML_TYPE_Q8_0;
    cp.type_v = GGML_TYPE_Q8_0;
    cp.embeddings = false;
    cp.no_perf = true;
    cp.offload_kqv = false;
    cp.op_offload = false;
    llama_context *ctx = llama_init_from_model(model, cp);
    if (!ctx) {
        llama_model_free(model);
        return nullptr;
    }

    auto *m = new LMModel();
    m->model = model;
    m->ctx = ctx;
    m->vocab = llama_model_get_vocab(model);
    m->batch = llama_batch_ext_init(ctx);
    m->mmap = useMmap != 0;
    if (!m->batch || !m->vocab) {
        delete m;
        return nullptr;
    }
    const int nVocab = llama_vocab_n_tokens(m->vocab);
    for (int i = 0; i < std::min(nVocab, 512); ++i) {
        if (llama_vocab_is_control(m->vocab, i)) m->controlTokens.push_back(i);
    }
    // Correction-capable models: Tippwerk's (`tippwerk.correction`, or legacy `klartyp.correction`
    // in previously exported Tippwerk GGUFs).
    char flag[16] = {0};
    const bool supportsCorrection = (llama_model_meta_val_str(model, "tippwerk.correction", flag, sizeof(flag)) > 0
            || llama_model_meta_val_str(model, "klartyp.correction", flag, sizeof(flag)) > 0)
        && std::strcmp(flag, "0") != 0;
    if (supportsCorrection) {
        std::map<std::string, llama_token> byText;
        for (int i = 0; i < std::min(nVocab, 1024); ++i) {
            const char *t = llama_vocab_get_text(m->vocab, i);
            if (t && t[0] == '<') byText[t] = i;
        }
        auto find = [&](const std::string &name) {
            auto it = byText.find(name);
            return it == byText.end() ? LLAMA_TOKEN_NULL : it->second;
        };
        m->xbu = find("<XBU>");
        m->xbc = find("<XBC>");
        m->xec = find("<XEC>");
        char completion[16] = {0};
        if ((llama_model_meta_val_str(model, "tippwerk.completion", completion, sizeof(completion)) > 0
                || llama_model_meta_val_str(model, "klartyp.completion", completion, sizeof(completion)) > 0)
            && std::strcmp(completion, "0") != 0) {
            m->partialMarker = find("<|reserved_0|>");
        }
        if (m->xbu != LLAMA_TOKEN_NULL && m->xbc != LLAMA_TOKEN_NULL && m->xec != LLAMA_TOKEN_NULL) {
            for (char c = 'A'; c <= 'Z'; ++c) {
                llama_token t = find(std::string("<CHAR_") + c + ">");
                if (t == LLAMA_TOKEN_NULL) { m->charTokens.clear(); break; }
                m->charTokens[std::string(1, c)] = t;
            }
            // Umlauts/ß: dedicated tokens or fallback to base letter.
            const std::pair<const char *, const char *> extra[] = {{"AE", "A"}, {"OE", "O"}, {"UE", "U"}, {"SS", "S"}};
            for (const auto &[name, base] : extra) {
                if (m->charTokens.empty()) break;
                llama_token t = find(std::string("<CHAR_") + name + ">");
                m->charTokens[name] = t != LLAMA_TOKEN_NULL ? t : m->charTokens[base];
            }
            loadMixLetterEmbeddings(m, path);
        }
    }
    return m;
}

extern "C" void lm_close(LMModel *model) { delete model; }

extern "C" int lm_score_words(LMModel *model, const char *context, const char *const *words,
        int count, float *outLogProbs) {
    if (!model || count <= 0 || !outLogProbs) return 0;
    const int nVocab = llama_vocab_n_tokens(model->vocab);
    if (nVocab <= 0) return 0;

    bool hasCtx = false;
    std::vector<llama_token> base = model->contextTokens(context, &hasCtx);
    if (base.empty()) {
        for (int i = 0; i < count; ++i) outLogProbs[i] = -INFINITY;
        return 0;
    }

    // Group words into level-0 (first token after base) and level-1 (second token after each
    // distinct first token). Every word is capped at 2 tokens, so level-0 is 1 decode(base) and
    // ALL level-1 prefixes run in batched multi-sequence passes (1 pass instead of N passes!).
    std::vector<std::pair<int, llama_token>> level0;
    level0.reserve(count);
    std::unordered_map<llama_token, std::vector<std::pair<int, llama_token>>> level1;
    for (int w = 0; w < count; ++w) {
        std::string word = trimBoth(words[w]);
        if (word.empty()) {
            outLogProbs[w] = -INFINITY;
            continue;
        }
        // Standard BPE/GPT-2/Llama tokenizers attach the word-separating space to the start of the
        // next word (" bin", " Stand"); at BOS with empty context, tokenize without leading space.
        std::string pieceText = hasCtx ? (" " + word) : word;
        std::vector<llama_token> toks = model->tokenize(pieceText, false);
        // Cap per-candidate scoring at 2 BPE tokens: distinguishes >99.9% of German/English
        // swipe candidates while avoiding 3-5 extra GPT-2 forward passes on rare long words.
        if (toks.size() > 2) toks.resize(2);
        if (toks.empty() || static_cast<int>(base.size() + toks.size()) > kContextSize) {
            outLogProbs[w] = -INFINITY;
            continue;
        }
        outLogProbs[w] = 0.0f;
        level0.emplace_back(w, toks[0]);
        if (toks.size() == 2) {
            level1[toks[0]].emplace_back(w, toks[1]);
        }
    }

    if (level0.empty()) return 1;
    const float *baseLogits = model->decode(base);
    if (!baseLogits) {
        for (const auto &[w, _] : level0) outLogProbs[w] = -INFINITY;
        return 1;
    }
    const float baseNorm = model->wordNorm(baseLogits, nVocab);
    for (const auto &[w, t] : level0) {
        if (t >= 0 && t < nVocab) outLogProbs[w] = baseLogits[t] - baseNorm;
        else outLogProbs[w] = -INFINITY;
    }

    if (!level1.empty()) {
        // Batch all 2nd-token prefixes using beam sequences 1..kBeamSeqs sharing seq 0's base KV.
        std::vector<std::pair<llama_token, std::vector<std::pair<int, llama_token>>>> items(
                level1.begin(), level1.end());
        llama_memory_t mem = llama_get_memory(model->ctx);
        const llama_pos nextPos = static_cast<llama_pos>(base.size());
        const size_t maxBatch = static_cast<size_t>(std::min(kSetSize, kBatchSize));
        for (size_t off = 0; off < items.size(); off += maxBatch) {
            const size_t chunk = std::min(maxBatch, items.size() - off);
            llama_batch_ext_clear(model->batch);
            std::vector<int32_t> idxs(chunk, -1);
            bool ok = true;
            for (size_t i = 0; i < chunk; ++i) {
                const llama_seq_id sq = static_cast<llama_seq_id>(1 + i);
                llama_memory_seq_rm(mem, sq, -1, -1);
                llama_memory_seq_cp(mem, 0, sq, 0, nextPos);
                const int32_t at = llama_batch_ext_add_token(model->batch, sq, items[off + i].first);
                if (at < 0) { ok = false; break; }
                llama_pos p = nextPos;
                llama_batch_ext_set_pos(model->batch, at, &p);
                llama_batch_ext_set_output_logits(model->batch, at, true);
                idxs[i] = at;
            }
            if (ok && llama_process(model->ctx, LLAMA_PROCESS_TYPE_DECODE, model->batch) == 0) {
                for (size_t i = 0; i < chunk; ++i) {
                    const float *logits = llama_get_logits_ith(model->ctx, idxs[i]);
                    if (!logits) {
                        for (const auto &[w, _] : items[off + i].second) outLogProbs[w] = -INFINITY;
                        continue;
                    }
                    const float norm = model->wordNorm(logits, nVocab);
                    for (const auto &[w, t] : items[off + i].second) {
                        if (t >= 0 && t < nVocab) outLogProbs[w] += logits[t] - norm;
                        else outLogProbs[w] = -INFINITY;
                    }
                }
            } else {
                for (size_t i = 0; i < chunk; ++i) {
                    for (const auto &[w, _] : items[off + i].second) outLogProbs[w] = -INFINITY;
                }
            }
            for (size_t i = 0; i < chunk; ++i) {
                llama_memory_seq_rm(mem, static_cast<llama_seq_id>(1 + i), -1, -1);
            }
        }
        model->lastLogitsIdx = -1; // logits buffer was overwritten; seq 0 KV stays intact!
    }
    return 1;
}

extern "C" int lm_predict_next(LMModel *model, const char *context, LMResult *outResults,
        int maxResults) {
    if (!model || !outResults || maxResults <= 0) return 0;
    const int nVocab = llama_vocab_n_tokens(model->vocab);
    if (nVocab <= 0) return 0;

    bool hasCtx = false;
    std::vector<llama_token> base = model->contextTokens(context, &hasCtx);
    const float *logits = model->decode(base);
    if (!logits) return 0;

    // Softmax normalizer + fast thresholded top-K token selection (typically < 200 tokens pass
    // the mx - 12.0 threshold out of ~50k vocab, avoiding 50k control checks & pairs).
    float mx = -INFINITY;
    const float norm = model->wordNorm(logits, nVocab, &mx);

    constexpr int kTopK = 40;
    auto &top = model->topBuf;
    top.clear();
    const float cutoff = mx - 12.0f;
    for (int i = 0; i < nVocab; ++i) {
        const float v = logits[i];
        if (v > cutoff && !llama_vocab_is_control(model->vocab, i)) {
            top.emplace_back(v, static_cast<llama_token>(i));
        }
    }
    if (static_cast<int>(top.size()) < kTopK) {
        top.clear();
        for (int i = 0; i < nVocab; ++i) {
            if (!llama_vocab_is_control(model->vocab, i)) {
                top.emplace_back(logits[i], static_cast<llama_token>(i));
            }
        }
    }
    const size_t k = std::min<size_t>(kTopK, top.size());
    std::partial_sort(top.begin(), top.begin() + k, top.end(),
            [](const auto &a, const auto &b) { return a.first > b.first; });

    int written = 0;
    std::set<std::string> seen;
    for (size_t i = 0; i < k && written < maxResults; ++i) {
        llama_token tok = top[i].second;
        std::string p = model->piece(tok);
        if (p.empty()) continue;
        // After a space-separated context, require the next word to begin with a word boundary.
        if (hasCtx) {
            if (!isLeadingSpace(p)) continue;
            p.erase(p.begin());
        }
        if (p.empty()) continue;
        // Must start with a letter and contain only word characters.
        bool valid = true;
        for (unsigned char c : p) {
            if (!isWordContinuationByte(c)) { valid = false; break; }
        }
        if (!valid) continue;

        float logProb = top[i].first - norm;

        // Only probe continuation tokens when the first piece is a short stem (<= 3 bytes)
        // that isn't a standalone function word — avoids 3 extra full GPT-2 forward passes on
        // every next-word prediction ("den", "die", "das", "nicht", ...).
        std::string fullWord = p;
        if (p.size() <= 3 && !isCompleteShortWord(p)) {
            std::vector<llama_token> seq = base;
            seq.push_back(tok);
            for (int step = 0; step < 2 && seq.size() + 1 < kContextSize; ++step) {
                const float *nextLogits = model->decode(seq);
                if (!nextLogits) break;
                float bestVal = -INFINITY;
                vDSP_Length bestIdx = 0;
                vDSP_maxvi(nextLogits, 1, &bestVal, &bestIdx, static_cast<vDSP_Length>(nVocab));
                int bestTok = static_cast<int>(bestIdx);
                if (llama_vocab_is_control(model->vocab, bestTok)) break;
                std::string np = model->piece(bestTok);
                if (np.empty() || isLeadingSpace(np)) break;
                bool cont = true;
                for (unsigned char c : np) {
                    if (!isWordContinuationByte(c)) { cont = false; break; }
                }
                if (!cont) break;
                fullWord += np;
                seq.push_back(bestTok);
            }
        }

        if (fullWord.size() < 2 || fullWord.size() >= LM_MAX_WORD_BYTES) continue;
        std::string lower = fullWord;
        for (char &c : lower) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
        if (!seen.insert(lower).second) continue;

        copyString(outResults[written].word, LM_MAX_WORD_BYTES, fullWord);
        outResults[written].probability = std::exp(logProb);
        written++;
    }
    return written;
}

extern "C" int lm_supports_correction(LMModel *model) {
    return model && !model->charTokens.empty() ? 1 : 0;
}

namespace {
/// Typed text -> <CHAR_*> tokens (letters incl. ä ö ü ß, case-insensitive); empty if unsupported.
std::vector<llama_token> charTokensFor(const LMModel *m, const std::string &typed) {
    std::vector<llama_token> out;
    for (size_t i = 0; i < typed.size();) {
        unsigned char c = static_cast<unsigned char>(typed[i]);
        std::string key;
        if (c < 0x80) {
            if (!std::isalpha(c)) return {};
            key = std::string(1, static_cast<char>(std::toupper(c)));
            i += 1;
        } else if (c == 0xC3 && i + 1 < typed.size()) {
            switch (static_cast<unsigned char>(typed[i + 1])) {
                case 0xA4: case 0x84: key = "AE"; break; // ä Ä
                case 0xB6: case 0x96: key = "OE"; break; // ö Ö
                case 0xBC: case 0x9C: key = "UE"; break; // ü Ü
                case 0x9F: key = "SS"; break;            // ß
                default: return {};
            }
            i += 2;
        } else {
            return {};
        }
        auto it = m->charTokens.find(key);
        if (it == m->charTokens.end()) return {};
        out.push_back(it->second);
    }
    return out;
}
} // namespace

namespace {
int correctWith(LMModel *model, const char *context, const std::vector<llama_token> &chars,
        LMResult *outResults, int maxResults, llama_token endMarker);
bool mixChars(LMModel *model, const float *weights, int nPositions, std::vector<llama_token> &chars);
} // namespace

extern "C" int lm_correct(LMModel *model, const char *context, const char *typed, LMResult *outResults,
        int maxResults) {
    if (!lm_supports_correction(model) || !typed || !outResults || maxResults <= 0) return 0;
    return correctWith(model, context, charTokensFor(model, typed), outResults, maxResults, model->xbc);
}

extern "C" int lm_supports_completion(LMModel *model) {
    return lm_supports_correction(model) && model->partialMarker != LLAMA_TOKEN_NULL ? 1 : 0;
}

extern "C" int lm_complete(LMModel *model, const char *context, const char *typed, LMResult *outResults,
        int maxResults) {
    if (!lm_supports_completion(model) || !typed || !outResults || maxResults <= 0) return 0;
    return correctWith(model, context, charTokensFor(model, typed), outResults, maxResults, model->partialMarker);
}

extern "C" int lm_complete_mix(LMModel *model, const char *context, const float *weights, int nPositions,
        LMResult *outResults, int maxResults) {
    std::vector<llama_token> chars;
    if (!lm_supports_completion(model) || !outResults || maxResults <= 0
        || !mixChars(model, weights, nPositions, chars)) return 0;
    return correctWith(model, context, chars, outResults, maxResults, model->partialMarker);
}

extern "C" void lm_set_threads(LMModel *model, int nThreads) {
    if (model && nThreads > 0) llama_set_n_threads(model->ctx, nThreads, nThreads);
}

extern "C" float lm_key_mix_sigma(LMModel *model) {
    return model && !model->mixLetterEmbd.empty() ? model->keyMixSigma : 0.0f;
}

extern "C" int lm_correct_mix(LMModel *model, const char *context, const float *weights, int nPositions,
        LMResult *outResults, int maxResults) {
    std::vector<llama_token> chars;
    if (!lm_supports_correction(model) || !outResults || maxResults <= 0
        || !mixChars(model, weights, nPositions, chars)) return 0;
    return correctWith(model, context, chars, outResults, maxResults, model->xbc);
}

namespace {
/// Key mixes -> <CHAR_*> tokens or pseudo tokens for mixed embeddings (registered in model->mixRows).
bool mixChars(LMModel *model, const float *weights, int nPositions, std::vector<llama_token> &chars) {
    if (model->mixLetterEmbd.empty() || !weights || nPositions <= 0 || nPositions > 24) return false;
    const int n = model->nEmbd;
    if (static_cast<int>(model->mixScratch.size()) < n) model->mixScratch.resize(n);
    chars.clear();
    chars.reserve(nPositions);
    for (int i = 0; i < nPositions; ++i) {
        const float *w = weights + static_cast<size_t>(i) * LM_MIX_LETTERS;
        float total = 0.0f, best = 0.0f;
        int bestK = -1;
        for (int k = 0; k < LM_MIX_LETTERS; ++k) {
            if (w[k] <= 0.0f) continue;
            total += w[k];
            if (w[k] > best) { best = w[k]; bestK = k; }
        }
        if (bestK < 0) return false;
        if (best >= total * 0.999f) {  // a single key: the plain <CHAR_*> token
            chars.push_back(model->charTokens.at(kMixLetterKeys[bestK]));
            continue;
        }
        float *row = model->mixScratch.data();
        std::memset(row, 0, static_cast<size_t>(n) * sizeof(float));
        uint32_t h = 2166136261u;
        const float invTotal = 1.0f / total;
        for (int k = 0; k < LM_MIX_LETTERS; ++k) {
            if (w[k] <= 0.0f) continue;
            const float a = w[k] * invTotal;
            vDSP_vsma(model->mixLetterEmbd.data() + static_cast<size_t>(k) * n, 1, &a, row, 1, row, 1, n);
            const uint32_t q = static_cast<uint32_t>(k * 1000 + std::lround(a * 999.0f));
            h = (h ^ q) * 16777619u;
        }
        llama_token id = kMixTokenBase + static_cast<llama_token>(h & 0x3FFFFF);
        auto it = model->mixRows.find(id);
        if (it != model->mixRows.end()) {
            if (std::memcmp(it->second.data(), row, static_cast<size_t>(n) * sizeof(float)) != 0) {
                std::memcpy(it->second.data(), row, static_cast<size_t>(n) * sizeof(float));
                model->activeTokens.clear();
                model->lastLogitsIdx = -1;
                model->sparePrompt.clear();
            }
        } else {
            model->mixRows.emplace(id, std::vector<float>(row, row + n));
        }
        chars.push_back(id);
    }
    if (model->mixRows.size() > 256) {  // bound memory (< 0.5 MB): drop rows not used by this call
        std::unordered_map<llama_token, std::vector<float>> keep;
        for (llama_token t : chars) if (t >= kMixTokenBase) keep[t] = std::move(model->mixRows[t]);
        model->mixRows = std::move(keep);
        model->activeTokens.clear();
        model->lastLogitsIdx = -1;
        model->sparePrompt.clear();
    }
    return true;
}

int correctWith(LMModel *model, const char *context, const std::vector<llama_token> &chars,
        LMResult *outResults, int maxResults, llama_token endMarker) {
    const int nVocab = llama_vocab_n_tokens(model->vocab);
    if (chars.empty() || chars.size() > 24) return 0;

    std::vector<llama_token> prompt = model->contextTokens(context, nullptr);
    const size_t room = kContextSize - chars.size() - 2 - kMaxOut;
    if (prompt.size() > room) {
        std::vector<llama_token> tail(prompt.begin(), prompt.begin() + 1); // keep BOS
        tail.insert(tail.end(), prompt.end() - static_cast<long>(room - 1), prompt.end());
        prompt = std::move(tail);
    }
    prompt.push_back(model->xbu);
    prompt.insert(prompt.end(), chars.begin(), chars.end());
    prompt.push_back(endMarker);

    auto emit = [&](std::vector<std::pair<std::string, float>> done) {
        std::sort(done.begin(), done.end(), [](const auto &a, const auto &c) { return a.second > c.second; });
        int written = 0;
        std::set<std::string> seen;
        for (const auto &[word, lp] : done) {
            if (written >= maxResults) break;
            if (!seen.insert(word).second) continue;
            copyString(outResults[written].word, LM_MAX_WORD_BYTES, word);
            outResults[written].probability = std::exp(lp);
            written++;
        }
        return written;
    };
    if (!model->sparePrompt.empty() && prompt == model->sparePrompt) {
        model->sparePrompt.clear();
        return emit(std::move(model->spareDone));
    }
    model->sparePrompt.clear();
    // A correction also searches the completion of the same letters (group 1): its prompt differs
    // only in the last token, so it starts from a copy of the shared prefix one step later.
    const bool withCompletion = endMarker == model->xbc && model->partialMarker != LLAMA_TOKEN_NULL;

    // Beam search. The prompt is decoded in sequence 0 (prefix-cached across calls).
    // When `withCompletion` is active AND the uncached suffix fits in half a batch (true on every
    // letter typed after the first!), decode BOTH seq 0 ([..., <XBC>]) AND seq 1 ([..., <partialMarker>])
    // in ONE SINGLE llama_process call, saving an entire forward pass over all model weights!
    llama_memory_t mem = llama_get_memory(model->ctx);
    auto clearBeams = [&] {
        for (int sq = 1; sq <= kBeamSeqs; ++sq) llama_memory_seq_rm(mem, sq, -1, -1);
        model->lastLogitsIdx = -1;  // the logits buffer now belongs to the beam batches
    };
    clearBeams();

    struct Beam { std::vector<llama_token> toks; float lp; llama_seq_id seq; const float *logits; int group; };
    std::vector<Beam> beams;
    bool starter = withCompletion;  // group 1's first token (partialMarker) still to decode

    // Fast dual-prompt Pass 0: check if we can decode seq 0 (<XBC>) and seq 1 (<partialMarker>) together.
    size_t commonPrefix = 0;
    {
        const size_t lim = std::min(prompt.size(), model->activeTokens.size());
        while (commonPrefix < lim && prompt[commonPrefix] == model->activeTokens[commonPrefix]) ++commonPrefix;
        if (commonPrefix == prompt.size()) commonPrefix = prompt.size() - 1;
    }
    const size_t suffixLen = prompt.size() - commonPrefix;
    bool dualDone = false;
    if (withCompletion && suffixLen >= 1 && suffixLen * 2 <= static_cast<size_t>(kBatchSize)) {
        auto embdPtrFor = [&](llama_token tok) -> const float * {
            if (tok >= kMixTokenBase) {
                auto it = model->mixRows.find(tok);
                return it != model->mixRows.end() ? it->second.data() : nullptr;
            }
            auto it = model->tokenEmbdPtr.find(tok);
            return it != model->tokenEmbdPtr.end() ? it->second : nullptr;
        };
        bool hasMix = false, allHaveEmbd = true;
        for (size_t i = commonPrefix; i < prompt.size(); ++i) {
            if (prompt[i] >= kMixTokenBase) hasMix = true;
            if (!embdPtrFor(prompt[i])) allHaveEmbd = false;
        }
        if (!embdPtrFor(model->partialMarker)) allHaveEmbd = false;
        if (!hasMix || allHaveEmbd) {
            if (commonPrefix == 0) {
                llama_memory_clear(mem, true);
            } else {
                llama_memory_seq_rm(mem, 0, static_cast<llama_pos>(commonPrefix), -1);
                llama_memory_seq_cp(mem, 0, 1, 0, static_cast<llama_pos>(commonPrefix));
            }
            llama_batch_ext_clear(model->batch);
            int32_t idx0 = -1, idx1 = -1;
            bool ok = true;
            for (size_t i = commonPrefix; i < prompt.size() && ok; ++i) {
                const bool isLast = (i + 1 == prompt.size());
                const llama_token t0 = prompt[i];
                const llama_token t1 = isLast ? model->partialMarker : prompt[i];
                llama_pos pos = static_cast<llama_pos>(i);
                int32_t a0, a1;
                if (hasMix) {
                    a0 = llama_batch_ext_add_embd(model->batch, 0, llama_embd{embdPtrFor(t0), 1, static_cast<size_t>(model->nEmbd)});
                    a1 = llama_batch_ext_add_embd(model->batch, 1, llama_embd{embdPtrFor(t1), 1, static_cast<size_t>(model->nEmbd)});
                } else {
                    a0 = llama_batch_ext_add_token(model->batch, 0, t0);
                    a1 = llama_batch_ext_add_token(model->batch, 1, t1);
                }
                if (a0 < 0 || a1 < 0) { ok = false; break; }
                llama_batch_ext_set_pos(model->batch, a0, &pos);
                llama_batch_ext_set_pos(model->batch, a1, &pos);
                llama_batch_ext_set_output_logits(model->batch, a0, isLast);
                llama_batch_ext_set_output_logits(model->batch, a1, isLast);
                if (isLast) { idx0 = a0; idx1 = a1; }
            }
            if (ok && llama_process(model->ctx, LLAMA_PROCESS_TYPE_DECODE, model->batch) == 0) {
                model->activeTokens = prompt;
                model->lastLogitsIdx = -1;
                const float *l0 = llama_get_logits_ith(model->ctx, idx0);
                const float *l1 = llama_get_logits_ith(model->ctx, idx1);
                if (l0 && l1) {
                    beams.push_back({{}, 0.0f, 0, l0, 0});
                    beams.push_back({{}, 0.0f, 1, l1, 1});
                    starter = false;
                    dualDone = true;
                }
            } else {
                clearBeams();
                model->activeTokens.clear();
            }
        }
    }
    if (!dualDone) {
        const float *promptLogits = model->decode(prompt);
        if (!promptLogits) return 0;
        clearBeams();
        beams.push_back({{}, 0.0f, 0, promptLogits, 0});
    }

    std::vector<std::pair<std::string, float>> done[kGroups];
    float doneProbSum[kGroups] = {0.0f, 0.0f};
    const bool tightFloors = maxResults <= 3;
    const float groupMinLP[kGroups] = {
        tightFloors ? -3.05f : -4.0f,   // Suggester uses >= 0.05 (ln = -2.996)
        tightFloors ? -2.35f : -3.4f    // Suggester uses >= 0.10 (ln = -2.303)
    };
    const float groupMinProb[kGroups] = {
        tightFloors ? 0.048f : 0.018f,
        tightFloors ? 0.098f : 0.033f
    };
    int set = 0;
    for (int step = 0; !beams.empty() || starter; ++step) {
        struct Cand { size_t parent; llama_token tok; float lp; };
        std::vector<Cand> next[kGroups];
        for (size_t bi = 0; bi < beams.size(); ++bi) {
            const Beam &b = beams[bi];
            const float *logits = b.logits;
            constexpr size_t k = kBeam + 2;
            std::pair<float, llama_token> top[k];
            size_t nTop = 0;
            const float norm = logSumExpAndTopK(logits, nVocab, model->scratch, top, nTop);
            for (size_t j = 0; j < nTop; ++j) {
                const llama_token t = top[j].second;
                const float lp = b.lp + top[j].first - norm;
                if (t == model->xec) {
                    if (b.toks.empty()) continue;
                    std::string word;
                    for (llama_token bt : b.toks) word += model->piece(bt);
                    word = trimBoth(word.c_str());
                    if (!word.empty() && word.size() < LM_MAX_WORD_BYTES) {
                        done[b.group].emplace_back(std::move(word), lp);
                        doneProbSum[b.group] += std::exp(lp);
                    }
                    continue;
                }
                if (llama_vocab_is_control(model->vocab, t) || t == model->xbu || t == model->xbc
                    || t == model->partialMarker) continue;
                std::string p = model->piece(t);
                if (p.empty() || (b.toks.empty() && !isLeadingSpace(p))) continue;
                next[b.group].push_back({bi, t, lp});
            }
        }
        // Exact branch-and-bound + probability-mass pruning:
        // 1) Token log-probs are <= 0, so a beam's lp can never increase.
        // 2) Finished sequences in `done[g]` are mutually disjoint, so ALL remaining beams combined
        //    have probability <= `remMass = 1 - doneProbSum[g]`. Once `remMass < groupMinProb[g]`,
        //    no unfinished beam can possibly cross Suggester's probability floor!
        std::vector<Cand> survivors;
        for (int g = 0; g < kGroups; ++g) {
            auto &n = next[g];
            if (n.empty()) continue;
            if (!done[g].empty() && (1.0f - doneProbSum[g]) < groupMinProb[g]) continue;
            std::sort(n.begin(), n.end(), [](const Cand &a, const Cand &c) { return a.lp > c.lp; });
            if (n.size() > kBeam) n.resize(kBeam);
            float cutoff = groupMinLP[g];
            if (!done[g].empty()) {
                float best = -INFINITY;
                for (const auto &d : done[g]) best = std::max(best, d.second);
                cutoff = std::max(cutoff, best - 3.6f);
                if (static_cast<int>(done[g].size()) >= maxResults) {
                    std::vector<float> lps;
                    lps.reserve(done[g].size());
                    for (const auto &d : done[g]) lps.push_back(d.second);
                    std::nth_element(lps.begin(), lps.begin() + (maxResults - 1), lps.end(), std::greater<float>());
                    const float nthLP = lps[maxResults - 1];
                    if ((1.0f - doneProbSum[g]) <= std::exp(nthLP)) continue;
                    cutoff = std::max(cutoff, nthLP);
                }
                n.erase(std::remove_if(n.begin(), n.end(),
                        [&](const Cand &x) { return x.lp <= cutoff; }), n.end());
            } else {
                // Keep at least the single best beam (down to -5.5) when nothing has finished yet.
                size_t keep = 0;
                for (size_t i = 0; i < n.size(); ++i) {
                    if (n[i].lp >= cutoff || (i == 0 && n[i].lp >= -5.5f)) keep = i + 1;
                    else break;
                }
                n.resize(keep);
            }
            // A beam may grow to kMaxOut - 1 tokens (its end marker needs one more decode).
            for (const Cand &c : n) if (beams[c.parent].toks.size() + 1 < kMaxOut) survivors.push_back(c);
        }
        if (survivors.empty() && !starter) break;

        // Decode the survivors' new tokens: beam i goes to sequence 1 + set*kSetSize + i.
        set ^= 1;
        std::vector<Beam> nb;
        llama_batch_ext_clear(model->batch);
        bool ok = true;
        std::vector<int32_t> idx;
        auto add = [&](llama_seq_id sq, llama_token tok, llama_pos pos) {
            const int32_t at = llama_batch_ext_add_token(model->batch, sq, tok);
            if (at < 0) return false;
            llama_batch_ext_set_pos(model->batch, at, &pos);
            llama_batch_ext_set_output_logits(model->batch, at, true);
            idx.push_back(at);
            return true;
        };
        for (size_t i = 0; i < survivors.size() && ok; ++i) {
            const Beam &parent = beams[survivors[i].parent];
            const llama_seq_id sq = 1 + set * kSetSize + static_cast<llama_seq_id>(i);
            llama_memory_seq_rm(mem, sq, -1, -1);
            llama_memory_seq_cp(mem, parent.seq, sq, -1, -1);
            ok = add(sq, survivors[i].tok, static_cast<llama_pos>(prompt.size() + parent.toks.size()));
            Beam b{parent.toks, survivors[i].lp, sq, nullptr, parent.group};
            b.toks.push_back(survivors[i].tok);
            nb.push_back(std::move(b));
        }
        if (starter && ok) {  // survivors.size() <= kBeam here, so this slot is free
            const llama_seq_id sq = 1 + set * kSetSize + static_cast<llama_seq_id>(survivors.size());
            llama_memory_seq_rm(mem, sq, -1, -1);
            llama_memory_seq_cp(mem, 0, sq, 0, static_cast<llama_pos>(prompt.size() - 1));
            ok = add(sq, model->partialMarker, static_cast<llama_pos>(prompt.size() - 1));
            nb.push_back({{}, 0.0f, sq, nullptr, 1});
            starter = false;
        }
        if (!ok || llama_process(model->ctx, LLAMA_PROCESS_TYPE_DECODE, model->batch) != 0) {
            clearBeams();
            model->activeTokens.clear();  // unknown cache state
            return 0;
        }
        for (size_t i = 0; i < nb.size(); ++i) nb[i].logits = llama_get_logits_ith(model->ctx, idx[i]);
        // The previous set is no longer needed.
        for (int i = 0; i < kSetSize; ++i) llama_memory_seq_rm(mem, 1 + (set ^ 1) * kSetSize + i, -1, -1);
        beams = std::move(nb);
    }
    clearBeams();

    if (withCompletion) {
        model->sparePrompt = prompt;
        model->sparePrompt.back() = model->partialMarker;
        model->spareDone = std::move(done[1]);
    }
    return emit(std::move(done[0]));
}
} // namespace

extern "C" void lm_describe(LMModel *model, char *buf, size_t bufSize) {
    if (!model) return copyString(buf, bufSize, "");
    char desc[128] = {0};
    llama_model_desc(model->model, desc, sizeof(desc));
    char out[512];
    snprintf(out, sizeof(out),
            "%s | params=%.1fM | weights=%.1f MB | vocab=%d | n_embd=%d | n_ctx=%u | mmap=%d",
            desc, llama_model_n_params(model->model) / 1e6,
            llama_model_size(model->model) / 1048576.0,
            llama_vocab_n_tokens(model->vocab), llama_model_n_embd(model->model),
            llama_n_ctx(model->ctx), model->mmap ? 1 : 0);
    copyString(buf, bufSize, out);
}

extern "C" void lm_debug_tokenize(LMModel *model, const char *text, char *buf, size_t bufSize) {
    if (!model || !text) return copyString(buf, bufSize, "");
    std::string out;
    for (llama_token t : model->tokenize(text, false)) {
        out += std::to_string(t) + ":[" + model->piece(t) + "] ";
    }
    copyString(buf, bufSize, out);
}

extern "C" void lm_set_verbose(int verbose) { gVerbose = verbose != 0; }
