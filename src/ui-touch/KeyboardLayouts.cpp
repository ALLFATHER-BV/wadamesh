/*******************************************************************************
 * KeyboardLayouts.cpp — keyboard map data for on-screen + T-Deck physical input
 *
 * To add a new language later:
 *   1. Add an entry to KeyboardLayoutId in KeyboardLayouts.h
 *   2. Define OsKeyboardLayout and HwKeyboardLayout structs below
 *   3. Append them to k_os_layouts[] and k_hw_layouts[]
 *   4. Update KEYBOARD_LAYOUT_COUNT in KeyboardLayouts.h
 ******************************************************************************/
#include "KeyboardLayouts.h"

#include <stdio.h>
#include <string.h>


#if 1
#include "lvgl.h"
#else
#include "lvgl/lvgl.h"
#endif

/* ================================================================
 * On-screen keyboard (LVGL lv_keyboard) maps
 * ================================================================ */

/* Key width in button-matrix control entries lives in the least significant
 * 3 bits (lv_btnmatrix's get_button_width); the flag bits start at 0x10. */
#define EN_KB_BTN(w) (LV_BTNMATRIX_CTRL_POPOVER | ((w) & 0x07))

/* The language-cycle key. keyboardLayoutsApply() replaces this cell with the
 * active layout's 2-letter code before handing the map to LVGL, so every
 * layout carries the same key in the same place and the label is never stale. */
#define KB_LANG_KEY "LANG"

/* ---------- Bulgarian on-screen keyboard ---------- */

/* Lower-case Cyrillic, 3 letter rows + 1 control row. */
static const char* const kb_bg_lower[] = {
    "1#", "я", "в", "е", "р", "т", "ъ", "у", "и", "о", "п", LV_SYMBOL_BACKSPACE, "\n",
    "ABC", "а", "с", "д", "ф", "г", "х", "й", "к", "л", "ь", LV_SYMBOL_NEW_LINE, "\n",
    "з", "ц", "ч", "ж", "б", "н", "м", "ш", "щ", "ю", ".", ",", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, NULL
};

static const lv_btnmatrix_ctrl_t kb_bg_lower_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

/* Upper-case Cyrillic. */
static const char* const kb_bg_upper[] = {
    "1#", "Я", "В", "Е", "Р", "Т", "Ъ", "У", "И", "О", "П", LV_SYMBOL_BACKSPACE, "\n",
    "abc", "А", "С", "Д", "Ф", "Г", "Х", "Й", "К", "Л", "Ь", LV_SYMBOL_NEW_LINE, "\n",
    "З", "Ц", "Ч", "Ж", "Б", "Н", "М", "Ш", "Щ", "Ю", ".", ",", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, NULL
};

static const lv_btnmatrix_ctrl_t kb_bg_upper_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

/* ---------- Russian (ЙЦУКЕН) on-screen keyboard ---------- */
/* Standard Russian layout, 3 rows of 11 = all 33 letters. */
static const char* const kb_ru_lower[] = {
    "1#", "й", "ц", "у", "к", "е", "н", "г", "ш", "щ", "з", "х", LV_SYMBOL_BACKSPACE, "\n",
    "ABC", "ф", "ы", "в", "а", "п", "р", "о", "л", "д", "ж", "э", LV_SYMBOL_NEW_LINE, "\n",
    "я", "ч", "с", "м", "и", "т", "ь", "б", "ю", "ъ", "ё", ".", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, NULL
};

static const lv_btnmatrix_ctrl_t kb_ru_lower_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

static const char* const kb_ru_upper[] = {
    "1#", "Й", "Ц", "У", "К", "Е", "Н", "Г", "Ш", "Щ", "З", "Х", LV_SYMBOL_BACKSPACE, "\n",
    "abc", "Ф", "Ы", "В", "А", "П", "Р", "О", "Л", "Д", "Ж", "Э", LV_SYMBOL_NEW_LINE, "\n",
    "Я", "Ч", "С", "М", "И", "Т", "Ь", "Б", "Ю", "Ъ", "Ё", ".", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, NULL
};

static const lv_btnmatrix_ctrl_t kb_ru_upper_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

/* ---------- Ukrainian on-screen keyboard ---------- */
/* Standard Ukrainian layout, 3 rows of 11 = all 33 letters. */
static const char* const kb_uk_lower[] = {
    "1#", "й", "ц", "у", "к", "е", "н", "г", "ш", "щ", "з", "х", LV_SYMBOL_BACKSPACE, "\n",
    "ABC", "ф", "і", "в", "а", "п", "р", "о", "л", "д", "ж", "є", LV_SYMBOL_NEW_LINE, "\n",
    "я", "ч", "с", "м", "и", "т", "ь", "б", "ю", "ї", "ґ", ".", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, NULL
};
static const lv_btnmatrix_ctrl_t kb_uk_lower_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};
static const char* const kb_uk_upper[] = {
    "1#", "Й", "Ц", "У", "К", "Е", "Н", "Г", "Ш", "Щ", "З", "Х", LV_SYMBOL_BACKSPACE, "\n",
    "abc", "Ф", "І", "В", "А", "П", "Р", "О", "Л", "Д", "Ж", "Є", LV_SYMBOL_NEW_LINE, "\n",
    "Я", "Ч", "С", "М", "И", "Т", "Ь", "Б", "Ю", "Ї", "Ґ", ".", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, NULL
};
static const lv_btnmatrix_ctrl_t kb_uk_upper_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

/* ---------- Serbian (Cyrillic) on-screen keyboard ---------- */
/* Serbian azbuka, 3 rows of 10 = all 30 letters. */
static const char* const kb_sr_lower[] = {
    "1#", "љ", "њ", "е", "р", "т", "з", "у", "и", "о", "п", LV_SYMBOL_BACKSPACE, "\n",
    "ABC", "а", "с", "д", "ф", "г", "х", "ј", "к", "л", "ч", LV_SYMBOL_NEW_LINE, "\n",
    "ж", "џ", "ц", "в", "б", "н", "м", "ђ", "ћ", "ш", ".", ",", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, NULL
};
static const lv_btnmatrix_ctrl_t kb_sr_lower_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};
static const char* const kb_sr_upper[] = {
    "1#", "Љ", "Њ", "Е", "Р", "Т", "З", "У", "И", "О", "П", LV_SYMBOL_BACKSPACE, "\n",
    "abc", "А", "С", "Д", "Ф", "Г", "Х", "Ј", "К", "Л", "Ч", LV_SYMBOL_NEW_LINE, "\n",
    "Ж", "Џ", "Ц", "В", "Б", "Н", "М", "Ђ", "Ћ", "Ш", ".", ",", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, NULL
};
static const lv_btnmatrix_ctrl_t kb_sr_upper_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

/* ---------- Greek on-screen keyboard ---------- */
/* ΕΛΟΤ-style positions; 9+9+7 = all 24 letters (+ final sigma ς). */
static const char* const kb_el_lower[] = {
    "1#", "ς", "ε", "ρ", "τ", "υ", "θ", "ι", "ο", "π", LV_SYMBOL_BACKSPACE, "\n",
    "ABC", "α", "σ", "δ", "φ", "γ", "η", "ξ", "κ", "λ", LV_SYMBOL_NEW_LINE, "\n",
    "ζ", "χ", "ψ", "ω", "β", "ν", "μ", ".", ",", ";", "!", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, NULL
};
static const lv_btnmatrix_ctrl_t kb_el_lower_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};
static const char* const kb_el_upper[] = {
    "1#", "Σ", "Ε", "Ρ", "Τ", "Υ", "Θ", "Ι", "Ο", "Π", LV_SYMBOL_BACKSPACE, "\n",
    "abc", "Α", "Σ", "Δ", "Φ", "Γ", "Η", "Ξ", "Κ", "Λ", LV_SYMBOL_NEW_LINE, "\n",
    "Ζ", "Χ", "Ψ", "Ω", "Β", "Ν", "Μ", ".", ",", ";", "!", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, NULL
};
static const lv_btnmatrix_ctrl_t kb_el_upper_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

/* ---------- Arabic on-screen keyboard (RTL) ---------- */
/* Arabic-101 letter positions, 3 rows of 11 = all 28 letters + ة ى ء ئ ؤ و.
 * Arabic is unicameral, so the same map serves LOWER and UPPER. The text
 * field renders RTL + shaped via LV_USE_BIDI / LV_USE_ARABIC_PERSIAN_CHARS. */
static const char* const kb_ar_lower[] = {
    "1#", "ض", "ص", "ث", "ق", "ف", "غ", "ع", "ه", "خ", "ح", "ج", LV_SYMBOL_BACKSPACE, "\n",
    "ABC", "ش", "س", "ي", "ب", "ل", "ا", "ت", "ن", "م", "ك", "ط", LV_SYMBOL_NEW_LINE, "\n",
    "ئ", "ء", "ؤ", "ر", "ى", "ة", "و", "ز", "ظ", "ذ", "د", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, NULL
};
/* Shift: what the letter rows cannot hold (#582). Tashkeel and tatweel, the hamza
 * forms with the lam-alef pairs and Arabic punctuation, then the third letter row again
 * so typing goes on without switching back. */
