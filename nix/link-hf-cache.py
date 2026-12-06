#!/usr/bin/env python3
"""Link the Qwen4-35B-A3B Unsloth files that are already in the Hugging Face cache into
Strata's own model folder, so `strata launch` finds them and downloads nothing.

Strata never writes inside the Hugging Face cache (a file added beside a snapshot's links
confuses the hub library), and it wants the PLE table under the local name of its table
(qwen4_family.GGUF_PLE_SHARDS), not under the quant's own shard 2 name.  Symlinks give it
both: the bytes stay in the cache, the names are Strata's.

    strata-cache-link --quant UD-IQ3_XXS                      # data folder: $STRATA_DATA_DIR or ~/Strata-data
    strata-cache-link --quant UD-IQ4_XS --data-dir /mnt/models
    strata-cache-link --quant UD-IQ3_XXS --copy               # hard links instead of symlinks

The file names, sizes and SHA-256 are qwen4_family's own tables (the same ones setup checks
after a download), so a linked file is verified exactly as a downloaded one is.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import sys
from pathlib import Path

from strata_control import qwen4_family


def hub_roots(environ=None) -> list[Path]:
    environ = os.environ if environ is None else environ
    out = []
    for name in ("HF_HUB_CACHE", "HUGGINGFACE_HUB_CACHE"):
        if environ.get(name):
            out.append(Path(environ[name]).expanduser())
    if environ.get("HF_HOME"):
        out.append(Path(environ["HF_HOME"]).expanduser() / "hub")
    out.append(Path("~/.cache/huggingface/hub").expanduser())
    return out


def candidates(repo: str, roots: list[Path]):
    """Every file of the repo's snapshots, links followed (newest snapshot first)."""
    for root in roots:
        folder = Path(root) / ("models--" + repo.replace("/", "--"))
        snaps = folder / "snapshots"
        if not snaps.is_dir():
            continue
        for snap in sorted(
            snaps.iterdir(), key=lambda p: p.stat().st_mtime, reverse=True
        ):
            for path in sorted(snap.rglob("*.gguf")):
                if path.is_file():
                    yield path


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 24), b""):
            h.update(block)
    return h.hexdigest()


def blob_digest(path: Path) -> str | None:
    """The cache's own name for a file's bytes: the hub stores LFS files as blobs/<sha256>, so a
    symlink's target basename is the published SHA-256 (no read of tens of GB)."""
    try:
        target = Path(os.path.realpath(path))
    except OSError:
        return None
    name = target.name
    return (
        name
        if len(name) == 64 and all(c in "0123456789abcdef" for c in name.lower())
        else None
    )


def find(
    files: list[Path], name: str, size: int | None, digest: str | None
) -> Path | None:
    """The cache file that holds `name` or, when the name differs per quant (shard 2 is published
    once and shared), the one whose bytes are the published ones."""
    exact = [f for f in files if f.name == name]
    if exact:
        return exact[0]
    if digest:
        same = [f for f in files if (blob_digest(f) or "").lower() == digest.lower()]
        if same:
            return same[0]
    if size:
        same = [f for f in files if f.stat().st_size == size]
        if same:
            return same[0]
    return None


def link(target: Path, source: Path, *, hard: bool) -> None:
    if target.is_symlink() or target.exists():
        if target.is_symlink() and Path(os.readlink(target)) == source:
            return
        target.unlink()
    if hard:
        os.link(source, target)
    else:
        target.symlink_to(source)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    ap.add_argument(
        "--quant",
        default=qwen4_family.GGUF_BUILD,
        metavar="NAME",
        help=", ".join(qwen4_family.GGUF_BUILDS)
        + f" (default: {qwen4_family.GGUF_BUILD})",
    )
    ap.add_argument(
        "--data-dir",
        metavar="DIR",
        help="Strata's data folder (default: $STRATA_DATA_DIR, else ~/Strata-data)",
    )
    ap.add_argument(
        "--copy",
        action="store_true",
        help="hard-link the files instead of symlinking them",
    )
    ap.add_argument(
        "--verify",
        action="store_true",
        help="also hash every file (slow: reads tens of GB)",
    )
    a = ap.parse_args(argv)

    by_short = {b.lower().replace("-", ""): b for b in qwen4_family.GGUF_BUILDS}
    quant = (
        a.quant
        if a.quant in qwen4_family.GGUF_QUANTS
        else by_short.get(a.quant.lower().replace("-", ""))
    )
    if quant is None:
        print(
            f"'{a.quant}' is not a quant Strata offers. Choose one of: {', '.join(qwen4_family.GGUF_BUILDS)}.",
            file=sys.stderr,
        )
        return 2

    if a.data_dir:
        data = Path(a.data_dir).expanduser()
    else:
        data = Path(
            os.environ.get("STRATA_DATA_DIR") or (Path.home() / "Strata-data")
        ).expanduser()
    folder = data / "models" / qwen4_family.FAMILY
    folder.mkdir(parents=True, exist_ok=True)

    files = list(candidates(qwen4_family.GGUF_REPO, hub_roots()))
    if not files:
        print(
            f"Nothing from {qwen4_family.GGUF_REPO} is in the Hugging Face cache "
            f"({', '.join(str(p) for p in hub_roots())}); download it once with huggingface-cli.",
            file=sys.stderr,
        )
        return 1

    wanted = {
        qwen4_family.gguf_files(quant)["shard1"][0]: qwen4_family.gguf_files(quant)[
            "shard1"
        ],
        qwen4_family.gguf_files(quant)["shard2"][0]: qwen4_family.gguf_files(quant)[
            "shard2"
        ],
    }
    wanted[qwen4_family.GGUF_FILES["mmproj"][0]] = qwen4_family.GGUF_FILES["mmproj"]

    missing: list[str] = []
    optional: list[str] = []
    linked: list[str] = []
    for local, (remote_name, size, digest) in wanted.items():
        source = find(files, remote_name, size, digest)
        where = optional if local == qwen4_family.GGUF_FILES["mmproj"][0] else missing
        if source is None:
            where.append(f"{remote_name} ({size / 1e9:.1f} GB)")
            continue
        if size and source.stat().st_size != size:
            where.append(
                f"{remote_name} (the cache copy is {source.stat().st_size} B, Strata expects {size} B)"
            )
            continue
        if a.verify and digest and sha256(source) != digest:
            where.append(
                f"{remote_name} (the cache copy's SHA-256 is not the published one)"
            )
            continue
        target = folder / local
        link(target, source, hard=a.copy)
        linked.append(
            f"{target}" + ("" if target.name == source.name else f"  (as {local})")
        )

    for line in linked:
        print(f"linked {line}")
    print(f"\n{quant} in {folder}")
    if optional:
        print(
            "not in the cache (pictures only; `--vision off` skips it):",
            file=sys.stderr,
        )
        for line in optional:
            print(f"  {line}", file=sys.stderr)
    if missing:
        print("not in the cache:", file=sys.stderr)
        for line in missing:
            print(f"  {line}", file=sys.stderr)
        print(
            "`strata launch --family qwen4-35b-a3b --model "
            + quant.lower()
            + "` downloads those files itself.",
            file=sys.stderr,
        )
        return 1
    print(
        f"The model files are here: `strata launch --family qwen4-35b-a3b --model {quant.lower()}"
        + f" --data-dir {data}` has nothing to download for them."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
