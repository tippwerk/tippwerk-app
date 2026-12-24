// Shim for the single ICU call the LatinIME core uses (u_tolower in utils/char_utils.cpp).
// Apple ships ICU as libicucore with unprefixed symbol names, so we just declare it and link
// -licucore.
#ifndef MINIJNI_UNICODE_UCHAR_H
#define MINIJNI_UNICODE_UCHAR_H
#include <stdint.h>
typedef int32_t UChar32;
extern "C" UChar32 u_tolower(UChar32 c);
#endif