static const char* const kb_ar_upper[] = {
    "1#", "\u064B", "\u064C", "\u064D", "\u064E", "\u064F", "\u0650", "\u0651", "\u0652", "\u0640", "\u061B", "\u060C", LV_SYMBOL_BACKSPACE, "\n",
    "abc", "\u0623", "\u0625", "\u0622", "\u0644\u0623", "\u0644\u0625", "\u0644\u0622", "\u061F", "!", "\u00AB", "\u00BB", ".", LV_SYMBOL_NEW_LINE, "\n",
    "ئ", "ء", "ؤ", "ر", "ى", "ة", "و", "ز", "ظ", "ذ", "د", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, NULL
};
static const lv_btnmatrix_ctrl_t kb_ar_upper_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

static const lv_btnmatrix_ctrl_t kb_ar_lower_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

/* ---------- English on-screen keyboard ---------- */
/* EXACT verbatim copy of LVGL's built-in default keyboard — the layout the alpha
 * builds shipped before the multi-language maps existed (working "ABC" shift, the
 * 1# symbols key, full punctuation row, magnified key-press preview). lv_keyboard
 * keeps the maps in a GLOBAL kb_map[] that lv_keyboard_set_map overwrites in place,
 * so once a non-Latin layout is applied the stock map is gone — we re-apply this
 * copy to restore it when the user cycles back to English. */
static const char* const kb_en_lower[] = {
    "1#", "q", "w", "e", "r", "t", "y", "u", "i", "o", "p", LV_SYMBOL_BACKSPACE, "\n",
    "ABC", "a", "s", "d", "f", "g", "h", "j", "k", "l", LV_SYMBOL_NEW_LINE, "\n",
    "_", "-", "z", "x", "c", "v", "b", "n", "m", ".", ",", ":", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, ""
};

static const lv_btnmatrix_ctrl_t kb_en_lower_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

static const char* const kb_en_upper[] = {
    "1#", "Q", "W", "E", "R", "T", "Y", "U", "I", "O", "P", LV_SYMBOL_BACKSPACE, "\n",
    "abc", "A", "S", "D", "F", "G", "H", "J", "K", "L", LV_SYMBOL_NEW_LINE, "\n",
    "_", "-", "Z", "X", "C", "V", "B", "N", "M", ".", ",", ":", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, ""
};

static const lv_btnmatrix_ctrl_t kb_en_upper_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

static bool s_large_keys = false;
void keyboardLayoutsSetLargeKeys(bool on) { s_large_keys = on; }
bool keyboardLayoutsLargeKeys() { return s_large_keys; }

#if defined(HELTEC_LORA_V4_TFT)   // the original V4 always, the V4-R8 with large keys on
// Original V4 Expansion Kit: the 240 px portrait keyboard's stock first row
// spends most of its width on mode/backspace controls, leaving ~18 px letters.
// Keep QWERTY order but move controls to the bottom so letters get 24-27 px.
static const char* const kb_v4_lower[] = {
    "q", "w", "e", "r", "t", "y", "u", "i", "o", "p", "\n",
    "a", "s", "d", "f", "g", "h", "j", "k", "l", "\n",
    "z", "x", "c", "v", "b", "n", "m", ".", ",", "\n",
    "ABC", "1#", LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, " ", LV_SYMBOL_RIGHT,
    LV_SYMBOL_BACKSPACE, LV_SYMBOL_OK, ""
};
static const char* const kb_v4_upper[] = {
    "Q", "W", "E", "R", "T", "Y", "U", "I", "O", "P", "\n",
    "A", "S", "D", "F", "G", "H", "J", "K", "L", "\n",
    "Z", "X", "C", "V", "B", "N", "M", ".", ",", "\n",
    "abc", "1#", LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, " ", LV_SYMBOL_RIGHT,
    LV_SYMBOL_BACKSPACE, LV_SYMBOL_OK, ""
};
static const lv_btnmatrix_ctrl_t kb_v4_text_ctrl[] = {
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1),
    LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, 5,
    LV_BTNMATRIX_CTRL_CHECKED | 2, LV_BTNMATRIX_CTRL_CHECKED | 2,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

// Five columns give each number/punctuation key roughly 48 px. "#+" switches
// to the second page; "123" returns. UITask intercepts those two controls
// before LVGL's default handler so their labels are never inserted as text.
static const char* const kb_v4_special[] = {
    "1", "2", "3", "4", "5", "\n",
    "6", "7", "8", "9", "0", "\n",
    ".", ",", "?", "!", "@", "\n",
    "-", "_", "+", "=", "/", "\n",
    "#+", "abc", LV_SYMBOL_BACKSPACE, " ", LV_SYMBOL_OK, ""
};
static const char* const kb_v4_special_more[] = {
    "#", "$", "%", "&", "*", "\n",
    "(", ")", "[", "]", "{", "\n",
    "}", ":", ";", "'", "\"", "\n",
    "\\", "|", "<", ">", "^", "\n",
    "123", "abc", LV_SYMBOL_BACKSPACE, " ", LV_SYMBOL_OK, ""
};
static const lv_btnmatrix_ctrl_t kb_v4_special_ctrl[] = {
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2,
    LV_BTNMATRIX_CTRL_CHECKED | 2, 5, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};
static_assert(sizeof(kb_v4_lower) / sizeof(kb_v4_lower[0]) ==
              sizeof(kb_v4_text_ctrl) / sizeof(kb_v4_text_ctrl[0]) + 4,
              "V4 lower map/control count mismatch");
static_assert(sizeof(kb_v4_upper) / sizeof(kb_v4_upper[0]) ==
              sizeof(kb_v4_text_ctrl) / sizeof(kb_v4_text_ctrl[0]) + 4,
              "V4 upper map/control count mismatch");
static_assert(sizeof(kb_v4_special) / sizeof(kb_v4_special[0]) ==
              sizeof(kb_v4_special_ctrl) / sizeof(kb_v4_special_ctrl[0]) + 5,
              "V4 symbols map/control count mismatch");
static_assert(sizeof(kb_v4_special_more) / sizeof(kb_v4_special_more[0]) ==
              sizeof(kb_v4_special_ctrl) / sizeof(kb_v4_special_ctrl[0]) + 5,
              "V4 more-symbols map/control count mismatch");

static const char* kb_v4_secondary_lower[64];
static const char* kb_v4_secondary_upper[64];
static lv_btnmatrix_ctrl_t kb_v4_secondary_lower_ctrl[56];
static lv_btnmatrix_ctrl_t kb_v4_secondary_upper_ctrl[56];

static bool kbV4TextControl(const char* key) {
    return strcmp(key, "1#") == 0 || strcmp(key, "ABC") == 0 ||
           strcmp(key, "abc") == 0 || strcmp(key, LV_SYMBOL_UP) == 0 ||
           strcmp(key, LV_SYMBOL_NEW_LINE) == 0 ||
           strcmp(key, LV_SYMBOL_KEYBOARD) == 0 ||
           strcmp(key, LV_SYMBOL_LEFT) == 0 || strcmp(key, " ") == 0 ||
           strcmp(key, LV_SYMBOL_RIGHT) == 0 ||
           strcmp(key, LV_SYMBOL_BACKSPACE) == 0 ||
           strcmp(key, LV_SYMBOL_OK) == 0 ||
           strcmp(key, KB_LANG_KEY) == 0;   // the V4 has its floating language button
}

static bool kbV4InlinePunctuation(const char* key) {
    return strcmp(key, "_") == 0 || strcmp(key, "-") == 0 ||
           strcmp(key, ".") == 0 || strcmp(key, ",") == 0 ||
           strcmp(key, ":") == 0;
}

static void kbV4BuildSecondary(const char* const* source, bool upper,
                               const char** map, lv_btnmatrix_ctrl_t* controls) {
    size_t map_count = 0;
    size_t control_count = 0;
    bool row_has_key = false;
    for (size_t i = 0; source[i] && source[i][0]; ++i) {
        const char* key = source[i];
        if (strcmp(key, "\n") == 0) {
            if (row_has_key) map[map_count++] = "\n";
            row_has_key = false;
            continue;
        }
        if (kbV4TextControl(key) || kbV4InlinePunctuation(key)) continue;
        map[map_count++] = key;
        controls[control_count++] = EN_KB_BTN(1);
        row_has_key = true;
    }
    if (row_has_key) map[map_count++] = "\n";

    if (s_large_keys) {
        const char* const row[] = { upper ? "abc" : "ABC", "1#", LV_SYMBOL_KEYBOARD, " ", ".",
                                    LV_SYMBOL_BACKSPACE, LV_SYMBOL_OK };
        const lv_btnmatrix_ctrl_t ctrl[] = {
            LV_KEYBOARD_CTRL_BTN_FLAGS | 3, LV_KEYBOARD_CTRL_BTN_FLAGS | 3, LV_KEYBOARD_CTRL_BTN_FLAGS | 2,
            5, EN_KB_BTN(2), LV_BTNMATRIX_CTRL_CHECKED | 3, LV_KEYBOARD_CTRL_BTN_FLAGS | 3
        };
        for (size_t i = 0; i < 7; ++i) {
            map[map_count++] = row[i];
            controls[control_count++] = ctrl[i];
        }
        map[map_count] = "";
        return;
    }

    static const char* const footer_lower[] = {
        "ABC", "1#", LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, " ", LV_SYMBOL_RIGHT,
        LV_SYMBOL_BACKSPACE, LV_SYMBOL_OK
    };
    static const char* const footer_upper[] = {
        "abc", "1#", LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, " ", LV_SYMBOL_RIGHT,
        LV_SYMBOL_BACKSPACE, LV_SYMBOL_OK
    };
    const char* const* footer = upper ? footer_upper : footer_lower;
    for (size_t i = 0; i < 8; ++i) map[map_count++] = footer[i];
    map[map_count] = "";
    controls[control_count++] = LV_KEYBOARD_CTRL_BTN_FLAGS | 2;
    controls[control_count++] = LV_KEYBOARD_CTRL_BTN_FLAGS | 2;
    controls[control_count++] = LV_KEYBOARD_CTRL_BTN_FLAGS | 2;
    controls[control_count++] = LV_BTNMATRIX_CTRL_CHECKED | 2;
    controls[control_count++] = 5;
    controls[control_count++] = LV_BTNMATRIX_CTRL_CHECKED | 2;
    controls[control_count++] = LV_BTNMATRIX_CTRL_CHECKED | 2;
    controls[control_count] = LV_KEYBOARD_CTRL_BTN_FLAGS | 2;
}
#endif

