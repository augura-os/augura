"""DNA family classifier — rules first, LLM (self-consistency N=3) fallback.

规则层是弱监督 labeling functions：analysis 关键词 → 钩子原型 → 家族，同时利用
CreativeDNA.keywords 与 core_mechanic 参与唯一命中判定。
- 当规则层命中**唯一**活跃家族，且满足“机制+钩子双命中”或“无竞争家族的唯一机制/
  核心特征词命中”时，返回 votes=3（自动归族级，受 dna_assign 类别闸保护）；
- 存在竞争家族或仅弱信号（单关键词/仅钩子）时返回 votes=2（建议级）或交 LLM N=3 仲裁；
- LLM 层用自洽性采样（app.services.llm_judge.vote_json），3/3 一致才给自动归族级置信，
  2/3 给建议，分裂则不判定（纯人工）。

词表运行时读取（规则层回流 L4）：settings 键 rule_keywords:mechanic /
rule_keywords:hook（JSON 数组，收件箱确认写入）优先，空则回落 ip_pack
常量——人工确认的新词下一轮判定即生效，绝不写回代码。
"""

from __future__ import annotations

import json
import logging
import re
import time
from dataclasses import dataclass

from sqlalchemy import select
from sqlalchemy.orm import Session

from app.models import Creative, CreativeDNA
from app.repositories.settings import SettingsRepository
from app.services import ip_pack
from app.services.clustering import cosine_similarity, mean_embeddings
from app.services.llm_judge import vote_json
from app.services.settings import AIConfig

logger = logging.getLogger(__name__)

# 归族 prompt 集中在 ip_pack（公私分离隔离点）
_FAMILY_SYSTEM = ip_pack.DNA_CLASSIFIER_SYSTEM

# 词表进程内缓存 TTL：确认 → 生效的延迟上限
_KEYWORD_CACHE_TTL = 60.0

# CreativeDNA.keywords 参与规则匹配的最小词长（过滤单字噪音）
_MIN_DNA_KEYWORD_LEN = 2
# 仅靠 DNA keywords（无机制词表命中）达到自动级所需的最低去重命中词数
_AUTO_DNA_KEYWORD_HITS = 2
# 向量质心兜底：每个活跃族至少有 2 条带向量成员，且 top1 余弦 ≥ 0.86、与 top2 拉开 ≥ 0.06 才给建议
_VECTOR_MIN_MEMBERS = 2
_VECTOR_CENTROID_MIN_SIM = 0.86
_VECTOR_CENTROID_MIN_MARGIN = 0.06


class _KeywordTables:
    """带过期时间戳的词表缓存。

    坑：模块级裸常量（import 时求值一次，如旧的 _MECHANIC_KEYWORDS =
    ip_pack.MECHANIC_KEYWORDS）让 settings 里确认的新词永远进不了运行
    时——进程不重启就不生效，规则层回流形同虚设。60s TTL 是"确认 →
    生效"可接受的延迟，过期后下一次判定重读 settings。
    """

    def __init__(self) -> None:
        self.expires_at = 0.0
        self.mechanic: list[tuple[str, str]] = []
        self.hook: list[tuple[str, str]] = []


_tables = _KeywordTables()


def _resolve_keywords(
    db: Session, target: str, fallback: list[tuple[str, str]]
) -> list[tuple[str, str]]:
    """settings 键 rule_keywords:{target}（JSON 数组）优先，空/非法回落 ip_pack。

    settings 词的匹配 pattern 就是转义后的词本身（ip_pack 真版的 pattern
    可含同义写法正则，学习到的词没有这层人工知识，逐字匹配）。
    """
    raw = SettingsRepository(db).get(f"rule_keywords:{target}")
    if raw:
        try:
            words = json.loads(raw)
        except (TypeError, ValueError):
            words = None
        if isinstance(words, list):
            resolved = [
                (word.strip(), re.escape(word.strip().lower()))
                for word in words
                if isinstance(word, str) and word.strip()
            ]
            if resolved:
                return resolved
    return fallback


def _keyword_tables(db: Session) -> tuple[list[tuple[str, str]], list[tuple[str, str]]]:
    """(机制词表, 钩子词表)：60s 内命中进程缓存，过期重读 settings。"""
    now = time.monotonic()
    if now >= _tables.expires_at:
        _tables.mechanic = _resolve_keywords(db, "mechanic", ip_pack.MECHANIC_KEYWORDS)
        _tables.hook = _resolve_keywords(db, "hook", ip_pack.HOOK_PROTOTYPE_KEYWORDS)
        _tables.expires_at = now + _KEYWORD_CACHE_TTL
    return _tables.mechanic, _tables.hook


@dataclass
class DnaSuggestion:
    dna: CreativeDNA
    votes: int  # 3 = 自动级（3/3 一致或无竞争唯一强规则命中），2 = 建议级（2/3）
    reason: str


