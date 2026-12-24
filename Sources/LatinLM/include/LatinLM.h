// Plain C bridge over upstream llama.cpp (MIT) for on-device keyboard next-word prediction
// and candidate word context scoring. Works with any standard causal GGUF model (GPT-2, Llama,
// SmolLM, Qwen, etc.).
#ifndef LATINLM_H
#define LATINLM_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define LM_MAX_WORD_BYTES 96
#define LM_MAX_RESULTS 8

typedef struct LMModel LMModel;

typedef struct {
    char word[LM_MAX_WORD_BYTES];
    float probability;
} LMResult;

/// Loads a standard GGUF language model on CPU (`useMmap = 1` keeps clean weight pages outside
/// iOS Jetsam phys_footprint). Returns NULL on failure.
LMModel *lm_open(const char *path, int useMmap);
/// Compatibility entry point (`nextWordOnly` is ignored; no extra embedding copy is kept).
LMModel *lm_open_ex(const char *path, int useMmap, int nextWordOnly);
void lm_close(LMModel *model);

/// Next-word predictions after `context` (sorted by probability, best first).
/// Returns the number of results written (<= maxResults).
int lm_predict_next(LMModel *model, const char *context, LMResult *outResults, int maxResults);

/// log P(word | context) for each candidate word, reusing the KV cache across shared prefixes.
/// Returns 1 on success.
int lm_score_words(LMModel *model, const char *context, const char *const *words, int count,
        float *outLogProbs);

/// 1 if the model was trained for in-model correction (Tippwerk: `<XBU>`, `<CHAR_*>`, `<XBC>`,
/// `<XEC>` tokens, scripts/typo_noise.py), else 0.
int lm_supports_correction(LMModel *model);

/// In-model autocorrect: the words the user most likely meant by the typed letters
/// `typed` after `context` (beam search from `<XBC>` to `<XEC>`; may contain a space for split
/// words). `probability` = P(candidate | context, typed letters). Best first; returns the count.
int lm_correct(LMModel *model, const char *context, const char *typed, LMResult *outResults, int maxResults);

/// Key mixes: the typed letters as weighted mixes of nearby keys instead of single letters.
/// Letter order of the weights: a-z, ä, ö, ü, ß.
#define LM_MIX_LETTERS 30
/// Touch spread (in key units) the model was trained with for key mixes; 0 if it wasn't (or the
/// letter embeddings could not be read).
float lm_key_mix_sigma(LMModel *model);
/// Threads for decoding (default 4). Not thread-safe: call from the thread that uses the model.
void lm_set_threads(LMModel *model, int nThreads);
/// Like lm_correct, with weights[i * LM_MIX_LETTERS + k] = weight of letter k for typed position i.
int lm_correct_mix(LMModel *model, const char *context, const float *weights, int nPositions,
                   LMResult *outResults, int maxResults);

/// Completion while typing (models trained on words cut mid-typing): what whole word the user is
/// most likely typing, given the (possibly mistyped) letters so far.
int lm_supports_completion(LMModel *model);
int lm_complete(LMModel *model, const char *context, const char *typed, LMResult *outResults, int maxResults);
int lm_complete_mix(LMModel *model, const char *context, const float *weights, int nPositions,
                    LMResult *outResults, int maxResults);

/// Human-readable model summary (arch, params, weight size, vocab, n_ctx, mmap).
void lm_describe(LMModel *model, char *buf, size_t bufSize);

/// Diagnostics: "id:[piece] ..." for the model's tokenization of `text`.
void lm_debug_tokenize(LMModel *model, const char *text, char *buf, size_t bufSize);

/// Enables/disables llama.cpp log output (default off).
void lm_set_verbose(int verbose);

#ifdef __cplusplus
}
#endif

#endif // LATINLM_H
