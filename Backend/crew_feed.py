"""Recent visible steps of a working member, shown on its card in the host turn.

The child's own checkpoint stays authoritative. A card only carries a bounded
copy, rebuilt from the child after a restart and dropped once it has replied.
"""

from __future__ import annotations

import time

import frames

LIMIT = 12
TEXT_LENGTH = 1600
LAST_TEXT_LENGTH = 6000
OUTPUT_LENGTH = 800
INTERVAL = 0.8
_FIELDS = ("updates", "updatedAt", "earlierUpdates")
_LOCATION = ("outputID", "commandTarget", "commandDirectory")


def _tail(text, length):
    """Keep the newest part of a message, starting on a line and outside a broken fence."""
    text = text.strip()
    if len(text) <= length:
        return text
    start = len(text) - length
    line = text.find("\n", start)
    if 0 <= line < len(text) - length // 2:
        start = line + 1
    fences = sum(row.lstrip().startswith("```") for row in text[:start].splitlines())
    return "…（前文已省略）\n\n" + ("```\n" if fences % 2 else "") + text[start:]


def _shown(block):
    return block["kind"] == "tool" or (block["kind"] == "text" and bool(block["body"].strip()))


def _item(block, last):
    if block["kind"] == "text":
        body = _tail(block["body"], LAST_TEXT_LENGTH if last else TEXT_LENGTH)
        return frames.block(block["id"], "text", body, state=block["state"])
    return frames.block(
        block["id"], "tool", block["body"], block["name"], block["state"],
        frames.clip(block["detail"], OUTPUT_LENGTH),
    ) | {k: block[k] for k in _LOCATION if k in block}


def attach(card, child):
    """Copy the latest steps onto the card. Returns whether anything visible changed."""
    recent, total, spoken = [], 0, False
    for block in reversed(child["blocks"]):
        if not _shown(block):
            continue
        total += 1
        if len(recent) < LIMIT:
            text = block["kind"] == "text"
            recent.append(_item(block, text and not spoken))
            spoken = spoken or text
    # A retry can retract a streamed answer, including the last visible step.
    if not recent:
        if not any(key in card for key in _FIELDS):
            return False
        clear(card)
        return True
    recent.reverse()
    earlier = total - len(recent)
    if card.get("updates") == recent and card.get("earlierUpdates") == earlier:
        return False
    card.update(updates=recent, updatedAt=time.time(), earlierUpdates=earlier)
    return True


def clear(card):
    for key in _FIELDS:
        card.pop(key, None)


def refresh(parent, jobs):
    """Coalesce every running member's output into at most one push. Caller holds stateLock."""
    changed = False
    for card in parent["blocks"]:
        child = jobs.get(card["id"]) if card["kind"] == "subagent" else None
        if child and card["state"] == "busy":
            changed |= attach(card, child)
    return changed
