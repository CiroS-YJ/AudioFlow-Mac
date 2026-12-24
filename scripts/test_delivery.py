"""Offline checks. No GitHub or installed application access."""
import copy
import tempfile
from pathlib import Path
from delivery import update, swap, Ledger


class Memory:
    def __init__(self):
        self.rows = {}
        self.version = 0

    def read(self):
        return self.version, copy.deepcopy(self.rows)

    def write(self, version, rows):
        assert version == self.version
        self.version += 1
        if self.version == 1:
            self.rows["6"] = {"source":"other"}
            return False
        self.rows = rows
        return True


def refused(operation):
    try:
        operation()
    except SystemExit:
        return
    raise AssertionError("Expected refusal")


refused(lambda: Ledger(None))
ledger = Memory()
assert update(ledger,5,"candidate") == "7"
assert update(ledger,5,"later") == "8"
assert update(ledger,5,"candidate",("7","digest")) == "7"
refused(lambda: update(ledger,5,"candidate",("7","different")))
refused(lambda: update(ledger,5,"other",("8","wrong")))
assert update(ledger,11,"newer") == "12"
with tempfile.TemporaryDirectory() as temp:
    a,b = Path(temp)/"current",Path(temp)/"staged"
    for path in (a,b):
        path.mkdir()
        (path/"marker").write_text(path.name)
    swap(a,b)
    assert (a/"marker").read_text() == "staged"
    swap(a,b)
    assert (a/"marker").read_text() == "current"
print("PASS: floor, conflict, seal, missing ledger, wrong source, atomic swap and rollback")
