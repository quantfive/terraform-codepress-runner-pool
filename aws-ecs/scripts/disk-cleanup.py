#!/usr/bin/python3 -I
"""Frees disk space on a CodePress agent server when its data volume fills up.

codepress-disk-cleanup.timer runs one pass every five minutes. From 80 % full a
pass removes unused Docker images, then package caches and Git clones, least
recently used first, until the disk is under 65 %. All of it can be downloaded
again. Chat folders and Git checkouts are never removed: they can hold the only
copy of someone's work.

Sessions write these folders and this script is root. So it opens every folder
below the data volume by descriptor without following a link, and keeps whatever
it cannot check (`Keep`). A folder is renamed into a folder only root can enter
before it is deleted, so no session ever sees half of one.
"""

import calendar
import collections
import errno
import fcntl
import json
import logging
import logging.handlers
import os
import re
import stat
import subprocess
import sys
import time
import urllib.request

ROOT = "/var/lib/codepress"
LOG = "/var/log/codepress-disk-cleanup.log"
START_PERCENT, STOP_PERCENT, ALARM_PERCENT = 80, 65, 90
IMAGE_AGE = 10 * 60
IDLE = 6 * 3600
SCAN_SECONDS = 60
PASS_SECONDS = 20 * 60
MAX_DEPTH = 150
MAX_READ = 16 * 1024 * 1024
GIB = 1024**3

DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
FILE = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY
# The ECS agent's own images: amazon/amazon-ecs-agent, amazon/amazon-ecs-pause, ...
ECS_IMAGE = re.compile(r"(^|/)(amazon-)?ecs-")
CHECKOUT = re.compile(r"gitdir: \S.*/repos/([^/\n]+)/\.git/worktrees/[^/\n]+/?\s*")
# What the runner and an agent's own installs keep beside the clones.
ORG_CACHES = (".pnpm-store", ".uv-cache", ".npm-cacache", ".npm-cache", ".node-modules-templates")
RUN_FROM = (".yarn-cache", ".bun-cache")  # A checkout can run its packages from here.
SHA = re.compile(r"[0-9a-f]{40,64}")


class Keep(Exception):
    """Why something stays."""


class Nothing(Exception):
    """There is nothing here to remove, and nothing to say about it."""


Item = collections.namedtuple("Item", "used label remove")


def docker(*args, timeout=60):
    return subprocess.run(
        ("docker",) + args, check=True, timeout=timeout, stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
    ).stdout  # fmt: skip


def ecs_tasks():
    """The ECS agent's own list of this server's tasks."""
    with urllib.request.urlopen("http://127.0.0.1:51678/v1/tasks", timeout=5) as answer:
        return json.load(answer)["Tasks"] or []


def disk_usage(root):
    """(bytes used, percent used), counted as df does."""
    disk = os.statvfs(root)
    used = (disk.f_blocks - disk.f_bfree) * disk.f_frsize
    return used, 100 * used / max(used + disk.f_bavail * disk.f_frsize, 1)


def epoch(text):
    """A Docker time as seconds; 0 when Docker has none."""
    found = re.match(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.\d+)?(Z|[+-]\d\d:\d\d)$", text or "")
    if not found:
        return 0
    seconds = calendar.timegm(time.strptime(found[1], "%Y-%m-%dT%H:%M:%S"))
    if found[2] != "Z":
        hours, minutes = found[2][1:].split(":")
        offset = int(hours) * 3600 + int(minutes) * 60
        seconds += offset if found[2][0] == "-" else -offset
    return max(seconds, 0)


def read(name, folder):
    """A regular file's text, never through a link and never waiting on a FIFO."""
    fd = os.open(name, FILE, dir_fd=folder)
    with os.fdopen(fd, "rb") as file:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_size > MAX_READ:
            raise Keep("%s is not a file this can read" % name)
        return file.read(MAX_READ).decode("utf-8", "surrogateescape")  # As os.listdir names files.


def plain(text):
    """Text for one log line, whatever a session named its folders."""
    return re.sub(r"[^ -~]", lambda found: ascii(found[0])[1:-1], text)


def names(folder):
    return sorted(os.listdir(folder))