def _dna_keyword_hits(dna: CreativeDNA, text: str) -> list[str]:
    """返回命中文本的 DNA 自身识别特征词（CreativeDNA.keywords，去重保序）。"""
    hits: list[str] = []
    seen: set[str] = set()
    for raw in dna.keywords or []:
        if not isinstance(raw, str):
            continue
        word = raw.strip()
        lower = word.lower()
        if len(lower) < _MIN_DNA_KEYWORD_LEN or lower in seen:
            continue
        if lower in text:
            seen.add(lower)
            hits.append(word)
    return hits


def _dna_mechanic_direct_hit(dna: CreativeDNA, text: str) -> str | None:
    """DNA 自身 core_mechanic 直接完整出现在文本中（长度 ≥ 2 防止过宽匹配）。"""
    mech = (dna.core_mechanic or "").strip()
    if len(mech) >= _MIN_DNA_KEYWORD_LEN and mech.lower() in text:
        return mech
    return None


def _rule_suggest(hook_text: str, gameplay_text: str, db: Session) -> DnaSuggestion | None:
    """规则层归族：全量扫描活跃家族，唯一无竞争强命中才升 votes=3 自动归族。

    优先级：
    1. 词表机制命中（mechanic_keywords ∩ dna.core_mechanic）：
       - 仅命中 1 个家族且钩子不指向其他家族 → votes=3（双命中或唯一机制直通）
       - 仅命中 1 个家族但钩子指向其他竞争家族 → votes=2（降为建议级）
       - 命中多个家族 → 若仅 1 个同时钩子命中则给 votes=2，否则返回 None 交 LLM 仲裁
    2. 家族自带特征命中（CreativeDNA.core_mechanic / CreativeDNA.keywords，开源默认
       ip_pack 词表为空时的主规则通道）：
       - 仅命中 1 个家族，且直接命中 core_mechanic 或命中 ≥2 个不同 keywords，
         同时无其他家族命中 hook/keywords → votes=3
       - 仅命中 1 个家族且只命中 1 个 keyword → votes=2
       - 多家族同时命中 → 返回 None 交 LLM 仲裁
    3. 钩子单独命中 → 若唯一家族命中返回 votes=2，多家族交 LLM。
    """
    text = f"{hook_text} {gameplay_text}".lower()
    dnas = list(db.scalars(select(CreativeDNA).where(CreativeDNA.status == "active")).all())
    if not dnas:
        return None
    mechanic_keywords, hook_keywords = _keyword_tables(db)

    mech_hits = [m for m, pattern in mechanic_keywords if re.search(pattern, text)]
    hook_hits = [h for h, pattern in hook_keywords if re.search(pattern, text)]

    hook_matched_ids = {
        dna.id
        for dna in dnas
        if any(h in dna.hook_prototype for h in hook_hits)
    }

    # --- 通道 1：词表机制命中（扫描全部 active DNA，避免首个命中即返回漏掉竞争）---
    mech_matched: list[tuple[CreativeDNA, list[str]]] = []
    for dna in dnas:
        matched_terms = [m for m in mech_hits if m in dna.core_mechanic]
        if matched_terms:
            mech_matched.append((dna, matched_terms))

    if len(mech_matched) == 1:
        dna, terms = mech_matched[0]
        competing_hook = any(other_id != dna.id for other_id in hook_matched_ids)
        agreeing_hook = next(
            (h for h in hook_hits if h in dna.hook_prototype), None
        )
        if agreeing_hook and not competing_hook:
            return DnaSuggestion(
                dna=dna,
                votes=3,
                reason=f"机制+钩子唯一命中：{terms[0]}；钩子：{agreeing_hook}",
            )
        if not competing_hook:
            return DnaSuggestion(
                dna=dna,
                votes=3,
                reason=f"机制唯一命中：{terms[0]}",
            )
        return DnaSuggestion(
            dna=dna,
            votes=2,
            reason=f"机制命中：{terms[0]}（存在其他家族钩子竞争，需人工确认）",
        )
    if len(mech_matched) > 1:
        # 多家族机制竞争：仅当钩子恰好消歧出唯一赢家时给建议级，否则交给 LLM
        disambiguated = [
            (dna, terms)
            for dna, terms in mech_matched
            if dna.id in hook_matched_ids
        ]
        if len(disambiguated) == 1:
            dna, terms = disambiguated[0]
            agreeing_hook = next(
                (h for h in hook_hits if h in dna.hook_prototype), ""
            )
            return DnaSuggestion(
                dna=dna,
                votes=2,
                reason=f"机制命中：{terms[0]}；钩子辅助消歧：{agreeing_hook}",
            )
        return None

    # --- 通道 2：CreativeDNA 自带 core_mechanic / keywords 匹配 ---
    direct_matches: list[tuple[CreativeDNA, str | None, list[str]]] = []
    for dna in dnas:
        direct_mech = _dna_mechanic_direct_hit(dna, text)
        kw_hits = _dna_keyword_hits(dna, text)
        if direct_mech is not None or kw_hits:
            direct_matches.append((dna, direct_mech, kw_hits))

    if len(direct_matches) == 1:
        dna, direct_mech, kw_hits = direct_matches[0]
        competing_hook = any(other_id != dna.id for other_id in hook_matched_ids)
        if not competing_hook and (
            direct_mech is not None or len(kw_hits) >= _AUTO_DNA_KEYWORD_HITS
        ):
            parts: list[str] = []
            if direct_mech is not None:
                parts.append(f"核心机制「{direct_mech}」")
            if kw_hits:
                parts.append(f"特征词「{'、'.join(kw_hits[:3])}」")
            return DnaSuggestion(
                dna=dna,
                votes=3,
                reason=f"家族规则唯一命中：{' + '.join(parts)}",
            )
        evidence_terms = ([direct_mech] if direct_mech else []) + kw_hits
        return DnaSuggestion(
            dna=dna,
            votes=2,
            reason=f"家族特征词命中：{'、'.join(evidence_terms[:3])}",
        )
    if len(direct_matches) > 1:
        return None

    # --- 通道 3：仅钩子词表命中（建议级）---
    if not hook_hits:
        return None
    hook_dnas = [dna for dna in dnas if dna.id in hook_matched_ids]
    if len(hook_dnas) == 1:
        dna = hook_dnas[0]
        hit = next(h for h in hook_hits if h in dna.hook_prototype)
        return DnaSuggestion(
            dna=dna, votes=2, reason=f"钩子命中（机制未命中）：{hit}"
        )
    return None