/* ---------- French (AZERTY) on-screen keyboard ---------- */
/* Keeps the proven LVGL control rows/punctuation, but swaps the alpha rows to
 * a familiar French AZERTY order. Accents still come from the existing popup. */
static const char* const kb_fr_lower[] = {
    "1#", "a", "z", "e", "r", "t", "y", "u", "i", "o", "p", LV_SYMBOL_BACKSPACE, "\n",
    "ABC", "q", "s", "d", "f", "g", "h", "j", "k", "l", "m", LV_SYMBOL_NEW_LINE, "\n",
    "_", "-", "w", "x", "c", "v", "b", "n", ".", ",", ":", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, ""
};

static const lv_btnmatrix_ctrl_t kb_fr_lower_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

static const char* const kb_fr_upper[] = {
    "1#", "A", "Z", "E", "R", "T", "Y", "U", "I", "O", "P", LV_SYMBOL_BACKSPACE, "\n",
    "abc", "Q", "S", "D", "F", "G", "H", "J", "K", "L", "M", LV_SYMBOL_NEW_LINE, "\n",
    "_", "-", "W", "X", "C", "V", "B", "N", ".", ",", ":", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, ""
};

static const lv_btnmatrix_ctrl_t kb_fr_upper_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

/* Dutch largely stays QWERTY, but a dedicated IJ key makes the most common
 * digraph directly reachable without forcing users through the accent popup. */
static const char* const kb_nl_lower[] = {
    "1#", "q", "w", "e", "r", "t", "y", "u", "i", "o", "p", LV_SYMBOL_BACKSPACE, "\n",
    "ABC", "a", "s", "d", "f", "g", "h", "j", "k", "l", LV_SYMBOL_NEW_LINE, "\n",
    "_", "-", "z", "x", "c", "v", "b", "n", "m", ".", ",", "ij", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, ""
};

static const lv_btnmatrix_ctrl_t kb_nl_lower_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), EN_KB_BTN(2),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

static const char* const kb_nl_upper[] = {
    "1#", "Q", "W", "E", "R", "T", "Y", "U", "I", "O", "P", LV_SYMBOL_BACKSPACE, "\n",
    "abc", "A", "S", "D", "F", "G", "H", "J", "K", "L", LV_SYMBOL_NEW_LINE, "\n",
    "_", "-", "Z", "X", "C", "V", "B", "N", "M", ".", ",", "IJ", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, ""
};

static const lv_btnmatrix_ctrl_t kb_nl_upper_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), EN_KB_BTN(2),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

/* German QWERTZ keeps the proven LVGL control rows and swaps the Y/Z alpha
 * positions. Umlauts / eszett still come from the accent popup. */
static const char* const kb_de_lower[] = {
    "1#", "q", "w", "e", "r", "t", "z", "u", "i", "o", "p", LV_SYMBOL_BACKSPACE, "\n",
    "ABC", "a", "s", "d", "f", "g", "h", "j", "k", "l", LV_SYMBOL_NEW_LINE, "\n",
    "_", "-", "y", "x", "c", "v", "b", "n", "m", ".", ",", ":", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, ""
};

static const lv_btnmatrix_ctrl_t kb_de_lower_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

static const char* const kb_de_upper[] = {
    "1#", "Q", "W", "E", "R", "T", "Z", "U", "I", "O", "P", LV_SYMBOL_BACKSPACE, "\n",
    "abc", "A", "S", "D", "F", "G", "H", "J", "K", "L", LV_SYMBOL_NEW_LINE, "\n",
    "_", "-", "Y", "X", "C", "V", "B", "N", "M", ".", ",", ":", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, ""
};

static const lv_btnmatrix_ctrl_t kb_de_upper_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

/* Spanish keeps QWERTY but promotes n-tilde directly onto the alpha deck. */
static const char* const kb_es_lower[] = {
    "1#", "q", "w", "e", "r", "t", "y", "u", "i", "o", "p", LV_SYMBOL_BACKSPACE, "\n",
    "ABC", "a", "s", "d", "f", "g", "h", "j", "k", "l", "ñ", LV_SYMBOL_NEW_LINE, "\n",
    "_", "-", "z", "x", "c", "v", "b", "n", "m", ".", ",", ":", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, ""
};

static const lv_btnmatrix_ctrl_t kb_es_lower_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

static const char* const kb_es_upper[] = {
    "1#", "Q", "W", "E", "R", "T", "Y", "U", "I", "O", "P", LV_SYMBOL_BACKSPACE, "\n",
    "abc", "A", "S", "D", "F", "G", "H", "J", "K", "L", "Ñ", LV_SYMBOL_NEW_LINE, "\n",
    "_", "-", "Z", "X", "C", "V", "B", "N", "M", ".", ",", ":", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, ""
};

static const lv_btnmatrix_ctrl_t kb_es_upper_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

/* Italian gets the common accented vowels directly on the base layer. */
static const char* const kb_it_lower[] = {
    "1#", "q", "w", "e", "r", "t", "y", "u", "i", "o", "p", LV_SYMBOL_BACKSPACE, "\n",
    "ABC", "a", "s", "d", "f", "g", "h", "j", "k", "l", "à", LV_SYMBOL_NEW_LINE, "\n",
    "è", "ì", "z", "x", "c", "v", "b", "n", "m", ".", ",", ":", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, ""
};

static const lv_btnmatrix_ctrl_t kb_it_lower_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

static const char* const kb_it_upper[] = {
    "1#", "Q", "W", "E", "R", "T", "Y", "U", "I", "O", "P", LV_SYMBOL_BACKSPACE, "\n",
    "abc", "A", "S", "D", "F", "G", "H", "J", "K", "L", "À", LV_SYMBOL_NEW_LINE, "\n",
    "È", "Ì", "Z", "X", "C", "V", "B", "N", "M", ".", ",", ":", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, ""
};

static const lv_btnmatrix_ctrl_t kb_it_upper_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

/* Romanian keeps QWERTY and promotes the three letters the accent popup can't
 * offer today straight onto the deck: ă on the home row (like Spanish's ñ) and
 * ş / ţ on the bottom row (like Italian's è / ì). â and î stay reachable from
 * the a / i accent popups. Cedilla forms (ş/ţ) match the bundled font coverage;
 * switch to comma-below (ș/ț) if the extras_* fonts ever gain U+0218-021B. */
static const char* const kb_ro_lower[] = {
    "1#", "q", "w", "e", "r", "t", "y", "u", "i", "o", "p", LV_SYMBOL_BACKSPACE, "\n",
    "ABC", "a", "s", "d", "f", "g", "h", "j", "k", "l", "ă", LV_SYMBOL_NEW_LINE, "\n",
    "ş", "ţ", "z", "x", "c", "v", "b", "n", "m", ".", ",", ":", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, ""
};

static const lv_btnmatrix_ctrl_t kb_ro_lower_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

static const char* const kb_ro_upper[] = {
    "1#", "Q", "W", "E", "R", "T", "Y", "U", "I", "O", "P", LV_SYMBOL_BACKSPACE, "\n",
    "abc", "A", "S", "D", "F", "G", "H", "J", "K", "L", "Ă", LV_SYMBOL_NEW_LINE, "\n",
    "Ş", "Ţ", "Z", "X", "C", "V", "B", "N", "M", ".", ",", ":", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, ""
};

static const lv_btnmatrix_ctrl_t kb_ro_upper_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

/* Latvian keeps the exact QWERTY deck (same alpha positions as English — no
 * letters removed, so loanwords/names still type normally) and promotes the
 * three extra letters with the most everyday use straight onto the deck:
 * š on the home row (like Spanish's ñ / Romanian's ă) and č / ž on the bottom
 * row (like Romanian's ş / ţ). The other eight — ā ē ģ ī ķ ļ ņ ū — stay
 * reachable through the accent popups on their base letter (a/e/g/i/k/l/n/u)
 * and, on physical hardware, the number row (see hw_lv_digits below). All 22
 * upper/lower Latvian glyphs sit in Latin Extended-A (U+0100-017F), fully
 * covered by the bundled extras_* fallback fonts. */
