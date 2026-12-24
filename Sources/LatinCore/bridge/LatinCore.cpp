// C bridge over the upstream LatinIME core. Replaces the Android JNI glue
// (Android JNI entry points) with plain C entry points for Swift.
#include "LatinCore.h"

#include <algorithm>
#include <ctime>
#include <string>
#include <cmath>
#include <memory>
#include <vector>

#include "defines.h"
#include "jni.h"
#include "dictionary/property/ngram_context.h"
#include "dictionary/header/header_read_write_utils.h"
#include "dictionary/property/historical_info.h"
#include "dictionary/structure/dictionary_structure_with_buffer_policy_factory.h"
#include "dictionary/utils/dict_file_writing_utils.h"
#include "suggest/core/dictionary/dictionary.h"
#include "suggest/core/layout/proximity_info.h"
#include "suggest/core/result/suggestion_results.h"
#include "suggest/core/session/dic_traverse_session.h"
#include "suggest/core/suggest_options.h"
#include "utils/autocorrection_threshold_utils.h"
#include "utils/int_array_view.h"

using namespace latinime;

static_assert(LC_MAX_WORD_LENGTH == MAX_WORD_LENGTH, "word length mismatch");
static_assert(LC_MAX_RESULTS == MAX_RESULTS, "max results mismatch");

namespace {
// One shared fake env. It is stateless; the methods only operate on the objects passed in.
JNIEnv gEnv;

// Same values as the Java side (KeyboardParams / ProximityInfo).
constexpr int kGridWidth = 32;
constexpr int kGridHeight = 16;
constexpr float kSearchDistance = 1.2f;
constexpr int kCodeSpace = ' ';

// Builds the native NgramContext from the C struct. Storage must outlive the returned context,
// so the caller passes the buffers.
struct NgramStorage {
    int words[MAX_PREV_WORD_COUNT_FOR_N_GRAM][MAX_WORD_LENGTH];
    int lens[MAX_PREV_WORD_COUNT_FOR_N_GRAM] = {0};
    bool bos[MAX_PREV_WORD_COUNT_FOR_N_GRAM] = {false};
    size_t count = 0;
};

NgramContext makeNgramContext(const LCNgramContext *ngram, NgramStorage *st) {
    if (ngram) {
        st->count = static_cast<size_t>(std::min<int>(
                std::min<int>(ngram->prevWordCount, LC_MAX_PREV_WORDS),
                MAX_PREV_WORD_COUNT_FOR_N_GRAM));
        for (size_t i = 0; i < st->count; ++i) {
            const int len = std::min<int>(ngram->prevWordLengths[i], MAX_WORD_LENGTH);
            st->lens[i] = len;
            st->bos[i] = ngram->prevIsBeginningOfSentence[i];
            if (len > 0 && ngram->prevWords[i]) {
                std::copy(ngram->prevWords[i], ngram->prevWords[i] + len, st->words[i]);
            }
        }
    }
    return st->count > 0 ? NgramContext(st->words, st->lens, st->bos, st->count) : NgramContext();
}

template <typename A, typename T>
std::unique_ptr<A> makeArray(const T *data, int len) {
    std::unique_ptr<A> arr(new A());
    arr->elemSize = sizeof(T);
    arr->bytes.assign(static_cast<size_t>(len) * sizeof(T), 0);
    if (data && len > 0) std::memcpy(arr->bytes.data(), data, static_cast<size_t>(len) * sizeof(T));
    return arr;
}
} // namespace

struct LCDictionary {
    std::unique_ptr<Dictionary> dictionary;
    std::unique_ptr<DicTraverseSession> session;
    std::unique_ptr<_jstring> locale;
    // Reusable scratch buffers for getSuggestionsImpl (zero heap allocs per keystroke).
    _jintArray jCount, jCodePoints, jScores, jSpaces, jTypes, jConf;
    _jfloatArray jWeight;
    std::vector<int> cpsBuf, xsBuf, ysBuf, timesBuf, pointerIdsBuf;
    std::vector<int> outCpsBuf, outScoresBuf, outTypesBuf;
    std::vector<LCSuggestion> sortBuf;