def _vector_suggest(creative: Creative, db: Session) -> DnaSuggestion | None:
    """向量家族质心近邻兜底（仅给 votes=2 建议级，不自动直通）：需家族有足够样本且明确领先。"""
    vec = creative.representative_embedding
    if not vec:
        return None
    dnas = {
        d.id: d
        for d in db.scalars(
            select(CreativeDNA).where(CreativeDNA.status == "active")
        ).all()
    }
    if not dnas:
        return None
    members_by_dna: dict[str, list[list[float]]] = {}
    rows = db.execute(
        select(Creative.dna_id, Creative.representative_embedding).where(
            Creative.dna_id.in_(dnas),
            Creative.lifecycle_state != "archived",
            Creative.id != creative.id,
        )
    ).all()
    for dna_id, member_vec in rows:
        if dna_id and member_vec:
            members_by_dna.setdefault(dna_id, []).append(member_vec)

    scored: list[tuple[float, CreativeDNA]] = []
    for dna_id, member_vecs in members_by_dna.items():
        if len(member_vecs) < _VECTOR_MIN_MEMBERS:
            continue
        centroid = mean_embeddings(member_vecs)
        if not centroid or len(centroid) != len(vec):
            continue
        scored.append((cosine_similarity(vec, centroid), dnas[dna_id]))
    if not scored:
        return None
    scored.sort(key=lambda item: item[0], reverse=True)
    best_sim, best_dna = scored[0]
    if best_sim < _VECTOR_CENTROID_MIN_SIM:
        return None
    if len(scored) > 1 and (best_sim - scored[1][0]) < _VECTOR_CENTROID_MIN_MARGIN:
        return None
    return DnaSuggestion(
        dna=best_dna,
        votes=2,
        reason=f"向量家族质心近邻（余弦 {best_sim:.2f}）",
    )


def suggest_dna(
    creative: Creative,
    hook_text: str,
    gameplay_text: str,
    db: Session,
    config: AIConfig | None = None,
) -> DnaSuggestion | None:
    """Rule layer first; LLM self-consistency fallback; vector centroid fallback."""
    ruled = _rule_suggest(hook_text, gameplay_text, db)
    if ruled is not None:
        return ruled
    if config is not None and config.api_key:
        dnas = list(db.scalars(select(CreativeDNA).where(CreativeDNA.status == "active")).all())
        catalog = "\n".join(
            f"- {d.code} {d.name}：钩子 {d.hook_prototype} / "
            f"机制 {d.core_mechanic} / 叙事 {d.narrative_structure}"
            for d in dnas
        )
        user = (
            f"候选家族：\n{catalog}\n\n"
            f"Creative 名称：{creative.name}\n钩子：{hook_text}\n玩法：{gameplay_text}"
        )
        winner, count, reasons = vote_json(
            config, system=_FAMILY_SYSTEM, user=user, key="dna_code", n=3
        )
        if winner is not None and count >= 2:
            dna = next((d for d in dnas if d.code == winner), None)
            if dna is not None:
                reason = reasons[0] if reasons else "LLM 自洽性投票"
                return DnaSuggestion(dna=dna, votes=count, reason=f"{reason}（{count}/3 票）")
    return _vector_suggest(creative, db)