static const char* const kb_lv_lower[] = {
    "1#", "q", "w", "e", "r", "t", "y", "u", "i", "o", "p", LV_SYMBOL_BACKSPACE, "\n",
    "ABC", "a", "s", "d", "f", "g", "h", "j", "k", "l", "š", LV_SYMBOL_NEW_LINE, "\n",
    "č", "ž", "z", "x", "c", "v", "b", "n", "m", ".", ",", ":", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, ""
};

static const lv_btnmatrix_ctrl_t kb_lv_lower_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

static const char* const kb_lv_upper[] = {
    "1#", "Q", "W", "E", "R", "T", "Y", "U", "I", "O", "P", LV_SYMBOL_BACKSPACE, "\n",
    "abc", "A", "S", "D", "F", "G", "H", "J", "K", "L", "Š", LV_SYMBOL_NEW_LINE, "\n",
    "Č", "Ž", "Z", "X", "C", "V", "B", "N", "M", ".", ",", ":", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, KB_LANG_KEY, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, ""
};

static const lv_btnmatrix_ctrl_t kb_lv_upper_ctrl[] = {
    LV_KEYBOARD_CTRL_BTN_FLAGS | 5, EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), EN_KB_BTN(4), LV_BTNMATRIX_CTRL_CHECKED | 7,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 6, EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), EN_KB_BTN(3), LV_BTNMATRIX_CTRL_CHECKED | 7,
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1), LV_BTNMATRIX_CTRL_CHECKED | EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2, 5, LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};

/* One control entry per key: a mismatch silently shifts widths and flags onto
 * the wrong keys (that is how the old KC() macro hid a key and disabled space).
 * Map size = keys + one "\n" separator per row + the terminator. */
