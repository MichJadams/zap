/* Compiles the stb_truetype implementation as a normal C translation unit so
   the symbols are real definitions. The Zig side only needs translate-c for the
   declarations and struct layouts, which come from the header without
   STB_TRUETYPE_IMPLEMENTATION. */
#define STB_TRUETYPE_IMPLEMENTATION
#include "stb_truetype.h"
