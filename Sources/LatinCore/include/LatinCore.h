// Plain C API over the upstream AOSP LatinIME C++ dictionary + suggestion engine (Apache 2.0).
// Swift talks to this; it replaces the Android JNI glue used on Android.
#ifndef LATINCORE_H
#define LATINCORE_H

#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

#define LC_MAX_WORD_LENGTH 48
#define LC_MAX_RESULTS 18
#define LC_MAX_PREV_WORDS 3

// Opaque handles.
typedef struct LCDictionary LCDictionary;
typedef struct LCKeyboard LCKeyboard;

// ---- Dictionary ----------------------------------------------------------------------------
// Opens a binary dictionary (AOSP v2 single-file or v4) read-only via mmap.
// offset/size: byte range inside the file (0, file size for whole-file dicts).
LCDictionary *lc_dictionary_open(const char *path, int64_t offset, int64_t size);
void lc_dictionary_close(LCDictionary *dict);

// Returns unigram probability (0..255), or -1 if the word is not in the dictionary.
int lc_dictionary_get_probability(LCDictionary *dict, const int32_t *codePoints, int count);
// Max probability over exact matches ignoring case/accents ("strict" valid-word check), or -1.
int lc_dictionary_get_max_probability_of_exact_matches(LCDictionary *dict,
        const int32_t *codePoints, int count);
// Word enumeration: pass token 0 first, then the returned token; 0 means this was the last
// word. outCodePoints needs room for 48 code points.
int lc_dictionary_next_word(LCDictionary *dict, int token, int32_t *outCodePoints, int *outCount);
// Same as lc_dictionary_next_word, also writing the word's unigram probability (0..255, or -1)
// in a single bridge call (avoids a second Swift->C lookup per word when building swipe tries).
int lc_dictionary_next_word_with_prob(LCDictionary *dict, int token, int32_t *outCodePoints,
        int *outCount, int *outProb);

// ---- Updatable (user history) dictionary -----------------------------------------------------
// Creates an empty v4 dictionary directory at dirPath with a forgetting curve (like AOSP's
// UserHistoryDictionary). Returns false on failure. Overwrites nothing: fails if it exists.
bool lc_dictionary_create_user_history(const char *dirPath, const char *locale);
// Opens a v4 dictionary directory for reading and writing.
LCDictionary *lc_dictionary_open_updatable(const char *dirPath);

typedef struct LCNgramContext LCNgramContext;
// Learns that `word` was typed after the n-gram context (AOSP updateEntriesForWordWithNgramContext).
// isValid=false: a word unknown to the main dictionaries; it only becomes a valid word after it
// has been typed several times (forgetting curve). timestamp: seconds since 1970.
bool lc_dictionary_update_entries(LCDictionary *dict, const LCNgramContext *ngram,
        const int32_t *codePoints, int count, bool isValid, int32_t timestamp);
bool lc_dictionary_remove_unigram(LCDictionary *dict, const int32_t *codePoints, int count);
// Writes pending changes to dirPath (runs GC/decay first when needed).
bool lc_dictionary_flush(LCDictionary *dict, const char *dirPath);

// ---- Keyboard geometry (ProximityInfo) -----------------------------------------------------
typedef struct {
    int32_t code;  // Unicode code point produced by the key (letters/punctuation only)
    int32_t x, y, width, height;  // hit box in keyboard pixel coordinates
} LCKey;

// Builds the native ProximityInfo for the given key geometry. Proximity grid is computed here
// (port of ProximityInfo.computeNearestNeighbors from the Java side).
LCKeyboard *lc_keyboard_create(int32_t keyboardWidth, int32_t keyboardHeight,
        int32_t mostCommonKeyWidth, int32_t mostCommonKeyHeight,
        const LCKey *keys, int keyCount);
void lc_keyboard_destroy(LCKeyboard *keyboard);
// The native latinime::ProximityInfo* (for the LM bridge, which takes it as an opaque handle).
void *lc_keyboard_proximity_info(LCKeyboard *keyboard);

// ---- Suggestions ---------------------------------------------------------------------------
typedef struct {
    int32_t codePoints[LC_MAX_WORD_LENGTH];
    int32_t length;
    int32_t score;
    int32_t kindAndFlags;  // SuggestedWordInfo.KIND_* | KIND_FLAG_*
} LCSuggestion;

struct LCNgramContext {
    // Previous words, most recent first (n=1 is the word just before the cursor).
    const int32_t *prevWords[LC_MAX_PREV_WORDS];
    int32_t prevWordLengths[LC_MAX_PREV_WORDS];
    bool prevIsBeginningOfSentence[LC_MAX_PREV_WORDS];
    int32_t prevWordCount;
};

// inputSize == 0 => next-word predictions from the n-gram context.
// xs/ys may be NULL (then coordinates are treated as unknown => -1).
// Returns number of suggestions written to out (<= maxOut, <= LC_MAX_RESULTS).
// outAutoCommitConfidence may be NULL.
int lc_get_suggestions(LCDictionary *dict, LCKeyboard *keyboard,
        const int32_t *inputCodePoints, const int32_t *xs, const int32_t *ys, int inputSize,
        const LCNgramContext *ngram, bool blockOffensive, float weightForLocale,
        LCSuggestion *out, int maxOut);

// Gesture (swipe) input: the sampled finger path in keyboard pixels, times in ms since the
// gesture started (AOSP gesture suggest policy).
int lc_get_gesture_suggestions(LCDictionary *dict, LCKeyboard *keyboard,
        const int32_t *xs, const int32_t *ys, const int32_t *times, int pointCount,
        const LCNgramContext *ngram, bool blockOffensive, float weightForLocale,
        LCSuggestion *out, int maxOut);

// AutocorrectionThresholdUtils::calcNormalizedScore - used to decide auto-correction.
float lc_calc_normalized_score(const int32_t *before, int beforeLength,
        const int32_t *after, int afterLength, int score);

#ifdef __cplusplus
}
#endif

#endif // LATINCORE_H