#define KB_ASSERT_PAIRED(map, ctrl)                                               \
    static_assert(sizeof(map) / sizeof((map)[0]) == sizeof(ctrl) / sizeof((ctrl)[0]) + 4, \
                  #map " and " #ctrl " must describe the same keys")


KB_ASSERT_PAIRED(kb_bg_lower, kb_bg_lower_ctrl);
KB_ASSERT_PAIRED(kb_bg_upper, kb_bg_upper_ctrl);
KB_ASSERT_PAIRED(kb_ru_lower, kb_ru_lower_ctrl);
KB_ASSERT_PAIRED(kb_ru_upper, kb_ru_upper_ctrl);
KB_ASSERT_PAIRED(kb_uk_lower, kb_uk_lower_ctrl);
KB_ASSERT_PAIRED(kb_uk_upper, kb_uk_upper_ctrl);
KB_ASSERT_PAIRED(kb_sr_lower, kb_sr_lower_ctrl);
KB_ASSERT_PAIRED(kb_sr_upper, kb_sr_upper_ctrl);
KB_ASSERT_PAIRED(kb_el_lower, kb_el_lower_ctrl);
KB_ASSERT_PAIRED(kb_el_upper, kb_el_upper_ctrl);
KB_ASSERT_PAIRED(kb_ar_lower, kb_ar_lower_ctrl);
KB_ASSERT_PAIRED(kb_ar_upper, kb_ar_upper_ctrl);
KB_ASSERT_PAIRED(kb_en_lower, kb_en_lower_ctrl);
KB_ASSERT_PAIRED(kb_en_upper, kb_en_upper_ctrl);
KB_ASSERT_PAIRED(kb_fr_lower, kb_fr_lower_ctrl);
KB_ASSERT_PAIRED(kb_fr_upper, kb_fr_upper_ctrl);
KB_ASSERT_PAIRED(kb_nl_lower, kb_nl_lower_ctrl);
KB_ASSERT_PAIRED(kb_nl_upper, kb_nl_upper_ctrl);
KB_ASSERT_PAIRED(kb_de_lower, kb_de_lower_ctrl);
KB_ASSERT_PAIRED(kb_de_upper, kb_de_upper_ctrl);
KB_ASSERT_PAIRED(kb_es_lower, kb_es_lower_ctrl);
KB_ASSERT_PAIRED(kb_es_upper, kb_es_upper_ctrl);
KB_ASSERT_PAIRED(kb_it_lower, kb_it_lower_ctrl);
KB_ASSERT_PAIRED(kb_it_upper, kb_it_upper_ctrl);
KB_ASSERT_PAIRED(kb_ro_lower, kb_ro_lower_ctrl);
KB_ASSERT_PAIRED(kb_ro_upper, kb_ro_upper_ctrl);
KB_ASSERT_PAIRED(kb_lv_lower, kb_lv_lower_ctrl);
KB_ASSERT_PAIRED(kb_lv_upper, kb_lv_upper_ctrl);

struct OsKeyboardLayout {
    KeyboardLayoutId id;
    const char*      name;
    const char* const* lower_map;
    const lv_btnmatrix_ctrl_t* lower_ctrl;
    const char* const* upper_map;
    const lv_btnmatrix_ctrl_t* upper_ctrl;
};

static const OsKeyboardLayout k_os_layouts[] = {
    { KeyboardLayoutId::EN, "EN",
      kb_en_lower, kb_en_lower_ctrl,
      kb_en_upper, kb_en_upper_ctrl },
    { KeyboardLayoutId::BG, "BG",
      kb_bg_lower, kb_bg_lower_ctrl,
      kb_bg_upper, kb_bg_upper_ctrl },
    { KeyboardLayoutId::RU, "RU",
      kb_ru_lower, kb_ru_lower_ctrl,
      kb_ru_upper, kb_ru_upper_ctrl },
    { KeyboardLayoutId::UK, "UK",
      kb_uk_lower, kb_uk_lower_ctrl,
      kb_uk_upper, kb_uk_upper_ctrl },
    { KeyboardLayoutId::SR, "SR",
      kb_sr_lower, kb_sr_lower_ctrl,
      kb_sr_upper, kb_sr_upper_ctrl },
    { KeyboardLayoutId::EL, "EL",
      kb_el_lower, kb_el_lower_ctrl,
      kb_el_upper, kb_el_upper_ctrl },
    { KeyboardLayoutId::AR, "AR",
      kb_ar_lower, kb_ar_lower_ctrl,
      kb_ar_upper, kb_ar_upper_ctrl },   // Shift: tashkeel, hamza forms, punctuation
    { KeyboardLayoutId::FR, "FR",
      kb_fr_lower, kb_fr_lower_ctrl,
      kb_fr_upper, kb_fr_upper_ctrl },
    { KeyboardLayoutId::NL, "NL",
      kb_nl_lower, kb_nl_lower_ctrl,
      kb_nl_upper, kb_nl_upper_ctrl },
    { KeyboardLayoutId::DE, "DE",
      kb_de_lower, kb_de_lower_ctrl,
      kb_de_upper, kb_de_upper_ctrl },
    { KeyboardLayoutId::ES, "ES",
      kb_es_lower, kb_es_lower_ctrl,
      kb_es_upper, kb_es_upper_ctrl },
    { KeyboardLayoutId::IT, "IT",
      kb_it_lower, kb_it_lower_ctrl,
      kb_it_upper, kb_it_upper_ctrl },
    { KeyboardLayoutId::RO, "RO",
      kb_ro_lower, kb_ro_lower_ctrl,
      kb_ro_upper, kb_ro_upper_ctrl },
    { KeyboardLayoutId::LV, "LV",
      kb_lv_lower, kb_lv_lower_ctrl,
      kb_lv_upper, kb_lv_upper_ctrl },
};

/* ================================================================
 * T-Deck physical keyboard (phonetic transliteration)
 * ================================================================ */

struct HwKeyboardLayout {
    KeyboardLayoutId id;
    const char* name;
};

static const HwKeyboardLayout k_hw_layouts[] = {
    { KeyboardLayoutId::EN, "EN" },
    { KeyboardLayoutId::BG, "BG" },
    { KeyboardLayoutId::RU, "RU" },
    { KeyboardLayoutId::UK, "UK" },
    { KeyboardLayoutId::SR, "SR" },
    { KeyboardLayoutId::EL, "EL" },
    { KeyboardLayoutId::AR, "AR" },
    { KeyboardLayoutId::FR, "FR" },
    { KeyboardLayoutId::NL, "NL" },
    { KeyboardLayoutId::DE, "DE" },
    { KeyboardLayoutId::ES, "ES" },
    { KeyboardLayoutId::IT, "IT" },
    { KeyboardLayoutId::RO, "RO" },
    { KeyboardLayoutId::LV, "LV" },
};

/* Bulgarian phonetic mapping for T-Deck.
 * Index 0 = 'a' / 'A', 1 = 'b' / 'B', etc.
 * nullptr = pass through unchanged (not a mapped letter). */
static const char* hw_bg_lower[26] = {
    "а", "б", "ц", "д", "е", "ф", "г", "х", "и", "й",
    "к", "л", "м", "н", "о", "п", "я", "р", "с", "т",
    "у", "ж", "в", "ь", "ъ", "з"
};

static const char* hw_bg_upper[26] = {
    "А", "Б", "Ц", "Д", "Е", "Ф", "Г", "Х", "И", "Й",
    "К", "Л", "М", "Н", "О", "П", "Я", "Р", "С", "Т",
    "У", "Ж", "В", "Ь", "Ъ", "З"
};

/* Digits 1-4 map to Cyrillic letters; 5-9,0 pass through as numbers.
 * Note: 'ю' replaces the earlier Russian 'э' so the Bulgarian alphabet
 * is fully covered (30 letters). */
static const char* hw_bg_digits[10] = {
    /* 0 */ nullptr,
    /* 1 */ "ш",
    /* 2 */ "щ",
    /* 3 */ "ч",
    /* 4 */ "ю",
    /* 5 */ nullptr,
    /* 6 */ nullptr,
    /* 7 */ nullptr,
    /* 8 */ nullptr,
    /* 9 */ nullptr
};

static const char* hw_bg_digits_shift[10] = {
    /* 0 */ nullptr,
    /* 1 */ "Ш",
    /* 2 */ "Щ",
    /* 3 */ "Ч",
    /* 4 */ "Ю",
    /* 5 */ nullptr,
    /* 6 */ nullptr,
    /* 7 */ nullptr,
    /* 8 */ nullptr,
    /* 9 */ nullptr
};

/* Russian phonetic mapping for T-Deck (homophonic transliteration).
 * a..z -> nearest-sounding Cyrillic; the 7 letters with no Latin homophone
 * (ч щ ъ ь э ю ё) ride on digit keys 1-7. All 33 letters reachable. */
static const char* hw_ru_lower[26] = {
    "а", "б", "ц", "д", "е", "ф", "г", "х", "и", "й",
    "к", "л", "м", "н", "о", "п", "я", "р", "с", "т",
    "у", "в", "ш", "ж", "ы", "з"
};

static const char* hw_ru_upper[26] = {
    "А", "Б", "Ц", "Д", "Е", "Ф", "Г", "Х", "И", "Й",
    "К", "Л", "М", "Н", "О", "П", "Я", "Р", "С", "Т",
    "У", "В", "Ш", "Ж", "Ы", "З"
};

static const char* hw_ru_digits[10] = {
    /* 0 */ nullptr,
    /* 1 */ "ч",
    /* 2 */ "щ",
    /* 3 */ "ъ",
    /* 4 */ "ь",
    /* 5 */ "э",
    /* 6 */ "ю",
    /* 7 */ "ё",
    /* 8 */ nullptr,
    /* 9 */ nullptr
};

static const char* hw_ru_digits_shift[10] = {
    /* 0 */ nullptr,
    /* 1 */ "Ч",
    /* 2 */ "Щ",
    /* 3 */ "Ъ",
    /* 4 */ "Ь",
    /* 5 */ "Э",
    /* 6 */ "Ю",
    /* 7 */ "Ё",
    /* 8 */ nullptr,
    /* 9 */ nullptr
};

/* Ukrainian phonetic for T-Deck (best-effort; g=ґ, h=г, x=х, y=и, i=і).
 * є ж ї ч ш щ ь ю ride digits 1-8. */
static const char* hw_uk_lower[26] = {
    "а", "б", "ц", "д", "е", "ф", "ґ", "г", "і", "й",
    "к", "л", "м", "н", "о", "п", "я", "р", "с", "т",
    "у", "в", "в", "х", "и", "з"
};
static const char* hw_uk_upper[26] = {
    "А", "Б", "Ц", "Д", "Е", "Ф", "Ґ", "Г", "І", "Й",
    "К", "Л", "М", "Н", "О", "П", "Я", "Р", "С", "Т",
    "У", "В", "В", "Х", "И", "З"
};
static const char* hw_uk_digits[10] = {
    nullptr, "ж", "ч", "ш", "щ", "є", "ї", "ь", "ю", nullptr
};
static const char* hw_uk_digits_shift[10] = {
    nullptr, "Ж", "Ч", "Ш", "Щ", "Є", "Ї", "Ь", "Ю", nullptr
};

/* Serbian phonetic for T-Deck (best-effort; Gaj's-Latin homophones, single key:
 * q=љ w=ш x=џ y=њ). ч ћ ђ ж ride digits 1-4. */
static const char* hw_sr_lower[26] = {
    "а", "б", "ц", "д", "е", "ф", "г", "х", "и", "ј",
    "к", "л", "м", "н", "о", "п", "љ", "р", "с", "т",
    "у", "в", "ш", "џ", "њ", "з"
};
static const char* hw_sr_upper[26] = {
    "А", "Б", "Ц", "Д", "Е", "Ф", "Г", "Х", "И", "Ј",
    "К", "Л", "М", "Н", "О", "П", "Љ", "Р", "С", "Т",
    "У", "В", "Ш", "Џ", "Њ", "З"
};
static const char* hw_sr_digits[10] = {
    nullptr, "ч", "ћ", "ђ", "ж", nullptr, nullptr, nullptr, nullptr, nullptr
};
static const char* hw_sr_digits_shift[10] = {
    nullptr, "Ч", "Ћ", "Ђ", "Ж", nullptr, nullptr, nullptr, nullptr, nullptr
};

/* Greek phonetic for T-Deck (ΕΛΟΤ Latin positions). All 24 letters fit a..z;
 * 'q' has no Greek letter (pass-through), 'w' = final sigma ς. */
static const char* hw_el_lower[26] = {
    "α", "β", "ψ", "δ", "ε", "φ", "γ", "η", "ι", "ξ",
    "κ", "λ", "μ", "ν", "ο", "π", nullptr, "ρ", "σ", "τ",
    "θ", "ω", "ς", "χ", "υ", "ζ"
};
static const char* hw_el_upper[26] = {
    "Α", "Β", "Ψ", "Δ", "Ε", "Φ", "Γ", "Η", "Ι", "Ξ",
    "Κ", "Λ", "Μ", "Ν", "Ο", "Π", nullptr, "Ρ", "Σ", "Τ",
    "Θ", "Ω", "Σ", "Χ", "Υ", "Ζ"
};
static const char* hw_el_digits[10]       = { nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr };
static const char* hw_el_digits_shift[10] = { nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr };

/* Arabic-101 physical positions for T-Deck (unicameral -> upper == lower).
 * a..z follow the standard Arabic keyboard; the 7 letters that live on
 * punctuation keys there (ج د ذ ز ط ظ و) ride digits 1-7 so they stay
 * reachable on the T-Deck's compact keyboard. EXPERIMENTAL. */
static const char* hw_ar_lower[26] = {
    "ش", "لا", "ؤ", "ي", "ث", "ب", "ل", "ا", "ه", "ت",
    "ن", "م", "ة", "ى", "خ", "ح", "ض", "ق", "س", "ف",
    "ع", "ر", "ص", "ء", "غ", "ئ"
};
static const char* hw_ar_digits[10] = {
    nullptr, "ج", "د", "ذ", "ز", "ط", "ظ", "و", "ك", nullptr
};
/* Shift: the standard Arabic (101) shift layer, so أ إ آ, the lam-alef pairs, the
 * tashkeel and Arabic punctuation are reachable (#582). Shadda lives on ` there, a key
 * these keyboards do not have, so it takes Shift+Z (~ on the 101). The fonts have no
 * curly quotes, so U and M give a plain apostrophe. ك (on ; there) rides digit 8. */
static const char* hw_ar_upper[26] = {
    "\u0650", "\u0644\u0622", "}", "]", "\u064F", "[", "\u0644\u0623", "\u0623", "\u00F7", "\u0640",
    "\u060C", "/", "'", "\u0622", "\u00D7", "\u061B", "\u064E", "\u064C", "\u064D", "\u0644\u0625",
    "'", "{", "\u064B", "\u0652", "\u0625", "\u0651"
};
/* No shifted digits: the symbol fallback in keyboardLayoutMapHwKey() reads this table
 * for ! @ # $ % ..., and sharing hw_ar_digits made those type ج د ذ ز (#582). */
static const char* hw_ar_digits_shift[10] = { nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr };

/* French AZERTY mapping for the T-Deck's US-QWERTY physical keyboard.
 * We only remap the alpha keys so punctuation/digits remain predictable on the
 * compact hardware; accented letters are still available through accent popups. */
static const char* hw_fr_lower[26] = {
    "q", "b", "c", "d", "e", "f", "g", "h", "i", "j",
    "k", "l", "m", "n", "o", "p", "a", "r", "s", "t",
    "u", "v", "z", "x", "y", "w"
};

static const char* hw_fr_upper[26] = {
    "Q", "B", "C", "D", "E", "F", "G", "H", "I", "J",
    "K", "L", "M", "N", "O", "P", "A", "R", "S", "T",
    "U", "V", "Z", "X", "Y", "W"
};

static const char* hw_fr_digits[10]       = { nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr };
static const char* hw_fr_digits_shift[10] = { nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr };

/* German QWERTZ on the T-Deck's US-QWERTY hardware: swap Y/Z and keep the rest
 * predictable. Umlauts / eszett stay available through accent popups. */
static const char* hw_de_lower[26] = {
    "a", "b", "c", "d", "e", "f", "g", "h", "i", "j",
    "k", "l", "m", "n", "o", "p", "q", "r", "s", "t",
    "u", "v", "w", "x", "z", "y"
};
static const char* hw_de_upper[26] = {
    "A", "B", "C", "D", "E", "F", "G", "H", "I", "J",
    "K", "L", "M", "N", "O", "P", "Q", "R", "S", "T",
    "U", "V", "W", "X", "Z", "Y"
};
static const char* hw_de_digits[10]       = { nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr };
static const char* hw_de_digits_shift[10] = { nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr };

/* Dutch keeps the standard alpha matrix. (The IJ digraph used to sit on a hardware
 * digit slot, but slot 1 is the "1" key AND the back-mapped "!" key, so it broke both
 * — GH #144/#164 — and the digraph now lives only on the on-screen keyboard's key.) */
static const char* hw_nl_lower[26] = {
    "a", "b", "c", "d", "e", "f", "g", "h", "i", "j",
    "k", "l", "m", "n", "o", "p", "q", "r", "s", "t",
    "u", "v", "w", "x", "y", "z"
};
static const char* hw_nl_upper[26] = {
    "A", "B", "C", "D", "E", "F", "G", "H", "I", "J",
    "K", "L", "M", "N", "O", "P", "Q", "R", "S", "T",
    "U", "V", "W", "X", "Y", "Z"
};
static const char* hw_nl_digits[10]       = { nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr };
static const char* hw_nl_digits_shift[10] = { nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr };

/* Spanish stays close to US QWERTY. The digits stay digits (#747): n-tilde comes
 * from the accent box after an 'n', like every other accented Latin letter, and on
 * the T-Deck the only digits there are the Sym layer's, so a remap took them away
 * (and '!' with them, through the shifted-symbol fallback below). */
static const char* hw_es_lower[26] = {
    "a", "b", "c", "d", "e", "f", "g", "h", "i", "j",
    "k", "l", "m", "n", "o", "p", "q", "r", "s", "t",
    "u", "v", "w", "x", "y", "z"
};
static const char* hw_es_upper[26] = {
    "A", "B", "C", "D", "E", "F", "G", "H", "I", "J",
    "K", "L", "M", "N", "O", "P", "Q", "R", "S", "T",
    "U", "V", "W", "X", "Y", "Z"
};
static const char* hw_es_digits[10]       = { nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr };
static const char* hw_es_digits_shift[10] = { nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr };

/* Italian keeps the digits (#747: Sym+W/E/R typed à è ì instead of 1 2 3, and
 * '!' '@' '#' turned into À È Ì through the shifted-symbol fallback). The accented
 * vowels come from the accent box after the vowel, as for Spanish and Romanian. */
static const char* hw_it_lower[26] = {
    "a", "b", "c", "d", "e", "f", "g", "h", "i", "j",
    "k", "l", "m", "n", "o", "p", "q", "r", "s", "t",
    "u", "v", "w", "x", "y", "z"
};
static const char* hw_it_upper[26] = {
    "A", "B", "C", "D", "E", "F", "G", "H", "I", "J",
    "K", "L", "M", "N", "O", "P", "Q", "R", "S", "T",
    "U", "V", "W", "X", "Y", "Z"
};
static const char* hw_it_digits[10]       = { nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr };
static const char* hw_it_digits_shift[10] = { nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr };

/* Romanian keeps the standard alpha matrix and the digits (#747, as Italian): the
 * five special letters come from the accent box after a, i, s or t. */
static const char* hw_ro_lower[26] = {
    "a", "b", "c", "d", "e", "f", "g", "h", "i", "j",
    "k", "l", "m", "n", "o", "p", "q", "r", "s", "t",
    "u", "v", "w", "x", "y", "z"
};
static const char* hw_ro_upper[26] = {
    "A", "B", "C", "D", "E", "F", "G", "H", "I", "J",
    "K", "L", "M", "N", "O", "P", "Q", "R", "S", "T",
    "U", "V", "W", "X", "Y", "Z"
};
static const char* hw_ro_digits[10]       = { nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr };
static const char* hw_ro_digits_shift[10] = { nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,nullptr };

/* Latvian keeps the standard a..z alpha matrix (identical to English, matching
 * the on-screen deck above); the number row surfaces the eight macron/cedilla
 * letters that aren't already promoted onto the deck (č š ž), in alphabetical
 * order of their base letter — same trick as Romanian's digit row. */
static const char* hw_lv_lower[26] = {
    "a", "b", "c", "d", "e", "f", "g", "h", "i", "j",
    "k", "l", "m", "n", "o", "p", "q", "r", "s", "t",
    "u", "v", "w", "x", "y", "z"
};
static const char* hw_lv_upper[26] = {
    "A", "B", "C", "D", "E", "F", "G", "H", "I", "J",
    "K", "L", "M", "N", "O", "P", "Q", "R", "S", "T",
    "U", "V", "W", "X", "Y", "Z"
};
static const char* hw_lv_digits[10]       = { nullptr, "ā", "ē", "ģ", "ī", "ķ", "ļ", "ņ", "ū", nullptr };
static const char* hw_lv_digits_shift[10] = { nullptr, "Ā", "Ē", "Ģ", "Ī", "Ķ", "Ļ", "Ņ", "Ū", nullptr };

/* ================================================================
 * Runtime state
 * ================================================================ */
static KeyboardLayoutId s_current_layout = KeyboardLayoutId::EN;
static uint32_t s_enabled_mask = 0;   // bit i = KeyboardLayoutId i is in the space-cycle (EN implicit)

/* ================================================================
 * Public API
 * ================================================================ */

const char* keyboardLayoutName(KeyboardLayoutId id) {
    if (static_cast<uint8_t>(id) >= KEYBOARD_LAYOUT_COUNT) id = KeyboardLayoutId::EN;
    return k_os_layouts[static_cast<int>(id)].name;
}

/* The maps are compile-time constants in flash, but the language key has to show
 * the ACTIVE layout's code, which changes at run time. So apply() copies the
 * chosen map pointer-by-pointer into these buffers, swapping the KB_LANG_KEY cell
 * for the code, and points LVGL at the copy. LVGL keeps that pointer in its global
 * kb_map[] (see the EN comment above), so the buffers must stay valid while the
 * map is selected — they are file-static and there is exactly one keyboard. */
static const char* s_live_lower[64];
static const char* s_live_upper[64];
// Control maps that go with the live maps when the language key is left out (only
// English enabled): one entry fewer, the key's width handed to the space bar.
static lv_btnmatrix_ctrl_t s_live_lower_ctrl[64];
static lv_btnmatrix_ctrl_t s_live_upper_ctrl[64];
static char     s_lang_code[8];
static uint16_t s_lang_btn = 0xFFFF;

static void kbCopyMapWithLang(const char* const* src, const char** dst, uint16_t* lang_btn,
                              const lv_btnmatrix_ctrl_t* ctrl_src = nullptr,
                              lv_btnmatrix_ctrl_t* ctrl_dst = nullptr) {
    // With ctrl_src/ctrl_dst the language key is DROPPED instead of labelled (only
    // English is enabled, so there is nothing to switch to) and its width goes to
    // the key after it, the space bar, so the row keeps its proportions.
    if (ctrl_src && ctrl_dst) {
        uint16_t out = 0, ci = 0, co = 0;
        lv_btnmatrix_ctrl_t carry = 0;
        for (uint16_t n = 0; src[n] && src[n][0] != '\0' &&
                             out + 1 < (uint16_t)(sizeof s_live_lower / sizeof s_live_lower[0]); ++n) {
            if (strcmp(src[n], "\n") == 0) { dst[out++] = src[n]; continue; }
            const lv_btnmatrix_ctrl_t c = ctrl_src[ci++];
            if (strcmp(src[n], KB_LANG_KEY) == 0) { carry = c & 0x07; continue; }
            lv_btnmatrix_ctrl_t w = (c & 0x07) + carry;
            if (w > 7) w = 7;
            ctrl_dst[co++] = (c & ~(lv_btnmatrix_ctrl_t)0x07) | w;
            carry = 0;
            dst[out++] = src[n];
        }
        dst[out] = nullptr;
        *lang_btn = 0xFFFF;
        return;
    }
    uint16_t n = 0;     // index in the map array (separators included)
    uint16_t btn = 0;   // index among the keys only — what lv_btnmatrix reports
    // Both terminators are in use: the modern maps end with "" (LVGL's own style,
    // see lv_btnmatrix_set_map: map[i][0] == '\0' ends the map) and the legacy ones
    // with NULL. Stop at either, or the copy walks into the next .rodata object.
    for (; src[n] && src[n][0] != '\0' &&
           n + 1 < (uint16_t)(sizeof s_live_lower / sizeof s_live_lower[0]); ++n) {
        if (strcmp(src[n], KB_LANG_KEY) == 0) {
            dst[n] = s_lang_code;
            *lang_btn = btn;   // NOT n: the "\n" row separators are not buttons
        } else {
            dst[n] = src[n];
        }
        if (strcmp(src[n], "\n") != 0) btn++;
    }
    dst[n] = nullptr;
}

bool keyboardLayoutsIsLangKey(uint16_t btn) {
    return btn != 0xFFFF && btn == s_lang_btn;
}

#if defined(HAS_TDISPLAY_P4)
/* ================================================================
 * P4 keyboard shape — runtime remap of every language table
 * ================================================================
 * The tall phone-class panel gets a phone-style deck instead of the stock
 * "numbers row + letters + control row" grid:
 *
 *     [1#] [ABC] [BG]  [◀] [▶] [⌫]      utility row
 *     [ q  w  e  r  t  y  u  i  o  p ]   letters, full width
 *     [ a  s  d  f  g  h  j  k  l  ...]
 *     [ z  x  c  v  b  n  m  ...     ]
 *     [Sym] [        space        ] [↵] [OK]
 *
 * The mode keys that used to squeeze the letter rows ("1#", "ABC", backspace,
 * new line) move out of their way, so the letters take the whole deck width and
 * grow as much as the screen allows; the cursor keys and the language key join
 * the top row. Rebuilding at apply time keeps this shape identical across all
 * 15 layouts without duplicating the tables, and the other boards keep theirs.
 * The SPECIAL map (numbers/symbols layer, reached from "1#") is kb_p4_special,
 * which carries the "-", "_" and ":" dropped from the letter rows.
 */
static void kbP4Remap(const char* const* src, const char** dst,
                      lv_btnmatrix_ctrl_t* ctrl_out, uint16_t* lang_btn) {
    const bool with_lang = keyboardLayoutsAnySecondary();

    // 1) Keep each language's OWN three letter rows — the rows are authored in
    // their native stagger (QWERTY: "a" opens row 2, "z" opens row 3; ЙЦУКЕН;
    // AZERTY; Arabic-101). Only the mode keys are lifted out into the utility
    // row. Redistributing the letters evenly would destroy the stagger and the
    // muscle memory that comes with it.
    const char* letter_rows[3][16];
    int counts[3] = {0, 0, 0};
    int row = 0;
    const char* shift = "ABC";
    for (const char* const* p = src; *p && (*p)[0] != '\0'; ++p) {
        const char* k = *p;
        if (strcmp(k, "\n") == 0) { if (row < 2) ++row; continue; }
        if (strcmp(k, "ABC") == 0 || strcmp(k, "abc") == 0) { shift = k; continue; }
        if (strcmp(k, "1#") == 0 || strcmp(k, KB_LANG_KEY) == 0 ||
            strcmp(k, LV_SYMBOL_BACKSPACE) == 0 || strcmp(k, LV_SYMBOL_NEW_LINE) == 0 ||
            strcmp(k, LV_SYMBOL_KEYBOARD) == 0 || strcmp(k, LV_SYMBOL_LEFT) == 0 ||
            strcmp(k, LV_SYMBOL_RIGHT) == 0 || strcmp(k, LV_SYMBOL_OK) == 0 ||
            strcmp(k, " ") == 0) continue;
        // Punctuation that lives on the symbols page (kb_p4_special): dropping
        // it from the letters page widens every letter and frees the slot the
        // language key now uses.
        if (strcmp(k, "_") == 0 || strcmp(k, "-") == 0 || strcmp(k, ":") == 0) continue;
        if (row < 3 && counts[row] < 16) letter_rows[row][counts[row]++] = k;
    }

    int o = 0, c = 0;
    int key_index = 0;   // button index (separators excluded) — the language key
                         // now lives in the last letter row, so its index moves
    auto put = [&](const char* key, lv_btnmatrix_ctrl_t ctrl) {
        if (o + 1 < 64 && c + 1 < 64) { dst[o++] = key; ctrl_out[c++] = ctrl; ++key_index; }
    };
    auto sep = [&]() { if (o + 1 < 64) dst[o++] = "\n"; };

    // Top utility row: numbers mode, shift (widest slot — "ABC"/"abc" is three
    // glyphs), language, rotate (replaces the floating rotate arrows, which
    // hovered over the composer buttons), cursor arrows, backspace.
    // Widths sum to 32 units: 1#=5 ABC=7 ROT=5 quick replies=4 emoji=4 ⌫=7.
    put("1#", LV_KEYBOARD_CTRL_BTN_FLAGS | 5);
    put(shift, LV_KEYBOARD_CTRL_BTN_FLAGS | 7);
    // Labels that actually render on this panel: the custom UI_ICON_* glyphs
    // come out as "*" there (their font is not in the key font's fallback
    // chain), so the rotate key uses LVGL's own circular-arrow symbol and the
    // two pickers are plain short labels.
    put(LV_SYMBOL_REFRESH, LV_KEYBOARD_CTRL_BTN_FLAGS | 5);
    put(LV_SYMBOL_PASTE, LV_KEYBOARD_CTRL_BTN_FLAGS | 4);          // quick replies
    put("\xF0\x9F\x98\x8A", LV_KEYBOARD_CTRL_BTN_FLAGS | 4);     // 😊 colour emoji
    put(LV_SYMBOL_BACKSPACE, LV_BTNMATRIX_CTRL_CHECKED | 7);
    sep();
    for (int r = 0; r < 3; ++r) {
        for (int i = 0; i < counts[r]; ++i) put(letter_rows[r][i], EN_KB_BTN(4));
        sep();
    }
    if (lang_btn && !with_lang) *lang_btn = 0xFFFF;
    put(LV_SYMBOL_KEYBOARD, LV_KEYBOARD_CTRL_BTN_FLAGS | 4);
    // The language key is the bottom row's second cell and wide enough for a
    // two-letter code without crowding ("EN"/"BG"/"RU").
    if (with_lang) {
        if (lang_btn) *lang_btn = (uint16_t)key_index;
        put(s_lang_code, LV_KEYBOARD_CTRL_BTN_FLAGS | 6);
    }
    put(" ", 7);
    put(LV_SYMBOL_NEW_LINE, LV_KEYBOARD_CTRL_BTN_FLAGS | 4);
    put(LV_SYMBOL_OK, LV_KEYBOARD_CTRL_BTN_FLAGS | 4);
    dst[o] = nullptr;
}

// Symbols page ("1#"). LVGL's default SPECIAL map has no "-", "_" or ":", and
// kbP4Remap drops those from the letters page, so they get their own row here
// alongside the other ASCII punctuation the default map lacks.
static const char* const kb_p4_special[] = {
    "1", "2", "3", "4", "5", "6", "7", "8", "9", "0", LV_SYMBOL_BACKSPACE, "\n",
    "abc", "+", "&", "/", "*", "=", "%", "!", "?", "#", "<", ">", "\n",
    "\\", "@", "$", "(", ")", "{", "}", "[", "]", ";", "\"", "'", "\n",
    "-", "_", ":", "~", "|", "^", "`", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, ""
};

static const lv_btnmatrix_ctrl_t kb_p4_special_ctrl[] = {
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    LV_BTNMATRIX_CTRL_CHECKED | 2,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, 6,
    LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};
// One control word per key: the map also holds 4 row breaks and its terminator.
static_assert(sizeof(kb_p4_special) / sizeof(kb_p4_special[0]) ==
              sizeof(kb_p4_special_ctrl) / sizeof(kb_p4_special_ctrl[0]) + 5,
              "P4 symbols page: map and control map out of step");

#endif  // HAS_TDISPLAY_P4

#if defined(HELTEC_LORA_V4_TFT) && defined(HELTEC_LORA_V4_R8)
// LVGL's own symbols page, to put back when large keys go off: lv_keyboard_set_map() writes
// LVGL's global table, so setting the large page replaced the stock one until a reboot.
static const char* const kb_stock_special[] = {
    "1", "2", "3", "4", "5", "6", "7", "8", "9", "0", LV_SYMBOL_BACKSPACE, "\n",
    "abc", "+", "&", "/", "*", "=", "%", "!", "?", "#", "<", ">", "\n",
    "\\", "@", "$", "(", ")", "{", "}", "[", "]", ";", "\"", "'", "\n",
    LV_SYMBOL_KEYBOARD, LV_SYMBOL_LEFT, " ", LV_SYMBOL_RIGHT, LV_SYMBOL_OK, ""
};
static const lv_btnmatrix_ctrl_t kb_stock_special_ctrl[] = {
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    LV_BTNMATRIX_CTRL_CHECKED | 2,
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1), EN_KB_BTN(1),
    LV_KEYBOARD_CTRL_BTN_FLAGS | 2, LV_BTNMATRIX_CTRL_CHECKED | 2, 6,
    LV_BTNMATRIX_CTRL_CHECKED | 2, LV_KEYBOARD_CTRL_BTN_FLAGS | 2
};
static_assert(sizeof(kb_stock_special) / sizeof(kb_stock_special[0]) ==
              sizeof(kb_stock_special_ctrl) / sizeof(kb_stock_special_ctrl[0]) + 4,
              "stock symbols page: map and control map out of step");
