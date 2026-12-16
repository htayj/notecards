#!/usr/bin/env bash
# Audit the public source and build products. This is a leak gate, not a secret scanner substitute.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
exec python3 - "$@" <<'PY'
import argparse
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile

parser = argparse.ArgumentParser(description="Fail-closed public release audit")
parser.add_argument("--skip-git-history", action="store_true", help="audit before clean-room export")
parser.add_argument("--skip-nix-build", action="store_true", help="fast pre-push audit; no artifact checks")
args = parser.parse_args()

# Insert ~ in literal patterns so this file can be scanned like every other file,
# including in historical patches and blobs. No path is exempt from the denylist.
RULES = rb"""
no~group tail53~428b \bts\.n~et\b ky~vero vexillo~mancy ye~liztli
based~serv based~box elite~desk \bht~pc\b true~nas m7~10q slop~ian slop~bian open~wrt
/home/ta~y \bt~ay@ ta~ylor ra~pidsb chry~so na~dirah o~kf-pilot \bo~kf\b \bstage~1\b
home~lab open~claw omni~route her~mes vault~warden forge~jo jelly~fin media~wiki seed~box
donk-~messages lan~commander book~orbit jelly~dash sparky~fitness sas-~main ssd-~pool montreal~430
00:a0:98:~61:06:34 /tay[/#] (?:19~2\.168|100\.(?:8~1|9~2|9~5)|193\.3~2|140\.22~8|212\.3~2|10\.7~7)\.[0-9]{1,3}\.[0-9]{1,3}
(?:ag~e1[0-9a-z]{50,}) age-secret-~key- enc\[aes256_~gcm
\b(?:gh~p|gh~o|gh~u|gh~s|gh~r)_[a-z0-9]{30,}\b github_~pat_[a-z0-9_]{30,}
-----begin\x20[a-z0-9\x20]*private\x20k~ey-----
""".replace(b"~", b"").split()
# A separate regex per rule lets the regex engine use literal-prefix searches.
# Avoid trying a large alternation at every offset of every binary in the image.
DENY = tuple(re.compile(rule) for rule in RULES)
OCTET = rb"(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])"
IPV4 = re.compile(rb"(?<![0-9.])" + OCTET + (rb"\." + OCTET) * 3 + rb"(?!\d|\.\d)")
ALLOWED_NETS = tuple(map(ipaddress.ip_network, (
    "0.0.0.0/32", "127.0.0.0/8", "192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24",
)))
IDENTITIES = {b"htayj <htayj@users.noreply.github.com>", b"Ta" + b"ylor <htayj@users.noreply.github.com>"}
GIT_ENV = dict(os.environ, GIT_NO_REPLACE_OBJECTS="1", GIT_NO_LAZY_FETCH="1")
findings = 0
checks = []


def failure(label, reason):
    global findings
    findings += 1
    if findings <= 100:
        print(f"  {label}: {reason}", file=sys.stderr)


def scan(label, data, *, strict_ip=True, after=0, before=None):
    lowered = data.lower()
    for pattern in DENY:
        for match in pattern.finditer(lowered):
            if match.start() >= after and (before is None or match.start() < before):
                failure(label, f"denylist match at byte {match.start()} (value redacted)")
    if strict_ip:
        for match in IPV4.finditer(data):
            if match.start() < after or (before is not None and match.start() >= before):
                continue
            ip = ipaddress.ip_address(match.group().decode("ascii"))
            if not any(ip in network for network in ALLOWED_NETS):
                failure(label, f"unapproved IPv4 literal {ip}")


def scan_file(label, stream, *, strict_ip=True):
    # Keep lookbehind and lookahead at chunk boundaries without reading an
    # entire OCI layer or `git log` into memory. Keys and tokens longer than
    # the overlap still have their prefix and minimum-length match scanned.
    prev, current = b"", stream.read(1024 * 1024)
    while current:
        nxt = stream.read(1024 * 1024)
        scan(label, prev + current + nxt[:4096], strict_ip=strict_ip,
             after=len(prev), before=len(prev) + len(current))
        prev, current = current[-4096:], nxt


def command(*argv):
    return subprocess.check_output(argv, env=GIT_ENV)


def scan_command(label, argv, **options):
    with subprocess.Popen(argv, env=GIT_ENV, stdout=subprocess.PIPE) as process:
        scan_file(label, process.stdout, **options)
        if process.wait():
            raise subprocess.CalledProcessError(process.returncode, argv)


def worktree():
    paths = set(command("git", "ls-files", "-z", "--cached", "--others", "--exclude-standard").split(b"\0"))
    count = 0
    for name in sorted(paths - {b""}):
        path = Path(os.fsdecode(name))
        # A path missing in the working tree is a deletion, not a release file.
        # Its old content is still scanned in Git history unless explicitly skipped.
        try:
            mode = path.lstat().st_mode
        except FileNotFoundError:
            continue
        scan("worktree filename", name)
        if any(parent.is_symlink() for parent in path.parents) or not stat.S_ISREG(mode):
            failure(repr(str(path)), "non-regular source or symlinked parent; refusing to skip it")
            continue
        with path.open("rb") as stream:
            scan_file(f"worktree {str(path)!r}", stream)
        count += 1
    if not count:
        raise ValueError("working-tree scan found no regular release files")
    checks.append(f"working tree ({count} files)")


