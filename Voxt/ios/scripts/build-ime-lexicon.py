#!/usr/bin/env python3
"""Compile an mmap-ready binary Chinese lexicon (VXIM v1) for VoxtIME.

Supports two license-safe sources with identical binary output:
  - wanxiang (default): amzxyz/rime-wanxiang-data (CC-BY-4.0), trimmed to
    common characters + high-frequency modern phrases for compact size.
  - pinyin-simp: rime/rime-pinyin-simp (Apache-2.0) + optional THUOCL (MIT).

Binary format (VXIM v1, little-endian, 4-byte aligned header):
  Header (64 bytes):
    [0..4]   magic            b"VXIM"
    [4..8]   version          uint32 = 1
    [8..12]  syllableCount    uint32
    [12..16] keyCount         uint32
    [16..20] entryCount       uint32
    [20..24] assocKeyCount    uint32
    [24..28] assocEntryCount  uint32
    [28..32] maxPhraseLen     uint32
    [32..36] syllableTableOff uint32  (syllableCount * 4: stringPool offset)
    [36..40] keyIndexOff      uint32  (keyCount * 16: seqOff u32, seqLen u16, entryCnt u16, firstEntry u32, maxScoreQ16 i32)
    [40..44] seqPoolOff       uint32  (uint16[] syllable IDs)
    [44..48] entryTableOff    uint32  (entryCount * 8: strOff u32, strLen u16, scoreQ16 i16)
    [48..52] assocKeyOff      uint32  (assocKeyCount * 12: strOff u32, strLen u16, entryCnt u16, firstEntry u32)
    [52..56] assocEntryOff    uint32  (assocEntryCount * 8: strOff u32, strLen u16, scoreQ16 i16)
    [56..60] stringPoolOff    uint32
    [60..64] stringPoolSize   uint32
"""

import argparse
import collections
import math
import pathlib
import re
import struct
import urllib.request
import zipfile
import unicodedata

WANXIANG_URL = "https://github.com/amzxyz/rime-wanxiang-data/releases/download/dict-nightly/dicts.zip"
PINYIN_SIMP_URL = "https://raw.githubusercontent.com/rime/rime-pinyin-simp/master/pinyin_simp.dict.yaml"

TONE_MAP = str.maketrans(
    "āáǎàēéěèīíǐìōóǒòūúǔùǖǘǚǜüêńňǹḿ",
    "aaaaeeeeiiiioooouuuuvvvvvennnm",
)

# Canonical toneless Mandarin syllables (matching standard Pinyin & Xiaohe Shuangpin).
VALID_SYLLABLES = frozenset(
    "a ai an ang ao "
    "ba bai ban bang bao bei ben beng bi bian biao bie bin bing bo bu "
    "ca cai can cang cao ce cen ceng cha chai chan chang chao che chen cheng chi chong chou chu chua chuai chuan chuang chui chun chuo ci cong cou cu cuan cui cun cuo "
    "da dai dan dang dao de dei den deng di dia dian diao die ding diu dong dou du duan dui dun duo "
    "e ei en eng er "
    "fa fan fang fei fen feng fo fou fu "
    "ga gai gan gang gao ge gei gen geng gong gou gu gua guai guan guang gui gun guo "
    "ha hai han hang hao he hei hen heng hong hou hu hua huai huan huang hui hun huo "
    "ji jia jian jiang jiao jie jin jing jiong jiu ju juan jue jun "
    "ka kai kan kang kao ke kei ken keng kong kou ku kua kuai kuan kuang kui kun kuo "
    "la lai lan lang lao le lei leng li lia lian liang liao lie lin ling liu lo long lou lu luan lun luo lv lve "
    "ma mai man mang mao me mei men meng mi mian miao mie min ming miu mo mou mu "
    "na nai nan nang nao ne nei nen neng ni nian niang niao nie nin ning niu nong nou nu nuan nun nuo nv nve "
    "o ou "
    "pa pai pan pang pao pei pen peng pi pian piao pie pin ping po pou pu "
    "qi qia qian qiang qiao qie qin qing qiong qiu qu quan que qun "
    "ran rang rao re ren reng ri rong rou ru rua ruan rui run ruo "
    "sa sai san sang sao se sen seng sha shai shan shang shao she shei shen sheng shi shou shu shua shuai shuan shuang shui shun shuo si song sou su suan sui sun suo "
    "ta tai tan tang tao te tei teng ti tian tiao tie ting tong tou tu tuan tui tun tuo "
    "wa wai wan wang wei wen weng wo wu "
    "xi xia xian xiang xiao xie xin xing xiong xiu xu xuan xue xun "
    "ya yan yang yao ye yi yin ying yo yong you yu yuan yue yun "
    "za zai zan zang zao ze zei zen zeng zha zhai zhan zhang zhao zhe zhei zhen zheng zhi zhong zhou zhu zhua zhuai zhuan zhuang zhui zhun zhuo zi zong zou zu zuan zui zun zuo".split()
)

