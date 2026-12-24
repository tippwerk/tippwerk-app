// Minimal JNI emulation ("minijni") so the upstream LatinIME C++ core compiles and runs on
// iOS/macOS unchanged. Only the subset of JNIEnv that the dictionary/suggest core touches is
// implemented. Arrays are real heap objects; class/method lookups return null (the core only
// uses them for optional logging / debug paths, which bail out on null).
//
// This is NOT a general JNI implementation. It is intentionally tiny.
#ifndef MINIJNI_JNI_H
#define MINIJNI_JNI_H

#include <cstdint>
#include <cstring>
#include <cstdarg>
#include <string>
#include <vector>

typedef uint8_t jboolean;
typedef int8_t jbyte;
typedef uint16_t jchar;
typedef int16_t jshort;
typedef int32_t jint;
typedef int64_t jlong;
typedef float jfloat;
typedef double jdouble;
typedef jint jsize;

#define JNI_FALSE 0
#define JNI_TRUE 1
#define JNI_OK 0
#define JNI_ERR (-1)
#define JNI_VERSION_1_6 0x00010006
#define JNIEXPORT __attribute__((visibility("default")))
#define JNICALL

struct _jobject {
    virtual ~_jobject() {}
};
struct _jclass : _jobject {};
struct _jstring : _jobject {
    std::string utf8;
};
struct _jarray : _jobject {
    std::vector<uint8_t> bytes;
    size_t elemSize = 1;
    jsize length() const { return static_cast<jsize>(bytes.size() / elemSize); }
};
struct _jobjectArray : _jarray {
    std::vector<_jobject *> items;
};
struct _jbooleanArray : _jarray {};
struct _jintArray : _jarray {};
struct _jfloatArray : _jarray {};
struct _jlongArray : _jarray {};
struct _jbyteArray : _jarray {};

typedef _jobject *jobject;
typedef _jclass *jclass;
typedef _jstring *jstring;
typedef _jarray *jarray;
typedef _jobjectArray *jobjectArray;
typedef _jbooleanArray *jbooleanArray;
typedef _jintArray *jintArray;
typedef _jfloatArray *jfloatArray;
typedef _jlongArray *jlongArray;
typedef _jbyteArray *jbyteArray;
typedef void *jmethodID;
typedef void *jfieldID;

struct JNINativeMethod {
    const char *name;
    const char *signature;
    void *fnPtr;
};

struct _JavaVM {};
typedef _JavaVM JavaVM;

namespace minijni_detail {
template <typename A, typename T>
inline A *newArray(jsize len) {
    A *a = new A();
    a->elemSize = sizeof(T);
    a->bytes.assign(static_cast<size_t>(len) * sizeof(T), 0);
    return a;
}
template <typename T>
inline void getRegion(_jarray *a, jsize start, jsize len, T *buf) {
    if (!a || len <= 0) return;
    std::memcpy(buf, a->bytes.data() + static_cast<size_t>(start) * sizeof(T),
            static_cast<size_t>(len) * sizeof(T));
}
template <typename T>
inline void setRegion(_jarray *a, jsize start, jsize len, const T *buf) {
    if (!a || len <= 0) return;
    std::memcpy(a->bytes.data() + static_cast<size_t>(start) * sizeof(T), buf,
            static_cast<size_t>(len) * sizeof(T));
}
} // namespace minijni_detail