    LCDictionary() {
        auto initInt = [](_jintArray &a, size_t n) {
            a.elemSize = sizeof(int);
            a.bytes.assign(n * sizeof(int), 0);
        };
        initInt(jCount, 1);
        initInt(jCodePoints, MAX_WORD_LENGTH * MAX_RESULTS);
        initInt(jScores, MAX_RESULTS);
        initInt(jSpaces, MAX_RESULTS);
        initInt(jTypes, MAX_RESULTS);
        initInt(jConf, 1);
        jWeight.elemSize = sizeof(float);
        jWeight.bytes.assign(sizeof(float), 0);
        outCpsBuf.resize(MAX_WORD_LENGTH * MAX_RESULTS);
        outScoresBuf.resize(MAX_RESULTS);
        outTypesBuf.resize(MAX_RESULTS);
        sortBuf.reserve(MAX_RESULTS);
    }
};

struct LCKeyboard {
    std::unique_ptr<ProximityInfo> proximityInfo;
};

extern "C" {

LCDictionary *lc_dictionary_open(const char *path, int64_t offset, int64_t size) {
    if (!path) return nullptr;
    DictionaryStructureWithBufferPolicy::StructurePolicyPtr policy =
            DictionaryStructureWithBufferPolicyFactory::newPolicyForExistingDictFile(
                    path, static_cast<int>(offset), static_cast<int>(size),
                    false /* isUpdatable */);
    if (!policy) return nullptr;
    LCDictionary *d = new LCDictionary();
    d->dictionary.reset(new Dictionary(&gEnv, std::move(policy)));
    d->locale.reset(new _jstring());
    d->session.reset(static_cast<DicTraverseSession *>(
            DicTraverseSession::getSessionInstance(&gEnv, d->locale.get(), size)));
    return d;
}

void lc_dictionary_close(LCDictionary *dict) { delete dict; }

static void putAttribute(DictionaryHeaderStructurePolicy::AttributeMap *map, const char *key,
        const char *value) {
    std::vector<int> k, v;
    HeaderReadWriteUtils::insertCharactersIntoVector(key, &k);
    HeaderReadWriteUtils::insertCharactersIntoVector(value, &v);
    (*map)[k] = v;
}

bool lc_dictionary_create_user_history(const char *dirPath, const char *locale) {
    if (!dirPath || !locale) return false;
    DictionaryHeaderStructurePolicy::AttributeMap attributes;
    const std::string now = std::to_string(static_cast<long long>(time(nullptr)));
    // Same header as UserHistoryDictionary/ExpandableBinaryDictionary.getHeaderAttributeMap().
    putAttribute(&attributes, "dictionary", (std::string("UserHistory.") + locale).c_str());
    putAttribute(&attributes, "locale", locale);
    putAttribute(&attributes, "version", now.c_str());
    putAttribute(&attributes, "USES_FORGETTING_CURVE", "1");
    putAttribute(&attributes, "HAS_HISTORICAL_INFO", "1");
    std::vector<int> localeCps;
    HeaderReadWriteUtils::insertCharactersIntoVector(locale, &localeCps);
    return DictFileWritingUtils::createEmptyDictFile(dirPath, 403 /* FormatSpec.VERSION4 */,
            localeCps, &attributes);
}

LCDictionary *lc_dictionary_open_updatable(const char *dirPath) {
    if (!dirPath) return nullptr;
    DictionaryStructureWithBufferPolicy::StructurePolicyPtr policy =
            DictionaryStructureWithBufferPolicyFactory::newPolicyForExistingDictFile(
                    dirPath, 0, 0, true /* isUpdatable */);
    if (!policy) return nullptr;
    LCDictionary *d = new LCDictionary();
    d->dictionary.reset(new Dictionary(&gEnv, std::move(policy)));
    d->locale.reset(new _jstring());
    d->session.reset(static_cast<DicTraverseSession *>(
            DicTraverseSession::getSessionInstance(&gEnv, d->locale.get(), 0)));
    return d;
}

bool lc_dictionary_update_entries(LCDictionary *dict, const LCNgramContext *ngram,
        const int32_t *codePoints, int count, bool isValid, int32_t timestamp) {
    if (!dict || !codePoints || count <= 0 || count >= MAX_WORD_LENGTH) return false;
    NgramStorage storage;
    const NgramContext ngramContext = makeNgramContext(ngram, &storage);
    const HistoricalInfo historicalInfo(timestamp, 0 /* level */, 1 /* count */);
    return dict->dictionary->updateEntriesForWordWithNgramContext(&ngramContext,
            CodePointArrayView(codePoints, count), isValid, historicalInfo);
}

bool lc_dictionary_remove_unigram(LCDictionary *dict, const int32_t *codePoints, int count) {
    if (!dict || !codePoints || count <= 0) return false;
    return dict->dictionary->removeUnigramEntry(CodePointArrayView(codePoints, count));
}

bool lc_dictionary_flush(LCDictionary *dict, const char *dirPath) {
    if (!dict || !dirPath) return false;
    if (dict->dictionary->needsToRunGC(true /* mindsBlockByGC */)) {
        return dict->dictionary->flushWithGC(dirPath);
    }
    return dict->dictionary->flush(dirPath);
}

int lc_dictionary_get_probability(LCDictionary *dict, const int32_t *cps, int count) {
    if (!dict || count <= 0) return NOT_A_PROBABILITY;
    return dict->dictionary->getProbability(CodePointArrayView(cps, count));
}

int lc_dictionary_get_max_probability_of_exact_matches(LCDictionary *dict, const int32_t *cps,
        int count) {
    if (!dict || count <= 0) return NOT_A_PROBABILITY;
    return dict->dictionary->getMaxProbabilityOfExactMatches(CodePointArrayView(cps, count));
}

int lc_dictionary_next_word(LCDictionary *dict, int token, int32_t *outCodePoints, int *outCount) {
    if (!dict || !outCodePoints || !outCount) return 0;
    return dict->dictionary->getNextWordAndNextToken(token, outCodePoints, outCount);
}

int lc_dictionary_next_word_with_prob(LCDictionary *dict, int token, int32_t *outCodePoints,
        int *outCount, int *outProb) {
    if (!dict || !outCodePoints || !outCount || !outProb) return 0;
    const int next = dict->dictionary->getNextWordAndNextToken(token, outCodePoints, outCount);
    if (*outCount > 0) {
        *outProb = dict->dictionary->getProbability(CodePointArrayView(outCodePoints, *outCount));
    } else {
        *outProb = NOT_A_PROBABILITY;
    }
    return next;
}

LCKeyboard *lc_keyboard_create(int32_t keyboardWidth, int32_t keyboardHeight,
        int32_t mostCommonKeyWidth, int32_t mostCommonKeyHeight, const LCKey *keys,
        int keyCount) {
    if (keyboardWidth <= 0 || keyboardHeight <= 0 || !keys) return nullptr;
    const int cellWidth = (keyboardWidth + kGridWidth - 1) / kGridWidth;
    const int cellHeight = (keyboardHeight + kGridHeight - 1) / kGridHeight;
    const int gridSize = kGridWidth * kGridHeight;
    const float threshold = static_cast<float>(static_cast<int>(mostCommonKeyWidth * kSearchDistance));

    // Port of ProximityInfo.computeNearestNeighbors (brute force: ~512 cells x ~40 keys).
    std::vector<int> proximityChars(gridSize * MAX_PROXIMITY_CHARS_SIZE, NOT_A_CODE_POINT);
    for (int cell = 0; cell < gridSize; ++cell) {
        const int cx = (cell % kGridWidth) * cellWidth + cellWidth / 2;
        const int cy = (cell / kGridWidth) * cellHeight + cellHeight / 2;
        int n = 0;
        for (int k = 0; k < keyCount && n < MAX_PROXIMITY_CHARS_SIZE; ++k) {
            const LCKey &key = keys[k];
            if (key.code < kCodeSpace) continue;  // needsProximityInfo
            const int ex = std::min(std::max(cx, key.x), key.x + key.width);
            const int ey = std::min(std::max(cy, key.y), key.y + key.height);
            const float dist = std::hypot(static_cast<float>(cx - ex), static_cast<float>(cy - ey));
            if (dist < threshold) proximityChars[cell * MAX_PROXIMITY_CHARS_SIZE + n++] = key.code;
        }
    }

    std::vector<int> xs, ys, ws, hs, codes;
    for (int k = 0; k < keyCount; ++k) {
        if (keys[k].code < kCodeSpace) continue;
        xs.push_back(keys[k].x);
        ys.push_back(keys[k].y);
        ws.push_back(keys[k].width);
        hs.push_back(keys[k].height);
        codes.push_back(keys[k].code);
    }
    const int n = static_cast<int>(codes.size());
    auto jProx = makeArray<_jintArray>(proximityChars.data(), static_cast<int>(proximityChars.size()));
    auto jXs = makeArray<_jintArray>(xs.data(), n);
    auto jYs = makeArray<_jintArray>(ys.data(), n);
    auto jWs = makeArray<_jintArray>(ws.data(), n);
    auto jHs = makeArray<_jintArray>(hs.data(), n);
    auto jCodes = makeArray<_jintArray>(codes.data(), n);

    LCKeyboard *kb = new LCKeyboard();
    kb->proximityInfo.reset(new ProximityInfo(&gEnv, keyboardWidth, keyboardHeight, kGridWidth,
            kGridHeight, mostCommonKeyWidth, mostCommonKeyHeight, jProx.get(), n, jXs.get(),
            jYs.get(), jWs.get(), jHs.get(), jCodes.get(), nullptr /* sweet spots: off */,
            nullptr, nullptr));
    return kb;
}

void *lc_keyboard_proximity_info(LCKeyboard *keyboard) {
    return keyboard ? keyboard->proximityInfo.get() : nullptr;
}

void lc_keyboard_destroy(LCKeyboard *keyboard) { delete keyboard; }

static int getSuggestionsImpl(LCDictionary *dict, LCKeyboard *keyboard, const int32_t *inputCodePoints,
        const int32_t *inXs, const int32_t *inYs, const int32_t *inTimes, int inputSize, bool isGesture,
        const LCNgramContext *ngram, bool blockOffensive, float weightForLocale, LCSuggestion *out,
        int maxOut) {
    if (!dict || !out || maxOut <= 0) return 0;
    if (inputSize < 0 || (!isGesture && inputSize >= MAX_WORD_LENGTH)) return 0;
    if (inputSize > 0 && !keyboard) return 0;

    NgramStorage ngramStorage;
    const NgramContext ngramContext = makeNgramContext(ngram, &ngramStorage);

    // Options (see NativeSuggestOptions.java / suggest_options.h)
    int options[5] = {0};
    options[0] = isGesture ? 1 : 0;                   // IS_GESTURE
    options[1] = 0;                                   // USE_FULL_EDIT_DISTANCE
    options[2] = blockOffensive ? 1 : 0;              // BLOCK_OFFENSIVE_WORDS
    options[3] = 0;                                   // SPACE_AWARE_GESTURE_ENABLED
    options[4] = static_cast<int>(weightForLocale * 1000.0f);  // WEIGHT_FOR_LOCALE_IN_THOUSANDS
    SuggestOptions suggestOptions(options, 5);

    SuggestionResults results(MAX_RESULTS);
    const int bufferSize = std::max(MAX_WORD_LENGTH, inputSize);
    auto &cps = dict->cpsBuf;
    auto &xs = dict->xsBuf;
    auto &ys = dict->ysBuf;
    auto &times = dict->timesBuf;
    auto &pointerIds = dict->pointerIdsBuf;
    cps.assign(bufferSize, NOT_A_CODE_POINT);
    xs.assign(bufferSize, -1);
    ys.assign(bufferSize, -1);
    times.assign(bufferSize, 0);
    pointerIds.assign(bufferSize, 0);
    for (int i = 0; i < inputSize; ++i) {
        if (inputCodePoints) cps[i] = inputCodePoints[i];
        if (inXs) xs[i] = inXs[i];
        if (inYs) ys[i] = inYs[i];
        if (inTimes) times[i] = inTimes[i];
    }
    if (inputSize > 0) {
        dict->dictionary->getSuggestions(keyboard->proximityInfo.get(), dict->session.get(),
                xs.data(), ys.data(), times.data(), pointerIds.data(), cps.data(), inputSize,
                &ngramContext, &suggestOptions, -1.0f /* NOT_A_WEIGHT_OF_LANG_MODEL_VS_SPATIAL */,
                &results);
    } else {
        dict->dictionary->getPredictions(&ngramContext, &results);
    }

    // Marshal out via reusable (fake) JNI arrays (zero heap allocations per call).
    std::memset(dict->jCount.bytes.data(), 0, dict->jCount.bytes.size());
    std::memset(dict->jCodePoints.bytes.data(), 0, dict->jCodePoints.bytes.size());
    std::memset(dict->jScores.bytes.data(), 0, dict->jScores.bytes.size());
    std::memset(dict->jSpaces.bytes.data(), 0, dict->jSpaces.bytes.size());
    std::memset(dict->jTypes.bytes.data(), 0, dict->jTypes.bytes.size());
    std::memset(dict->jConf.bytes.data(), 0, dict->jConf.bytes.size());
    std::memset(dict->jWeight.bytes.data(), 0, dict->jWeight.bytes.size());
    results.outputSuggestions(&gEnv, &dict->jCount, &dict->jCodePoints, &dict->jScores,
            &dict->jSpaces, &dict->jTypes, &dict->jConf, &dict->jWeight);

    int count = 0;
    gEnv.GetIntArrayRegion(&dict->jCount, 0, 1, &count);
    const int *outCps = reinterpret_cast<const int *>(dict->jCodePoints.bytes.data());
    const int *outScores = reinterpret_cast<const int *>(dict->jScores.bytes.data());
    const int *outTypes = reinterpret_cast<const int *>(dict->jTypes.bytes.data());

    auto &all = dict->sortBuf;
    all.clear();
    for (int i = 0; i < count; ++i) {
        LCSuggestion s{};
        int len = 0;
        const int base = i * MAX_WORD_LENGTH;
        while (len < MAX_WORD_LENGTH && outCps[base + len] != 0) {
            s.codePoints[len] = outCps[base + len];
            ++len;
        }
        if (len == 0) continue;
        s.length = len;
        s.score = outScores[i];
        s.kindAndFlags = outTypes[i];
        all.push_back(s);
    }
    // The native priority queue pops worst-first; present best-first like the Java side does.
    std::stable_sort(all.begin(), all.end(),
            [](const LCSuggestion &a, const LCSuggestion &b) { return a.score > b.score; });
    const int n = std::min<int>(static_cast<int>(all.size()), maxOut);
    std::copy(all.begin(), all.begin() + n, out);
    return n;
}

int lc_get_suggestions(LCDictionary *dict, LCKeyboard *keyboard, const int32_t *inputCodePoints,
        const int32_t *inXs, const int32_t *inYs, int inputSize, const LCNgramContext *ngram,
        bool blockOffensive, float weightForLocale, LCSuggestion *out, int maxOut) {
    return getSuggestionsImpl(dict, keyboard, inputCodePoints, inXs, inYs, nullptr, inputSize, false,
            ngram, blockOffensive, weightForLocale, out, maxOut);
}

int lc_get_gesture_suggestions(LCDictionary *dict, LCKeyboard *keyboard, const int32_t *xs,
        const int32_t *ys, const int32_t *times, int pointCount, const LCNgramContext *ngram,
        bool blockOffensive, float weightForLocale, LCSuggestion *out, int maxOut) {
    if (pointCount <= 0 || !xs || !ys || !times) return 0;
    return getSuggestionsImpl(dict, keyboard, nullptr, xs, ys, times, pointCount, true, ngram,
            blockOffensive, weightForLocale, out, maxOut);
}

float lc_calc_normalized_score(const int32_t *before, int beforeLength, const int32_t *after,
        int afterLength, int score) {
    return AutocorrectionThresholdUtils::calcNormalizedScore(before, beforeLength, after,
            afterLength, score);
}

} // extern "C"