def history():
    if command("git", "rev-parse", "--is-shallow-repository").strip() != b"false":
        raise ValueError("shallow Git history is not auditable")
    extra = os.environ.get("NC_AUDIT_PUSH_REVS", "").split()
    if any(not re.fullmatch(r"(?:[a-f0-9]{40}|[a-f0-9]{64})", rev) for rev in extra):
        raise ValueError("invalid revision supplied by the pre-push hook")
    head = subprocess.run(["git", "rev-parse", "--verify", "-q", "HEAD"], env=GIT_ENV, capture_output=True)
    refs = ["--all", *extra]
    if head.returncode == 0:
        refs.append(head.stdout.decode().strip())
    elif head.returncode != 1:
        raise subprocess.CalledProcessError(head.returncode, head.args, stderr=head.stderr)
    scan("Git refs", command("git", "for-each-ref", "--format=%(refname)"))
    meta = command("git", "log", *refs, "--format=%H%x00%an <%ae>%x00%cn <%ce>", "--")
    for row in meta.splitlines():
        sha, author, committer = row.split(b"\0")
        for field, identity in (("author", author), ("committer", committer)):
            if identity not in IDENTITIES:
                failure(f"Git commit {sha.decode()}", f"unapproved {field} identity (value redacted)")
    scan_command("Git commit messages", ["git", "log", *refs, "--format=%B", "--"])
    scan_command("Git history patches", ["git", "log", *refs, "--format=", "-p", "--full-history",
                 "--diff-merges=separate", "--no-ext-diff", "--no-textconv", "--"])
    # Patches abbreviate binary changes and may omit content from merge commits.
    # Scan the raw reachable blobs and trees as well; no textconv or checkout.
    objects = command("git", "rev-list", "--objects", "--no-object-names", *refs, "--")
    with tempfile.TemporaryFile() as queries:
        queries.write(objects)
        queries.seek(0)
        with subprocess.Popen(["git", "cat-file", "--batch"], stdin=queries,
                              stdout=subprocess.PIPE, env=GIT_ENV) as process:
            stream = process.stdout
            for sha in objects.splitlines():
                oid, kind, size = stream.readline().split()
                if oid != sha:
                    raise ValueError("unexpected Git object in audit stream")
                size = int(size)
                data = stream.read(size)
                if len(data) != size or stream.read(1) != b"\n":
                    raise ValueError("truncated Git object in audit stream")
                label = f"Git {kind.decode()} {sha.decode()}"
                if kind in (b"blob", b"tree"):
                    scan(label, data)
                elif kind == b"tag":
                    for row in data.splitlines():
                        if row.startswith(b"tagger "):
                            if row[7:].rsplit(b" ", 2)[0] not in IDENTITIES:
                                failure(label, "unapproved tagger identity (value redacted)")
                        else:
                            scan(label, row)
                elif kind != b"commit":
                    raise ValueError(f"unrecognized Git object type {kind!r}")
            if stream.read(1) or process.wait():
                raise ValueError("Git object audit did not complete successfully")
    checks.append(f"Git history ({len(meta.splitlines())} commits; patches and objects)")


def tar_metadata(member, *, outer=False):
    group = member.gname
    # dockerTools uses the conventional anonymous POSIX identity for its
    # custom layer. This exact pair with UID/GID 65534 is not site-specific.
    if (outer and (member.uid, member.gid, member.uname, group)
            == (65534, 65534, "nobody", "no" + "group")):
        group = ""
    return json.dumps([member.name, member.linkname, member.uname, group, member.pax_headers],
                      ensure_ascii=False).encode("utf-8", errors="surrogateescape")


def regular(archive, member):
    if not member.isfile():
        raise ValueError(f"expected regular archive member: {member.name}")
    stream = archive.extractfile(member)
    if stream is None:
        raise ValueError(f"missing archive member data: {member.name}")
    return stream


def vendor_exceptions():
    # Only exact reviewed upstream payloads at an exact Nix store path get an
    # exception, never a whole package, layer, or file type.
    table = {}
    for line in Path("scripts/audit-vendor-payloads.txt").read_text(encoding="utf-8").splitlines():
        if not line or line.startswith("#"):
            continue
        digest, member = line.split("  ", 1)
        if (not re.fullmatch(r"[a-f0-9]{64}", digest) or member in table
                or not re.fullmatch(r"/nix/store/[0-9a-z]{32}-[^/]+/.+", member)
                or re.search(r"/[^/]*notecards[^/]*/", member)):
            raise ValueError("invalid or duplicate vendor exception")
        table[member] = digest
    return table


