"""Ordered, durable input for a single detached local worker."""

from pathlib import Path

from localrun import _gate, _id, _read, _stopped


class Inbox:
    def __init__(self, stage: Path):
        self.stage = stage
        self.work = stage / ".local"
        self.cursor = 0

    def drain(self, final=False) -> list[tuple[str, dict]]:
        """Read once in commit order. On final, seal only an empty inbox.

        The engine keeps the original files for deduplication after reconnect.
        The worker is never relaunched for a claimed job, so only it advances
        this cursor. Writers use the same lock during their atomic rename.
        """
        marker = self.work / "steer-open"
        if not marker.is_file():
            return []
        if not final and not next(self.work.glob(f"steer-{self.cursor}-*"), None):
            return []
        items = []
        with _gate(self.stage) as work:
            if not marker.is_file() or _stopped(work):
                return []
            while path := next(work.glob(f"steer-{self.cursor}-*"), None):
                items.append((_id(path.name.rsplit("-", 1)[1]), _read(path)))
                self.cursor += 1
            if final and not items:
                marker.unlink()
        return items