HAN_RE = re.compile(r"^[\u4e00-\u9fff]+$")


def normalize_syllable(raw: str) -> str:
    s = unicodedata.normalize("NFC", raw.strip().lower()).translate(TONE_MAP)
    s = re.sub(r"[^a-z]", "", s)
    if not s:
        return ""
    if s in ("lue", "nue"):
        s = s[0] + "ve"
    if len(s) >= 2 and s[0] in "jqxy" and s[1] == "v":
        s = s[0] + "u" + s[2:]
    return s if s in VALID_SYLLABLES else ""


def is_gbk_or_common(word: str) -> bool:
    if not HAN_RE.match(word):
        return False
    try:
        word.encode("gb18030")
        return True
    except UnicodeEncodeError:
        return False


def is_gb2312(word: str) -> bool:
    try:
        word.encode("gb2312")
        return True
    except UnicodeEncodeError:
        return False


def download_cached(url: str, cache_path: pathlib.Path) -> pathlib.Path:
    cache_path.parent.mkdir(parents=True, exist_ok=True)
    if not cache_path.exists():
        print(f"Downloading {url} -> {cache_path}")
        req = urllib.request.Request(url, headers={"User-Agent": "VoxtLexiconBuilder/1.0"})
        with urllib.request.urlopen(req, timeout=180) as resp:
            cache_path.write_bytes(resp.read())
    return cache_path


def parse_rime_lines(lines):
    in_body = False
    for raw in lines:
        line = raw.rstrip("\r\n")
        if line == "...":
            in_body = True
            continue
        if not in_body or not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) < 2:
            continue
        word = parts[0].strip()
        if not HAN_RE.match(word):
            continue
        syls = tuple(normalize_syllable(tok) for tok in parts[1].strip().split())
        if len(syls) != len(word) or any(not s for s in syls):
            continue
        weight = 1
        if len(parts) >= 3:
            w_str = parts[2].strip().rstrip("%")
            if w_str.isdigit():
                weight = max(1, int(w_str))
        yield word, syls, weight


def load_wanxiang(cache_dir: pathlib.Path, max_phrases: int, max_phrase_len: int):
    zip_path = download_cached(WANXIANG_URL, cache_dir / "wanxiang_dicts.zip")
    char_weights = collections.defaultdict(int)
    phrase_weights = collections.defaultdict(int)

    with zipfile.ZipFile(zip_path) as zf:
        # 1. Single characters from zi.dict.yaml
        with zf.open("dicts/zi.dict.yaml") as f:
            lines = (b.decode("utf-8", errors="ignore") for b in f)
            for word, syls, w in parse_rime_lines(lines):
                if len(word) != 1:
                    continue
                # Keep all GB2312 characters + higher-frequency BMP characters
                if is_gb2312(word) or w >= 200:
                    char_weights[(word, syls)] += w

        valid_chars = {w for (w, _) in char_weights.keys()}

        # 2. Core phrases from jichu.dict.yaml + duoyin.dict.yaml + high-freq diming.dict.yaml
        for dict_name, min_w, boost in [
            ("dicts/jichu.dict.yaml", 100, 1),
            ("dicts/duoyin.dict.yaml", 1, 2),
            ("dicts/diming.dict.yaml", 400, 1),
        ]:
            if dict_name not in zf.namelist():
                continue
            with zf.open(dict_name) as f:
                lines = (b.decode("utf-8", errors="ignore") for b in f)
                for word, syls, w in parse_rime_lines(lines):
                    if not (2 <= len(word) <= max_phrase_len):
                        continue
                    if w < min_w:
                        continue
                    if not all(ch in valid_chars for ch in word):
                        continue
                    phrase_weights[(word, syls)] += w * boost

    # Balanced per-length quotas so high-frequency 3-char conversational fragments
    # do not crowd out essential 2-char and 4-char vocabulary (e.g., 双拼, 全拼, 语音输入).
    by_len = collections.defaultdict(list)
    for k, w in phrase_weights.items():
        by_len[len(k[0])].append((k, w))

    quotas = {
        2: int(max_phrases * 0.58),
        3: int(max_phrases * 0.16),
        4: int(max_phrases * 0.22),
        5: int(max_phrases * 0.025),
        6: int(max_phrases * 0.015),
    }
    entries = dict(char_weights)
    for length, items in by_len.items():
        items.sort(key=lambda kv: (-kv[1], kv[0][0]))
        limit = quotas.get(length, 1000)
        for k, w in items[:limit]:
            entries[k] = entries.get(k, 0) + w
    return entries