class Folders:
    """Opened folders, closed together."""

    def __init__(self):
        self.fds = []

    def __enter__(self):
        return self

    def __exit__(self, *_):
        for fd in self.fds:
            os.close(fd)

    def open(self, name, parent=None, flags=DIR):
        fd = os.open(name, flags, dir_fd=parent)
        self.fds.append(fd)
        return fd

    def lock(self, name, parent):
        """Hold the runner's own lock (flock) until this closes. Never makes or removes one."""
        try:
            fd = self.open(name, parent, FILE)
        except OSError:
            raise Keep("its lock cannot be opened")
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise Keep("its lock is not a file")
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            raise Keep("a session holds its lock")
        if not os.path.samestat(os.fstat(fd), os.stat(name, dir_fd=parent, follow_symlinks=False)):
            raise Keep("its lock was replaced")


class Pass:
    def __init__(self, root=ROOT, proc="/proc", log=None, docker=docker, tasks=ecs_tasks,
                 usage=disk_usage, clock=time.time, settle=1.0):  # fmt: skip
        self.root, self.proc, self.log = root, proc, log or logging.getLogger("cleanup")
        self.docker, self.tasks, self.clock, self.settle = docker, tasks, clock, settle
        self.usage = lambda: usage(root)
        self.state = os.path.join(root, ".disk-cleanup")
        self.trash = os.path.join(self.state, "trash")
        self.freed, self.kept = [], []
        self.ends = time.monotonic() + PASS_SECONDS

    # --- One pass ----------------------------------------------------------------

    def run(self):
        os.makedirs(self.trash, mode=0o700, exist_ok=True)
        self.device = os.stat(self.root).st_dev
        if os.listdir(self.trash):
            try:
                self.empty_trash()
                self.log.info("finished a delete that an earlier pass had started")
            except subprocess.SubprocessError as error:
                self.keep("what an earlier pass left in its trash", error)
        try:
            images = self.unused_images()
        except Exception as error:  # Docker is restarting, or answers something new.
            images = []
            self.kept.append("Docker images (Docker did not answer: %s)" % type(error).__name__)
        before, percent = self.usage()
        if percent < START_PERCENT:
            return
        for item in sorted(images, key=lambda item: item.used):
            self.take(item)
        if not self.done():
            for item in sorted(self.folders(), key=lambda item: item.used):
                self.take(item)
        after, now = self.settled()
        if self.freed:
            self.log.info("freed %.1f GiB, disk %.0f%% -> %.0f%%: %s",
                          max(before - after, 0) / GIB, percent, now, "; ".join(self.freed))  # fmt: skip
        if now >= STOP_PERCENT:
            more = ["and %d more" % (len(self.kept) - 20)] if len(self.kept) > 20 else []
            self.log.info("%sdisk still %.0f%% full%s. Never removed: Git checkouts %s, chat folders %s. Kept: %s",
                          "" if self.freed else "nothing to free, ", now,
                          " (over %d%%)" % ALARM_PERCENT if now > ALARM_PERCENT else "",
                          self.size("git-cache/orgs", "worktrees"), self.size("workspaces"),
                          "; ".join(self.kept[:20] + more) or "nothing else")  # fmt: skip

    def done(self):
        return self.usage()[1] < STOP_PERCENT or time.monotonic() > self.ends

    def take(self, item):
        if self.done():
            return
        before = self.usage()[0]
        try:
            item.remove()
            self.empty_trash()  # Its lock is free again: an install never waits for a delete.
        except Exception as error:
            self.keep(item.label, error)
            return
        self.freed.append("%s %.1f GiB" % (plain(item.label), max(before - self.settled()[0], 0) / GIB))

    def keep(self, label, error):
        why = str(error) if isinstance(error, Keep) else "could not check it: %r" % error
        self.kept.append(plain("%s (%s)" % (label, why)))

    def settled(self):
        """The usage once it stands still: XFS gives space back a little after a delete."""
        last = self.usage()
        for _ in range(30):
            time.sleep(self.settle)
            now = self.usage()
            if now[0] >= last[0]:
                return now
            last = now
        return last

    def size(self, folder, below=None):
        paths = [os.path.join(self.root, folder)]
        try:
            if below:
                orgs = os.listdir(paths[0]) if os.path.isdir(paths[0]) else []
                paths = [os.path.join(paths[0], org, below) for org in orgs]
            paths = [path for path in paths if os.path.lexists(path)]
            if not paths:
                return "0.0 GiB"
            out = subprocess.run(["du", "-skx", "--"] + paths, timeout=SCAN_SECONDS, check=True,
                                 stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout  # fmt: skip
            return "%.1f GiB" % (sum(int(line.split()[0]) for line in out.splitlines()) * 1024 / GIB)
        except (OSError, ValueError, subprocess.SubprocessError):
            return "(not measured)"

    # --- Docker images -----------------------------------------------------------

    def unused_images(self):
        ids = sorted(set(self.docker("image", "ls", "-q", "--no-trunc").split()))
        images = json.loads(self.docker("image", "inspect", *ids)) if ids else []
        arrived = self.arrivals(images)
        ids = self.docker("ps", "-aq", "--no-trunc").split()
        containers = json.loads(self.docker("inspect", "--type", "container", *ids)) if ids else []
        used = {container["Image"] for container in containers}
        items = []
        for image in images:
            tags = (image.get("RepoTags") or []) + (image.get("RepoDigests") or [])
            if image["Id"] in used or any(ECS_IMAGE.search(tag) for tag in tags):
                continue
            if not image.get("RepoDigests"):
                continue  # Loaded from a file, as the ECS agent's helpers are: no registry to pull it from.
            when, label = arrived[image["Id"]], "image %s" % image["Id"][7:19]
            if when > self.clock() - IMAGE_AGE:
                self.kept.append("%s (arrived less than 10 minutes ago)" % label)
                continue
            items.append(Item(when, label, lambda image=image, tags=tags: self.remove_image(image, tags)))
        return items

    def arrivals(self, images):
        """When each image arrived on this server. `Created` is when it was built.

        Docker keeps no arrival time for an image pulled by digest, so every pass
        notes the images it has not seen before. The file Docker writes for a new
        image also shows one that was removed and pulled again between two passes.
        """
        record = os.path.join(self.state, "images.json")
        try:
            with open(record) as file:
                seen = {key: float(value) for key, value in json.load(file).items()}
        except (OSError, ValueError, AttributeError, TypeError):
            seen = {}
        seen = {image["Id"]: seen.get(image["Id"], self.clock()) for image in images}
        try:
            with open(record + ".new", "w") as file:
                json.dump(seen, file)
            os.replace(record + ".new", record)
        except OSError as error:  # A full disk must not stop the pass that empties it.
            self.keep("the list of images could not be saved", error)
        for image in images:
            written = os.path.join(self.root, "docker/image/overlay2/imagedb/content/sha256", image["Id"][7:])
            seen[image["Id"]] = max(
                seen[image["Id"]],
                epoch((image.get("Metadata") or {}).get("LastTagTime")),
                os.stat(written).st_mtime if os.path.exists(written) else 0,
            )
        return seen

    def remove_image(self, image, tags):
        # Without --force, Docker refuses an image that any container uses.
        for tag in tags:
            if image["Id"] not in self.docker("image", "ls", "-q", "--no-trunc").split():
                return
            left = json.loads(self.docker("image", "inspect", image["Id"]))[0]
            if tag not in (left.get("RepoTags") or []) + (left.get("RepoDigests") or []):
                continue  # An image's digest goes with its last tag.
            # A task can be about to make its container from an image that is already here.
            if any(task.get("KnownStatus") not in ("RUNNING", "STOPPED") for task in self.tasks()):
                raise Keep("a task is starting")
            self.docker("image", "rm", tag, timeout=300)

    # --- Package caches and Git clones ---------------------------------------------

    def folders(self):
        """Every cache and clone not used for six hours."""
        found = []

        def add(label, check, *args):
            try:
                if time.monotonic() > self.ends:
                    raise Keep("no time left in this pass")
                found.append(Item(check(*args, False), label, lambda: check(*args, True)))
            except Nothing:
                pass
            except Exception as error:
                self.keep(label, error)

        with Folders() as opened:
            root = opened.open(self.root)
            try:
                cache = opened.open("cache", root)
                for name in names(cache):
                    add("cache/%s" % name, self.plain_cache, None, name)
            except FileNotFoundError:
                pass
            try:
                orgs = opened.open("orgs", opened.open("git-cache", root))
            except FileNotFoundError:
                return found
            for org in names(orgs):
                if org.startswith("."):  # .code-work-<org>: one chat's own files.
                    continue
                add("package cache of %s" % org, self.package_cache, org)
                for name in ORG_CACHES + RUN_FROM:
                    add("%s of %s" % (name, org), self.plain_cache, org, name)
                try:
                    repos = names(opened.open("repos", opened.open(org, orgs)))
                except FileNotFoundError:
                    continue
                except OSError as error:
                    self.keep("Git clones of %s" % org, error)
                    continue
                for name in repos:
                    add("Git clone %s of %s" % (name, org), self.clone, org, name)
        return found

    def org(self, opened, org):
        return opened.open(org, opened.open("orgs", opened.open("git-cache", opened.open(self.root))))

    def package_cache(self, org, remove):
        """The organization's shared cache. Every install holds its lock."""
        with Folders() as opened:
            folder = self.org(opened, org)
            if ".package-cache" not in os.listdir(folder):
                raise Nothing()
            cache = opened.open(".package-cache", folder)
            locks = opened.open(".locks", cache)
            opened.lock("cache.lock", locks)
            used = self.idle(os.stat("last-used", dir_fd=locks, follow_symlinks=False).st_mtime)
            linked = self.has_checkouts(opened, folder) or self.sessions()
            # uv-python stays: virtual environments run the Python in it.
            parts = ["uv-cache", "npm-cache", "pnpm-store"] + ([] if linked else ["pnpm-cache"])
            return self.clear(opened, cache, parts, linked, used, remove,
                              ["/.package-cache/%s", "/mnt/package-cache/%s"])  # fmt: skip

    def plain_cache(self, org, name, remove):
        """A cache without a lock: a limited start's, or the one an agent's own installs fill."""
        self.refuse_sessions()
        with Folders() as opened:
            if org:
                folder = self.org(opened, org)
                linked = self.has_checkouts(opened, folder)
                if name in RUN_FROM and linked and name in os.listdir(folder):
                    raise Keep("a checkout could run packages from it")
            else:
                folder = opened.open("cache", opened.open(self.root))
                linked = True  # Its checkouts are inside the containers.
            return self.clear(opened, folder, [name], linked, 0, remove,
                              ["/%s"] if org else ["/cache/%s"], self.refuse_sessions)  # fmt: skip

    def clear(self, opened, folder, parts, linked, used, remove, mounted, check=lambda: None):
        """Empty the parts of a cache; a pnpm store that checkouts link to keeps its `links`."""
        targets, opens = [], []
        for part in parts:
            try:
                fd = opened.open(part, folder)
            except FileNotFoundError:
                continue
            opens += [re.escape(where % part) for where in mounted]
            if not (part.endswith("pnpm-store") and linked):
                used = max(used, self.idle(self.newest(fd)))
                if os.listdir(fd):
                    targets.append((folder, part))
                continue
            # <store>/<version>/links holds the packages that a checkout's node_modules
            # links to. The rest only saves the next install a download.
            for version in names(fd):
                try:
                    inner = opened.open(version, fd)
                except NotADirectoryError:
                    used = max(used, self.idle(self.newest(fd, version)))
                    targets.append((fd, version))
                    continue
                if "links" not in os.listdir(inner):
                    used = max(used, self.idle(self.newest(inner)))
                    targets.append((fd, version))
                    continue
                for name in names(inner):  # index before files
                    if name != "links":
                        used = max(used, self.idle(self.newest(inner, name)))
                        targets.insert(0, (inner, name))
        if not targets:
            raise Nothing()
        if remove:
            kept = r"(?!/[^/]+/links(/|$))" if linked else ""
            self.refuse_open("(%s)%s(/|$)" % ("|".join(opens), kept))
            check()
            for parent, name in targets:
                self.move_out(parent, name, again=parent == folder)
        return used

    def clone(self, org, name, remove):
        self.refuse_sessions()
        with Folders() as opened:
            folder = self.org(opened, org)
            repo = opened.open(name, opened.open("repos", folder))
            opened.lock(name + ".lock", opened.open(".repo-locks", folder))
            checkouts = self.checkouts(opened, folder)
            if name in checkouts:
                raise Keep("a checkout belongs to it")
            git = opened.open(".git", repo)
            heads = self.stale_checkouts(opened, org, git)
            used = self.idle(self.newest(repo, clone=True))
            self.refuse_unpushed(git, heads)
            if remove:
                self.refuse_open("/repos/%s(/|$)" % re.escape(name))
                self.refuse_sessions()
                self.move_out(opened.open("repos", folder), name)
            return used

    # --- What counts as used -------------------------------------------------------

    def sessions(self):
        """Any session on this server, from the moment the ECS agent hears of it."""
        return any(task.get("KnownStatus") != "STOPPED" for task in self.tasks())

    def refuse_sessions(self):
        """A session reads clones, and runs programs from caches, without a lock or an open file."""
        if self.sessions():
            raise Keep("a session is running, and it could be using this")

    def idle(self, when):
        if when > self.clock() - IDLE:
            raise Keep("used in the last 6 hours")
        return when

    def newest(self, folder, name=None, clone=False):
        """The latest change of anything inside. ctime too: a hard link made from a cache moves it.

        A `clone` with another repository inside, such as a submodule's, stays: only its
        own branches are checked for unpushed work.
        """
        ends = time.monotonic() + SCAN_SECONDS

        def look(info):
            if info.st_dev != self.device:
                raise Keep("part of it is on another disk")
            if time.monotonic() > ends:
                raise Keep("too large to check in time")
            return self.idle(max(info.st_mtime, info.st_ctime))

        def walk(parent, name, depth):
            if depth > MAX_DEPTH:
                raise Keep("nested too deep to check")
            fd = os.open(name, DIR, dir_fd=parent)
            try:
                latest, inside = look(os.fstat(fd)), set()
                with os.scandir(fd) as entries:
                    for entry in entries:
                        inside.add(entry.name)
                        if entry.is_dir(follow_symlinks=False):
                            latest = max(latest, walk(fd, entry.name, depth + 1))
                        else:
                            latest = max(latest, look(entry.stat(follow_symlinks=False)))
                if clone and {"HEAD", "objects"} <= inside and (depth, name) != (1, ".git"):
                    raise Keep("it may hold unpushed work: another Git repository is inside it")
                return latest
            finally:
                os.close(fd)

        if name is not None:
            info = os.stat(name, dir_fd=folder, follow_symlinks=False)
            if not stat.S_ISDIR(info.st_mode):
                return look(info)
        return walk(folder, name or ".", 0)

    def refuse_open(self, pattern):
        """No process in any container has its folder, its program or an open file in here.

        A container's process shows its path as the container sees it, so only the
        end of the path is compared.
        """
        pattern = re.compile(pattern)
        for pid in os.listdir(self.proc):
            if not pid.isdigit() or int(pid) == os.getpid():
                continue
            base = os.path.join(self.proc, pid)
            links = [os.path.join(base, name) for name in ("cwd", "root", "exe")]
            try:
                links += [os.path.join(base, "fd", fd) for fd in os.listdir(os.path.join(base, "fd"))]
            except (FileNotFoundError, ProcessLookupError):
                continue
            for link in links:
                try:
                    target = os.readlink(link)
                except (FileNotFoundError, ProcessLookupError):
                    continue  # It ended, or it is a kernel thread.
                if pattern.search(target):
                    raise Keep("a process has it open")

    def has_checkouts(self, opened, org):
        try:
            return bool(os.listdir(opened.open("worktrees", org)))
        except FileNotFoundError:
            return False

    def checkouts(self, opened, org):
        """The clones that the organization's checkouts belong to."""
        found = set()
        try:
            folder = opened.open("worktrees", org)
        except FileNotFoundError:
            return found
        for name in names(folder):
            try:
                pointer = CHECKOUT.fullmatch(read(".git", opened.open(name, folder)))
            except (OSError, Keep):
                pointer = None
            if not pointer:
                raise Keep("cannot tell which clone checkout %s belongs to" % name)
            found.add(pointer[1])
        return found

    def stale_checkouts(self, opened, org, git):
        """What Git still notes about removed checkouts. One made outside `worktrees` keeps the clone."""
        heads = {}
        try:
            folder = opened.open("worktrees", git)
        except FileNotFoundError:
            return heads
        for name in names(folder):
            entry = opened.open(name, folder)
            where = read("gitdir", entry)
            mounted, _, path = where.strip().partition("/mnt/git-cache/worktrees/")
            if mounted or not path or os.path.lexists(os.path.join(self.root, "git-cache/orgs", org, "worktrees", path)):
                raise Keep("a checkout somewhere else belongs to it")
            heads["removed checkout %s" % name] = read("HEAD", entry).strip()
        return heads

    def refuse_unpushed(self, git, heads):
        """Every branch, checkpoint, stash and checkout is a commit that GitHub was seen to have.

        Uncommitted files count only on another branch than the default one: there, the
        runner itself throws them away when a session opens the clone.
        """
        refs, known = dict(heads), set()

        def files(parent, name, prefix, depth=0):
            if depth > MAX_DEPTH:
                raise Keep("nested too deep to check")
            try:
                fd = os.open(name, DIR, dir_fd=parent)
            except FileNotFoundError:
                return
            try:
                for child in names(fd):
                    path = "%s/%s" % (prefix, child)
                    if stat.S_ISDIR(os.stat(child, dir_fd=fd, follow_symlinks=False).st_mode):
                        yield from files(fd, child, path, depth + 1)
                    else:
                        yield path, read(child, fd)
            finally:
                os.close(fd)

        def optional(name):
            try:
                return read(name, git)
            except FileNotFoundError:
                return ""

        if "reftable" in os.listdir(git):
            raise Keep("its branches cannot be read")
        for line in optional("packed-refs").splitlines():
            if line[:1] not in ("#", "^", ""):
                sha, _, ref = line.partition(" ")
                refs[ref] = sha
        refs.update((ref, text.strip()) for ref, text in files(git, "refs", "refs"))
        refs["HEAD"] = read("HEAD", git).strip()
        # The runner clones one branch, the default one, and Git's config names it.
        default = re.search(r"^\s*fetch = \+(refs/heads/[^*:\s]+):refs/remotes/origin/", read("config", git), re.M)
        if not default or refs["HEAD"] != "ref: " + default[1]:
            raise Keep("it may hold unpushed work: it is not on its default branch")
        known.update(line.split("\t")[0] for line in optional("FETCH_HEAD").splitlines()
                     if " of https://" in line)  # fmt: skip
        for ref, text in files(git, "logs", "logs"):
            if ref.startswith("logs/refs/remotes/origin/"):
                known.update(sha for line in text.splitlines() for sha in line.split(" ")[:2])
        known.update(sha for ref, sha in refs.items() if ref.startswith("refs/remotes/origin/"))
        for ref, sha in refs.items():
            if not sha.startswith("ref: ") and not (SHA.fullmatch(sha) and sha in known):
                raise Keep("it may hold unpushed work: %s" % ref)

    # --- Removing ------------------------------------------------------------------

    def move_out(self, parent, name, again=False):
        """Rename it into the trash; `again` puts an empty folder with the same owner and mode there."""
        info = os.stat(name, dir_fd=parent, follow_symlinks=False)
        if info.st_dev != self.device:
            raise Keep("it is on another disk")
        with Folders() as opened:
            trash = opened.open(self.trash)
            moved = "%d-%d" % (time.time_ns(), info.st_ino)
            os.rename(name, moved, src_dir_fd=parent, dst_dir_fd=trash)
            if again:
                self.make_folder("new", trash)
                os.chown("new", info.st_uid, info.st_gid, dir_fd=trash)
                os.chmod("new", stat.S_IMODE(info.st_mode), dir_fd=trash)
                try:
                    os.rename("new", name, src_dir_fd=trash, dst_dir_fd=parent)
                except OSError:
                    os.rmdir("new", dir_fd=trash)  # A session has made its own.

    def make_folder(self, name, trash):
        """On a disk with no room even for this, delete first what was just moved."""
        for wait in (0, 1, 2, 4, 8, None):
            try:
                return os.mkdir(name, 0o700, dir_fd=trash)
            except OSError as error:
                if error.errno != errno.ENOSPC or wait is None:
                    raise
            self.empty_trash()
            time.sleep(wait * self.settle)  # XFS gives the space back a little later.

    def empty_trash(self):
        paths = [os.path.join(self.trash, name) for name in os.listdir(self.trash)]
        if paths:
            subprocess.run(["rm", "-rf", "--one-file-system", "--"] + paths, check=True)


def main():
    log = logging.getLogger("cleanup")
    log.setLevel(logging.INFO)
    handler = logging.handlers.RotatingFileHandler(LOG, maxBytes=1024 * 1024, backupCount=3)
    handler.setFormatter(logging.Formatter("%(asctime)s %(message)s"))
    log.addHandler(handler)
    if not os.path.ismount(ROOT):
        log.info("%s is not mounted", ROOT)
        return
    state = os.path.join(ROOT, ".disk-cleanup")
    os.makedirs(state, mode=0o700, exist_ok=True)
    lock = os.open(os.path.join(state, "lock"), os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return  # Another pass is running.
    try:
        Pass(log=log).run()
    except Exception:
        log.exception("the pass stopped early")
        sys.exit(1)


if __name__ == "__main__":
    main()