#endif

void keyboardLayoutsApply(lv_obj_t* keyboard, KeyboardLayoutId id) {
    if (static_cast<uint8_t>(id) >= KEYBOARD_LAYOUT_COUNT) id = KeyboardLayoutId::EN;
    // Track the active layout even with NO on-screen keyboard to re-map — the
    // Tanmatsu cycles layouts via double-space with keyboard == nullptr, and
    // the early return here used to skip the state change, making the cycle a
    // permanent no-op on that board.
    s_current_layout = id;
    if (!keyboard) return;

  const OsKeyboardLayout& lo = k_os_layouts[static_cast<int>(id)];
#if defined(HELTEC_LORA_V4_TFT)
#if defined(HELTEC_LORA_V4_R8)
  if (s_large_keys)
#endif
  {
    if (id == KeyboardLayoutId::EN && !s_large_keys) {
        lv_keyboard_set_map(keyboard, LV_KEYBOARD_MODE_TEXT_LOWER,
                                                const_cast<const char**>(kb_v4_lower), kb_v4_text_ctrl);
        lv_keyboard_set_map(keyboard, LV_KEYBOARD_MODE_TEXT_UPPER,
                                                const_cast<const char**>(kb_v4_upper), kb_v4_text_ctrl);
    } else {
        kbV4BuildSecondary(lo.lower_map, false, kb_v4_secondary_lower,
                           kb_v4_secondary_lower_ctrl);
        kbV4BuildSecondary(lo.upper_map, true, kb_v4_secondary_upper,
                           kb_v4_secondary_upper_ctrl);
        lv_keyboard_set_map(keyboard, LV_KEYBOARD_MODE_TEXT_LOWER,
                            kb_v4_secondary_lower, kb_v4_secondary_lower_ctrl);
        lv_keyboard_set_map(keyboard, LV_KEYBOARD_MODE_TEXT_UPPER,
                            kb_v4_secondary_upper, kb_v4_secondary_upper_ctrl);
    }
    lv_keyboard_set_map(keyboard, LV_KEYBOARD_MODE_SPECIAL,
                                            const_cast<const char**>(kb_v4_special), kb_v4_special_ctrl);
    lv_keyboard_set_map(keyboard, LV_KEYBOARD_MODE_USER_1,
                                            const_cast<const char**>(kb_v4_special_more), kb_v4_special_ctrl);
    s_lang_btn = 0xFFFF;   // V4 keeps the floating language button instead
    return;
  }
#endif
#if !defined(HELTEC_LORA_V4_TFT) || defined(HELTEC_LORA_V4_R8)
  snprintf(s_lang_code, sizeof s_lang_code, "%s", lo.name);
#if !defined(HAS_TDISPLAY_P4)
  uint16_t lower_lang_btn = 0xFFFF;
#endif
  // NOT const: LVGL keeps the pointer in its global kb_map[] and reads it back on
  // every mode switch, so these buffers are the maps for as long as the layout is
  // active (see the s_live_* comment above).
#if defined(HAS_TDISPLAY_P4)
  kbP4Remap(lo.lower_map, s_live_lower, s_live_lower_ctrl, nullptr);
  kbP4Remap(lo.upper_map, s_live_upper, s_live_upper_ctrl, &s_lang_btn);
  lv_keyboard_set_map(keyboard, LV_KEYBOARD_MODE_TEXT_LOWER, const_cast<const char**>(s_live_lower), s_live_lower_ctrl);
  lv_keyboard_set_map(keyboard, LV_KEYBOARD_MODE_TEXT_UPPER, const_cast<const char**>(s_live_upper), s_live_upper_ctrl);
  lv_keyboard_set_map(keyboard, LV_KEYBOARD_MODE_SPECIAL, const_cast<const char**>(kb_p4_special), kb_p4_special_ctrl);
#else
#if defined(HELTEC_LORA_V4_R8)
  lv_keyboard_set_map(keyboard, LV_KEYBOARD_MODE_SPECIAL, const_cast<const char**>(kb_stock_special), kb_stock_special_ctrl);
#endif
  if (keyboardLayoutsAnySecondary()) {
    kbCopyMapWithLang(lo.lower_map, s_live_lower, &lower_lang_btn);
    kbCopyMapWithLang(lo.upper_map, s_live_upper, &s_lang_btn);   // same cell index in both
    lv_keyboard_set_map(keyboard, LV_KEYBOARD_MODE_TEXT_LOWER, const_cast<const char**>(s_live_lower), lo.lower_ctrl);
    lv_keyboard_set_map(keyboard, LV_KEYBOARD_MODE_TEXT_UPPER, const_cast<const char**>(s_live_upper), lo.upper_ctrl);
  } else {
    // Only English: no language key at all, the space bar takes its room.
    kbCopyMapWithLang(lo.lower_map, s_live_lower, &lower_lang_btn, lo.lower_ctrl, s_live_lower_ctrl);
    kbCopyMapWithLang(lo.upper_map, s_live_upper, &s_lang_btn, lo.upper_ctrl, s_live_upper_ctrl);
    lv_keyboard_set_map(keyboard, LV_KEYBOARD_MODE_TEXT_LOWER, const_cast<const char**>(s_live_lower), s_live_lower_ctrl);
    lv_keyboard_set_map(keyboard, LV_KEYBOARD_MODE_TEXT_UPPER, const_cast<const char**>(s_live_upper), s_live_upper_ctrl);
  }
#endif  // HAS_TDISPLAY_P4
#endif
}

