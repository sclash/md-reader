# Fallback faces

Hangul 다람쥐 헌 쳇바퀴에 타고파, then Latin text after it on the same line.

Kana with a kern: 日本語のテキスト, then Latin text after it on the same line.

Noto Sans Math (CFF): ✓ ⦁ ↸ ∬ ∯ ⊿, and Noto Sans Symbols 2 (CFF): ❀ ⛆ ⬖ ⭞.

Thai (TrueType): ฌาำๅ ภาษาไทย, and Georgian (TrueType): ᲿᲣᲧ Ⴅ Ⴉ.

Code reaches fallback faces too: `한국어`, `✓ ❀` and `ภาษา`, then back to Latin text.

A run reuses its fallback face: 한국어 ✓ and ★ 다 take Noto Sans CJK, ไทย ✓ ★ and a ✓ take Noto Sans Math, as does 다 😄 ✓ after the emoji; in code `한국어 ✓`, `✓ 다` and `다a✓`.
