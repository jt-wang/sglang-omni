# Lexicon Attribution Notice

`voxt-ime-zh.dat` is compiled offline by `Voxt/ios/scripts/build-ime-lexicon.py`
from the Wanxiang Simplified Chinese dictionary (`amzxyz/rime-wanxiang-data`,
https://github.com/amzxyz/rime-wanxiang-data), licensed under the
Creative Commons Attribution 4.0 International License (CC BY 4.0).

Changes made:
- Tone marks stripped to canonical toneless Mandarin syllables.
- Filtered to common characters and balanced high-frequency phrases (2–6 characters).
- Weights converted to log10 probabilities and packed into a read-only binary format (`VXIM` v1) for `mmap` access on iOS.