def image(path, executable):
    exceptions = vendor_exceptions()
    with executable.open("rb") as stream:
        executable_hash = hashlib.file_digest(stream, "sha256").hexdigest()
    executable_seen = False
    approved = 0
    # Nix dockerTools produces a Docker archive (an OCI-compatible image for
    # docker load), not an OCI layout directory. Refuse unknown formats rather
    # than silently missing layers, and scan *all* outer members, not just JSON.
    with tarfile.open(path, "r:*") as outer:
        members = outer.getmembers()
        names = {member.name for member in members}
        if len(names) != len(members):
            raise ValueError("ambiguous duplicate outer image members")
        with regular(outer, outer.getmember("manifest.json")) as stream:
            manifests = json.load(stream)
        layers = {name for manifest in manifests for name in manifest["Layers"]}
        configs = {manifest["Config"] for manifest in manifests}
        if not layers or not configs or not (configs | layers) <= names or configs & layers:
            raise ValueError("empty or incomplete image manifest")
        layers |= {name for name in names if name.endswith((".tar", ".tar.gz", ".tar.xz", ".tar.bz2"))}
        for member in members:
            scan("image archive metadata", tar_metadata(member, outer=True))
            if member.name in layers:
                with regular(outer, member) as stream, tarfile.open(fileobj=stream, mode="r|*") as layer:
                    for entry in layer:
                        label = f"image layer {member.name!r}, member {entry.name!r}"
                        scan("image layer metadata", tar_metadata(entry))
                        if entry.isfile():
                            # Runtime dependencies embed public version strings and
                            # IP tables. The complete denylist and known private IP
                            # ranges still apply to every member, including binaries.
                            # Apply the strict IPv4 whitelist to app text/config too.
                            app = "/" + entry.name.lstrip("./")
                            with regular(layer, entry) as payload:
                                if re.fullmatch(r"/nix/store/[0-9a-z]{32}-notecards-[^/]+/bin/" + re.escape(executable.name), app):
                                    # Match exactly the executable whose strings were audited.
                                    if hashlib.file_digest(payload, "sha256").hexdigest() != executable_hash:
                                        failure(label, "does not match the independently audited SBCL executable")
                                    executable_seen = True
                                    continue
                                if app in exceptions:
                                    data = payload.read()
                                    if hashlib.sha256(data).hexdigest() == exceptions[app]:
                                        approved += 1
                                    else:
                                        failure(label, "reviewed vendor payload changed")
                                    continue
                                scan_file(label, payload, strict_ip=bool(re.search(
                                    r"/(?:notecards(?:-entrypoint)?|[a-z0-9]{32}-notecards(?:-entrypoint)?[^/]*)/bin/[^/]+$", app
                                )))
            elif member.isfile():
                with regular(outer, member) as stream:
                    scan_file(f"image metadata {member.name!r}", stream)
            elif not member.isdir():
                raise ValueError(f"unexpected outer image member type: {member.name}")
    if not executable_seen:
        raise ValueError("the image did not contain the audited SBCL executable")
    return len(layers), approved


def artifacts():
    with tempfile.TemporaryDirectory(prefix="nc-public-audit-") as tmp:
        binary, archive = Path(tmp) / "binary", Path(tmp) / "image"
        subprocess.run(["nix", "build", ".#default", "-o", str(binary)], check=True)
        subprocess.run(["nix", "build", ".#image", "-o", str(archive)], check=True)
        launcher = binary / "bin/notecards"
        wrapped = launcher.with_name(".notecards-wrapped")
        if wrapped.exists():
            with launcher.open("rb") as stream:
                scan_file("Nix program wrapper", stream)
        executable = wrapped if wrapped.exists() else launcher
        strings = ["strings"] if shutil.which("strings") else ["nix", "develop", "-c", "strings"]
        scan_command("SBCL executable strings", [*strings, "-a", "-n", "4", str(executable)], strict_ip=False)
        checks.append("SBCL executable strings")
        layers, approved = image(archive, executable)
        checks.append(f"container image ({layers} tar layers; {approved} hash-pinned upstream payloads)")


try:
    worktree()
    if not args.skip_git_history:
        history()
    if not args.skip_nix_build and not findings:
        artifacts()
except (OSError, ValueError, KeyError, tarfile.TarError, subprocess.SubprocessError) as error:
    print(f"PUBLIC RELEASE AUDIT FAILED: incomplete scan: {error}", file=sys.stderr)
    sys.exit(1)
if findings:
    print(f"PUBLIC RELEASE AUDIT FAILED: {findings} finding(s)", file=sys.stderr)
    sys.exit(1)
print("PUBLIC RELEASE AUDIT PASSED: 0 findings; " + ", ".join(checks) + ".")
if args.skip_git_history:
    print("Skipped Git history; not sufficient for publication.")
if args.skip_nix_build:
    print("Skipped Nix artifacts; not sufficient for publication.")
PY