def load_pinyin_simp(cache_dir: pathlib.Path, max_phrases: int, max_phrase_len: int):
    yaml_path = download_cached(PINYIN_SIMP_URL, cache_dir / "pinyin_simp.dict.yaml")
    entries = collections.defaultdict(int)
    with yaml_path.open("r", encoding="utf-8") as f:
        for word, syls, w in parse_rime_lines(f):
            if 1 <= len(word) <= max_phrase_len:
                entries[(word, syls)] += w
    chars = {k: v for k, v in entries.items() if len(k[0]) == 1}
    phrases = sorted(
        ((k, v) for k, v in entries.items() if len(k[0]) >= 2),
        key=lambda kv: -kv[1],
    )[:max_phrases]
    out = dict(chars)
    out.update(phrases)
    return out


def build_binary(
    entries: dict,
    out_path: pathlib.Path,
    max_phrase_len: int,
    max_single_per_syl: int = 80,
    max_phrase_per_seq: int = 12,
    max_assoc_keys: int = 12000,
    max_assoc_per_key: int = 10,
):
    syllables = sorted(VALID_SYLLABLES)
    syl_to_id = {s: i for i, s in enumerate(syllables)}

    total_mass = float(sum(entries.values()))
    # Floor score at -9.999 so int16 Q1000 fits easily in [-32768, 0].
    def to_q16(weight: int) -> int:
        p = max(weight, 1) / total_mass
        score = max(-12.0, min(-0.001, math.log10(p)))
        return int(round(score * 1000.0))

    # Group by syllable-ID tuple
    grouped = collections.defaultdict(list)
    for (word, syls), w in entries.items():
        seq = tuple(syl_to_id[s] for s in syls)
        grouped[seq].append((word, to_q16(w), w))

    # Prune per-key candidate lists (sorted descending by score)
    sorted_keys = sorted(grouped.keys())
    pruned_groups = []
    for seq in sorted_keys:
        cands = grouped[seq]
        cands.sort(key=lambda x: (-x[1], x[0]))
        limit = max_single_per_syl if len(seq) == 1 else max_phrase_per_seq
        cands = cands[:limit]
        pruned_groups.append((seq, cands))

    # Build next-word association table from high-frequency phrases (len 2..4)
    assoc_raw = collections.defaultdict(lambda: collections.defaultdict(int))
    for (word, _syls), w in entries.items():
        if len(word) < 2 or len(word) > 4:
            continue
        if w < 1500:
            continue
        # 1-char lead -> rest of phrase
        assoc_raw[word[0]][word[1:]] = max(assoc_raw[word[0]][word[1:]], w)
        # 2-char lead -> rest of phrase (for 3-4 char words)
        if len(word) >= 3:
            assoc_raw[word[:2]][word[2:]] = max(assoc_raw[word[:2]][word[2:]], w)

    # Keep top max_assoc_keys by max continuation weight
    assoc_ranked = sorted(
        assoc_raw.items(),
        key=lambda kv: -max(kv[1].values()),
    )[:max_assoc_keys]
    assoc_items = []
    for lead, conts in assoc_ranked:
        top_conts = sorted(conts.items(), key=lambda kv: (-kv[1], kv[0]))[:max_assoc_per_key]
        assoc_items.append((lead.encode("utf-8"), [(c.encode("utf-8"), to_q16(w)) for c, w in top_conts]))
    # Sort association keys by raw UTF-8 bytes for binary search in Swift
    assoc_items.sort(key=lambda item: item[0])

    # String pool (deduplicated)
    pool = bytearray()
    intern_map = {}

    def intern(b: bytes, null_term: bool = False) -> tuple[int, int]:
        key = (b, null_term)
        if key in intern_map:
            return intern_map[key]
        off = len(pool)
        pool.extend(b)
        if null_term:
            pool.append(0)
        intern_map[key] = (off, len(b))
        return off, len(b)

    syl_offsets = [intern(s.encode("ascii"), null_term=True)[0] for s in syllables]

    seq_pool = bytearray()
    key_index = bytearray()
    entry_table = bytearray()
    entry_count = 0

    for seq, cands in pruned_groups:
        seq_off = len(seq_pool) // 2
        for sid in seq:
            seq_pool.extend(struct.pack("<H", sid))
        first_entry = entry_count
        max_score = cands[0][1]
        key_index.extend(struct.pack("<IHHII", seq_off, len(seq), len(cands), first_entry, max_score & 0xFFFFFFFF))
        for word, score_q16, _w in cands:
            s_off, s_len = intern(word.encode("utf-8"), null_term=False)
            entry_table.extend(struct.pack("<IHh", s_off, s_len, score_q16))
            entry_count += 1

    assoc_key_table = bytearray()
    assoc_entry_table = bytearray()
    assoc_entry_count = 0
    for lead_b, conts in assoc_items:
        l_off, l_len = intern(lead_b, null_term=False)
        first = assoc_entry_count
        assoc_key_table.extend(struct.pack("<IHHI", l_off, l_len, len(conts), first))
        for c_b, score_q16 in conts:
            c_off, c_len = intern(c_b, null_term=False)
            assoc_entry_table.extend(struct.pack("<IHh", c_off, c_len, score_q16))
            assoc_entry_count += 1

    syl_table = b"".join(struct.pack("<I", off) for off in syl_offsets)

    def pad4(buf: bytes) -> bytes:
        rem = len(buf) % 4
        return buf if rem == 0 else buf + b"\x00" * (4 - rem)

    syl_table_p = pad4(syl_table)
    key_index_p = pad4(bytes(key_index))
    seq_pool_p = pad4(bytes(seq_pool))
    entry_table_p = pad4(bytes(entry_table))
    assoc_key_p = pad4(bytes(assoc_key_table))
    assoc_entry_p = pad4(bytes(assoc_entry_table))
    pool_p = pad4(bytes(pool))

    off_syl = 64
    off_key = off_syl + len(syl_table_p)
    off_seq = off_key + len(key_index_p)
    off_entry = off_seq + len(seq_pool_p)
    off_akey = off_entry + len(entry_table_p)
    off_aentry = off_akey + len(assoc_key_p)
    off_pool = off_aentry + len(assoc_entry_p)

    header = struct.pack(
        "<4s15I",
        b"VXIM",
        1,
        len(syllables),
        len(pruned_groups),
        entry_count,
        len(assoc_items),
        assoc_entry_count,
        max_phrase_len,
        off_syl,
        off_key,
        off_seq,
        off_entry,
        off_akey,
        off_aentry,
        off_pool,
        len(pool),
    )
    assert len(header) == 64

    out_path.parent.mkdir(parents=True, exist_ok=True)
    blob = header + syl_table_p + key_index_p + seq_pool_p + entry_table_p + assoc_key_p + assoc_entry_p + pool_p
    out_path.write_bytes(blob)
    print(
        f"Built {out_path} ({len(blob) / 1024 / 1024:.2f} MB): "
        f"syllables={len(syllables)}, keys={len(pruned_groups)}, entries={entry_count}, "
        f"assocKeys={len(assoc_items)}, assocEntries={assoc_entry_count}"
    )


def main():
    parser = argparse.ArgumentParser(description="Build binary Chinese lexicon for VoxtIME")
    parser.add_argument("--source", choices=["wanxiang", "pinyin-simp"], default="wanxiang")
    parser.add_argument("--max-phrases", type=int, default=145000)
    parser.add_argument("--max-phrase-len", type=int, default=6)
    parser.add_argument(
        "--cache-dir",
        type=pathlib.Path,
        default=pathlib.Path(__file__).resolve().parents[1] / "build" / "lexicon-cache",
    )
    parser.add_argument(
        "--output",
        type=pathlib.Path,
        default=pathlib.Path(__file__).resolve().parents[1]
        / "VoxtKit"
        / "Sources"
        / "VoxtIME"
        / "Resources"
        / "voxt-ime-zh.dat",
    )
    args = parser.parse_args()

    if args.source == "wanxiang":
        entries = load_wanxiang(args.cache_dir, args.max_phrases, args.max_phrase_len)
    else:
        entries = load_pinyin_simp(args.cache_dir, args.max_phrases, args.max_phrase_len)
    build_binary(entries, args.output, args.max_phrase_len)


if __name__ == "__main__":
    main()