KeyboardLayoutId keyboardLayoutsGetCurrent() {
    return s_current_layout;
}

KeyboardLayoutId keyboardLayoutsCycle(lv_obj_t* keyboard) {
    uint32_t mask = s_enabled_mask | 1u;   // English is always part of the cycle
    int cur = static_cast<int>(s_current_layout);
    // Walk forward from the current layout to the next enabled one, wrapping.
    for (int step = 1; step <= KEYBOARD_LAYOUT_COUNT; ++step) {
        int n = (cur + step) % KEYBOARD_LAYOUT_COUNT;
        if (mask & (1u << n)) {
            keyboardLayoutsApply(keyboard, static_cast<KeyboardLayoutId>(n));
            return s_current_layout;
        }
    }
    return s_current_layout;  // nothing enabled but EN — stay put
}

uint32_t keyboardLayoutsGetEnabledMask() { return s_enabled_mask; }

bool keyboardLayoutsAnySecondary() {
    return (s_enabled_mask & ~1u) != 0u;   // any non-English layout switched on
}

void keyboardLayoutsSetEnabledMask(uint32_t mask) {
    s_enabled_mask = mask & ((1u << KEYBOARD_LAYOUT_COUNT) - 1u);
    // If the active layout was just switched off, fall back to English.
    if (s_current_layout != KeyboardLayoutId::EN &&
        !(s_enabled_mask & (1u << static_cast<int>(s_current_layout)))) {
        s_current_layout = KeyboardLayoutId::EN;
    }
}