struct _JNIEnv {
    // --- arrays ---
    jsize GetArrayLength(jarray a) { return a ? a->length() : 0; }
    jintArray NewIntArray(jsize len) { return minijni_detail::newArray<_jintArray, jint>(len); }
    jfloatArray NewFloatArray(jsize len) {
        return minijni_detail::newArray<_jfloatArray, jfloat>(len);
    }
    jbooleanArray NewBooleanArray(jsize len) {
        return minijni_detail::newArray<_jbooleanArray, jboolean>(len);
    }
    jobjectArray NewObjectArray(jsize len, jclass, jobject init) {
        _jobjectArray *a = new _jobjectArray();
        a->elemSize = 1;
        a->bytes.assign(static_cast<size_t>(len), 0);
        a->items.assign(static_cast<size_t>(len), init);
        return a;
    }
    void GetIntArrayRegion(jintArray a, jsize s, jsize l, jint *b) {
        minijni_detail::getRegion(a, s, l, b);
    }
    void SetIntArrayRegion(jintArray a, jsize s, jsize l, const jint *b) {
        minijni_detail::setRegion(a, s, l, b);
    }
    void GetFloatArrayRegion(jfloatArray a, jsize s, jsize l, jfloat *b) {
        minijni_detail::getRegion(a, s, l, b);
    }
    void SetFloatArrayRegion(jfloatArray a, jsize s, jsize l, const jfloat *b) {
        minijni_detail::setRegion(a, s, l, b);
    }
    void GetBooleanArrayRegion(jbooleanArray a, jsize s, jsize l, jboolean *b) {
        minijni_detail::getRegion(a, s, l, b);
    }
    void SetBooleanArrayRegion(jbooleanArray a, jsize s, jsize l, const jboolean *b) {
        minijni_detail::setRegion(a, s, l, b);
    }
    // Direct access to the backing store (used by the LM glue, see Sources/LatinLM).
    // Release is a no-op because the pointer already aliases the array (mode 0 semantics).
    jint *GetIntArrayElements(jintArray a, jboolean *) {
        return a ? reinterpret_cast<jint *>(a->bytes.data()) : nullptr;
    }
    void ReleaseIntArrayElements(jintArray, jint *, jint) {}
    jfloat *GetFloatArrayElements(jfloatArray a, jboolean *) {
        return a ? reinterpret_cast<jfloat *>(a->bytes.data()) : nullptr;
    }
    void ReleaseFloatArrayElements(jfloatArray, jfloat *, jint) {}
    jobject GetObjectArrayElement(jobjectArray a, jsize i) {
        return (a && i >= 0 && static_cast<size_t>(i) < a->items.size()) ? a->items[i] : nullptr;
    }
    void SetObjectArrayElement(jobjectArray a, jsize i, jobject v) {
        if (a && i >= 0 && static_cast<size_t>(i) < a->items.size()) a->items[i] = v;
    }

    // --- strings ---
    jstring NewStringUTF(const char *s) {
        _jstring *str = new _jstring();
        str->utf8 = s ? s : "";
        return str;
    }
    jsize GetStringUTFLength(jstring s) { return s ? static_cast<jsize>(s->utf8.size()) : 0; }
    // NOTE: real JNI counts UTF-16 units; the core only uses this as the "len" argument to
    // GetStringUTFRegion, where we copy the full UTF-8 string, so byte length is fine.
    jsize GetStringLength(jstring s) { return s ? static_cast<jsize>(s->utf8.size()) : 0; }
    void GetStringUTFRegion(jstring s, jsize, jsize, char *buf) {
        if (!s) return;
        std::memcpy(buf, s->utf8.data(), s->utf8.size());
    }
    const char *GetStringUTFChars(jstring s, jboolean *) { return s ? s->utf8.c_str() : ""; }
    void ReleaseStringUTFChars(jstring, const char *) {}

    // --- references / classes / methods (no-ops) ---
    // Local refs are intentionally leaked-by-design never: the core only DeleteLocalRef's things
    // it obtained from FindClass/GetObjectArrayElement/NewStringUTF etc. Arrays/strings handed
    // out by GetObjectArrayElement are owned by the caller of the bridge, so we do NOT delete.
    void DeleteLocalRef(jobject) {}
    jclass FindClass(const char *) { return nullptr; }
    jmethodID GetMethodID(jclass, const char *, const char *) { return nullptr; }
    jmethodID GetStaticMethodID(jclass, const char *, const char *) { return nullptr; }
    void ExceptionClear() {}
    jboolean CallBooleanMethod(jobject, jmethodID, ...) { return JNI_FALSE; }
    jobject CallObjectMethod(jobject, jmethodID, ...) { return nullptr; }
    jint CallStaticIntMethod(jclass, jmethodID, ...) { return 0; }
    jobject CallStaticObjectMethod(jclass, jmethodID, ...) { return nullptr; }
    jobject NewObject(jclass, jmethodID, ...) { return nullptr; }
    jobject NewDirectByteBuffer(void *, jlong) { return nullptr; }
};
typedef _JNIEnv JNIEnv;

#endif // MINIJNI_JNI_H