/* Per-layout physical-key tables. Index by KeyboardLayoutId. A null `lower`
 * means pass-through (English). Adding a language = add one row here plus its
 * four arrays above — no code changes. Keep this in enum order. */
struct HwPhoneticMap {
    const char* const* lower;          // 26, a..z
    const char* const* upper;          // 26, A..Z
    const char* const* digits;         // 10, '0'..'9'
    const char* const* digits_shift;   // 10, shifted number row
};
static const HwPhoneticMap k_hw_maps[KEYBOARD_LAYOUT_COUNT] = {
    /* EN */ { nullptr,      nullptr,      nullptr,        nullptr },
    /* BG */ { hw_bg_lower,  hw_bg_upper,  hw_bg_digits,   hw_bg_digits_shift },
    /* RU */ { hw_ru_lower,  hw_ru_upper,  hw_ru_digits,   hw_ru_digits_shift },
    /* UK */ { hw_uk_lower,  hw_uk_upper,  hw_uk_digits,   hw_uk_digits_shift },
    /* SR */ { hw_sr_lower,  hw_sr_upper,  hw_sr_digits,   hw_sr_digits_shift },
    /* EL */ { hw_el_lower,  hw_el_upper,  hw_el_digits,   hw_el_digits_shift },
    /* AR */ { hw_ar_lower,  hw_ar_upper,  hw_ar_digits,   hw_ar_digits_shift },
    /* FR */ { hw_fr_lower,  hw_fr_upper,  hw_fr_digits,   hw_fr_digits_shift },
    /* NL */ { hw_nl_lower,  hw_nl_upper,  hw_nl_digits,   hw_nl_digits_shift },
    /* DE */ { hw_de_lower,  hw_de_upper,  hw_de_digits,   hw_de_digits_shift },
    /* ES */ { hw_es_lower,  hw_es_upper,  hw_es_digits,   hw_es_digits_shift },
    /* IT */ { hw_it_lower,  hw_it_upper,  hw_it_digits,   hw_it_digits_shift },
    /* RO */ { hw_ro_lower,  hw_ro_upper,  hw_ro_digits,   hw_ro_digits_shift },
    /* LV */ { hw_lv_lower,  hw_lv_upper,  hw_lv_digits,   hw_lv_digits_shift },
};

const char* keyboardLayoutMapHwKey(KeyboardLayoutId id, int key, bool shifted) {
    uint8_t idx = static_cast<uint8_t>(id);
    if (idx >= KEYBOARD_LAYOUT_COUNT) return nullptr;
    const HwPhoneticMap& m = k_hw_maps[idx];
    if (!m.lower) return nullptr;  // English / pass-through

    if (key >= 'a' && key <= 'z') return m.lower[key - 'a'];
    if (key >= 'A' && key <= 'Z') return m.upper[key - 'A'];
    if (key >= '0' && key <= '9') {
        int d = key - '0';
        return shifted ? m.digits_shift[d] : m.digits[d];
    }
    /* Arabic writes its own question mark (Shift+/ on the Arabic 101 layout). */
    if (id == KeyboardLayoutId::AR && key == '?') return "\u061F";
    /* A keyboard that sends the shifted symbol ('!' for Shift+1, etc.) instead
     * of the digit+shift flag: map the US-QWERTY top-row symbol to its digit
     * index and reuse the layout's shifted-digit glyph. */
    static const char sym[] = ")!@#$%^&*(";  // sym[d] == Shift+d
    for (int d = 0; d <= 9; ++d) {
        if (key == sym[d]) return m.digits_shift[d];
    }
    return nullptr;  /* pass through unchanged (space, punctuation, etc.) */
}
